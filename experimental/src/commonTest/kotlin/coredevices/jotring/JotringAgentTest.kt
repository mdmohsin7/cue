package coredevices.jotring

import com.russhwolf.settings.MapSettings
import coredevices.util.integrations.IntegrationTokenStorage
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.*
import io.ktor.client.request.HttpRequestData
import io.ktor.http.*
import io.ktor.http.content.TextContent
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.*
import kotlin.test.*
import kotlin.time.Clock

class JotringAgentTest {
    private val requests = mutableListOf<HttpRequestData>()
    private val address = "https://demo.example/hooks/agent"
    private var code = HttpStatusCode.OK
    private var body = ""
    private val secrets = object : IntegrationTokenStorage {
        val values = mutableMapOf<String,String>()
        override suspend fun getToken(key: String) = values[key]
        override suspend fun deleteToken(key: String) { values.remove(key) }
        override suspend fun saveToken(key: String, token: String) { values[key] = token }
    }
    private val settings = MapSettings()
    private val client = HttpClient(MockEngine { request ->
        requests += request
        respond(body, code, headersOf(HttpHeaders.Location, "https://other.example/hooks/agent"))
    }) { followRedirects = false }
    private val agent = JotringAgent(secrets, settings, client)

    private fun now() = Clock.System.now().toEpochMilliseconds()

    private fun HttpRequestData.json() = Json.parseToJsonElement((body as TextContent).text).jsonObject

    @Test fun liveStatusIsOptInAndSeparateFromTranscriptDelivery() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val unblock = CompletableDeferred<Unit>()
        val http = HttpClient(MockEngine) {
            engine {
                this.dispatcher = dispatcher
                addHandler { request ->
                    requests += request
                    if (request.json()["stage"] == JsonPrimitive("click")) {
                        unblock.await()
                        respond("", HttpStatusCode.ServiceUnavailable)
                    } else respond("", HttpStatusCode.OK)
                }
            }
        }
        val live = JotringAgent(secrets, settings, http, backgroundScope)
        live.configure(address, "sample")
        assertFalse(live.liveStatusEnabled())
        live.report("recording")
        live.setLiveStatus(true)
        val released = now()
        live.report("click", clicks = 1, released = released - 60_000)
        live.report("click", clicks = 2, released = released)
        live.reportCapture("recording", null)
        live.reportCapture("receiving", null)
        live.reportCapture("transcribing", "private-id")
        live.reportCapture("transcribed", "private-id")
        testScheduler.runCurrent()
        assertEquals(1, requests.size)
        val click = requests.single().json()
        assertEquals(2, click.getValue("click_count").jsonPrimitive.int)
        assertEquals(released, click.getValue("released_at_ms").jsonPrimitive.long)
        // A slow or failing status request must not delay the actual transcript.
        assertEquals("Sent to webhook", live.send("private-id", "Private message", live.targetAt(now())))
        val transcript = requests.last()
        assertEquals(buildJsonObject { put("text", "Private message") }, transcript.json())
        val id = assertNotNull(transcript.headers["X-Cue-Recording-Id"])
        unblock.complete(Unit)
        testScheduler.runCurrent()
        val updates = requests.filter { it !== transcript }.map { it.json() }
        assertEquals(listOf("click", "recording", "receiving", "transcribing", "transcribed", "sending", "sent"),
            updates.map { it.getValue("stage").jsonPrimitive.content })
        assertEquals((1..7).toList(), updates.map { it.getValue("sequence").jsonPrimitive.int })
        assertEquals(1, updates.map { it.getValue("stream_id") }.distinct().size)
        assertTrue(updates.drop(3).all { it["recording_id"] == JsonPrimitive(id) })
        assertTrue(updates.all { it["event"] == JsonPrimitive("ring.status") &&
            "text" !in it && "audio" !in it && "private-id" !in it.toString() })
        assertTrue(requests.all { it.headers[HttpHeaders.Authorization] == "Bearer sample" && it.url.toString() == address })
        assertEquals(requests.size, requests.map { it.headers["Idempotency-Key"] }.distinct().size)
        http.close()
    }

    @Test fun transcriptFailuresAreReportedAndSuccessfulRetriesAreDeduplicated() = runTest {
        val dispatch = StandardTestDispatcher(testScheduler)
        val http = HttpClient(MockEngine) {
            engine {
                dispatcher = dispatch
                addHandler { request ->
                    requests += request
                    if (request.json()["event"] != null) respond("", HttpStatusCode.OK)
                    else when (requests.count { "text" in it.json() }) {
                        1 -> respond("", HttpStatusCode.Unauthorized)
                        2 -> error("connection lost")
                        else -> respond("", HttpStatusCode.Accepted)
                    }
                }
            }
        }
        val live = JotringAgent(secrets, settings, http, backgroundScope)
        live.configure(address, "")
        live.setLiveStatus(true)
        assertContains(live.send("clip", "post", null), "rejected")
        assertContains(live.send("clip", "post", null), "unconfirmed")
        repeat(2) { assertEquals("Sent to webhook", live.send("clip", "post", null)) }
        testScheduler.runCurrent()
        assertEquals(listOf("sending", "rejected", "sending", "unconfirmed", "sending", "sent"),
            requests.mapNotNull { it.json()["stage"]?.jsonPrimitive?.content })
        assertEquals(3, requests.count { "text" in it.json() })
        http.close()
    }

    @Test fun queuedActivityCannotFollowChangedCredentialsOrConsent() = runTest {
        val live = JotringAgent(secrets, settings, client, backgroundScope)
        live.configure(address, "")
        live.setLiveStatus(true)
        live.setGesture(false)
        assertTrue(live.liveStatusEnabled())
        live.report("recording")
        live.setLiveStatus(false)
        live.setLiveStatus(true)
        live.report("receiving")
        live.configure(address, "replacement")
        assertFalse(live.liveStatusEnabled())
        live.setLiveStatus(true)
        live.report("idle")
        live.configure("https://example.org/other", "")
        assertFalse(live.liveStatusEnabled())
        live.setLiveStatus(true)
        testScheduler.runCurrent()
        assertTrue(requests.isEmpty())
        live.disconnect()
        assertFalse(live.liveStatusEnabled())
        for (host in listOf("api.anthropic.com", "api2.cursor.sh")) {
            live.configure("https://$host/trigger", "")
            assertFailsWith<IllegalArgumentException> { live.setLiveStatus(true) }
        }
    }

    @Test fun postContainsOnlyTranscriptAndDeduplicatesAcrossRestarts() = runTest {
        agent.configure(address, "sample")
        val target = assertNotNull(agent.targetAt(now()))
        code = HttpStatusCode.NoContent
        assertEquals("Sent to webhook", agent.send("clip", "  Add tea  ", target))
        val first = requests.single()
        assertNull(first.headers["X-Cue-Recording-Id"])
        assertEquals(HttpMethod.Post, first.method)
        assertEquals(address, first.url.toString())
        assertEquals("Bearer sample", first.headers[HttpHeaders.Authorization])
        assertEquals(buildJsonObject { put("text", "Add tea") }, Json.parseToJsonElement((first.body as TextContent).text))
        assertNotNull(first.headers["Idempotency-Key"])
        val restarted = JotringAgent(secrets, settings, client)
        assertEquals("Sent to webhook", restarted.send("clip", "Add tea", null))
        assertEquals(1, requests.size)
        restarted.send("clip", "Add coffee", null)
        assertNotEquals(first.headers["Idempotency-Key"], requests.last().headers["Idempotency-Key"])
    }

    @Test fun grokDraftKeepsUserTextInOneParameterAndNeverTruncates() {
        val message = "How is R&D? #123 & id=other"
        val url = Url(assertNotNull(agent.grokDraftUrl(message)))
        assertEquals("grokbot", url.protocol.name)
        assertEquals(setOf("text"), url.parameters.names())
        assertEquals(message, url.parameters["text"])
        assertNull(agent.grokDraftUrl("  "))
        assertNotNull(agent.grokDraftUrl("a".repeat(1000)))
        assertNull(agent.grokDraftUrl("a".repeat(1001)))
    }

    @Test fun ringOpensTheSessionForTheAcceptedClaudeRoutine() = runTest {
        val endpoint = "https://api.anthropic.com/v1/claude_code/routines/trig_example/fire"
        agent.configure(endpoint, "routine-token")
        body = """{"claude_code_session_id":"session_abc","claude_code_session_url":"https://other.example"}"""
        assertEquals("Sent to Claude Code", agent.send("note", "Explain the failing build", agent.targetAt(now())))
        assertEquals("experimental-cc-routine-2026-04-01", requests.single().headers["anthropic-beta"])
        assertEquals("2023-06-01", requests.single().headers["anthropic-version"])
        val restarted = JotringAgent(secrets, settings, client)
        assertEquals("https://claude.ai/code/session_abc", restarted.sessionUrl("note"))
        body = "malformed receipt"
        assertEquals("Sent to Claude Code", restarted.send("note", "Another request", null))
        assertNull(restarted.sessionUrl("note"))
        restarted.send("note", "Explain the failing build", null)
        assertEquals("https://claude.ai/code/session_abc", restarted.sessionUrl("note"))
        assertEquals(2, requests.size)
    }

    @Test fun otherWebhookHostsCannotSupplyClaudeSessions() = runTest {
        agent.configure("https://example.org/v1/claude_code/routines/trig_example/fire", "")
        body = """{"claude_code_session_id":"session_abc"}"""
        assertEquals("Sent to webhook", agent.send("note", "Hello", null))
        assertNull(requests.single().headers["anthropic-beta"])
        assertNull(agent.sessionUrl("note"))
    }

    @Test fun askGestureIsBoundToItsSessionAndNeverCallsTheWebhook() = runTest {
        agent.configure(address, "sample")
        val oldWebhook = assertNotNull(agent.targetAt(now()))
        agent.setAskGesture("session-a")
        assertEquals("Ask Cue", agent.gestureTitle())
        assertFalse(agent.gestureEnabled())
        assertNull(agent.targetAt(1))
        val askA = assertNotNull(agent.targetAt(now()))
        assertEquals("ask:session-a", askA)
        agent.setAskGesture("session-b")
        assertEquals("ask:session-b", agent.targetAt(now()))
        agent.setGesture(true)
        assertNotEquals(oldWebhook, agent.targetAt(now()))
        assertContains(agent.send("question", "private question", askA), "Webhook changed")
        assertTrue(requests.isEmpty())
        agent.setGesture(false)
        assertNull(agent.targetAt(now()))
    }

    @Test fun oldGesturesCannotSendToANewDestination() = runTest {
        agent.configure(address, "sample")
        val target = assertNotNull(agent.targetAt(now()))
        assertNull(agent.targetAt(1))
        assertNull(agent.targetAt(null))
        agent.configure("https://another.example/event", "")
        assertContains(agent.send("clip", "hello", target), "Webhook changed")
        agent.disconnect()
        assertContains(agent.send("clip", "hello", null), "Set up a webhook")
        assertTrue(requests.isEmpty())
    }

    @Test fun retryAfterUnconfirmedDeliveryIsManualWithSameKey() = runTest {
        agent.configure(address, "")
        val target = assertNotNull(agent.targetAt(now()))
        code = HttpStatusCode.TemporaryRedirect
        assertContains(agent.send("clip", "hello", target), "307")
        assertContains(agent.send("clip", "hello", target), "unconfirmed")
        code = HttpStatusCode.Unauthorized
        assertContains(agent.send("clip", "hello", null), "rejected")
        code = HttpStatusCode.Accepted
        assertEquals("Sent to webhook", agent.send("clip", "hello", null))
        assertEquals(3, requests.size)
        assertTrue(requests.all { it.url.toString() == address })
        assertEquals(1, requests.map { it.headers["Idempotency-Key"] }.distinct().size)
    }

    @Test fun tokensStayBoundToTheirEndpoint() = runTest {
        agent.configure(address, "secret")
        for (url in listOf("http://demo.example/path", "https://user@demo.example/path", "$address#frag")) {
            assertFailsWith<IllegalArgumentException> { agent.configure(url, "") }
        }
        agent.configure(address, "")
        agent.send("clip", "hi", null)
        assertEquals("Bearer secret", requests.single().headers[HttpHeaders.Authorization])
        val urlWithQuery = "https://demo.example/events?key=fixture"
        agent.configure(urlWithQuery, "")
        agent.send("clip2", "hi", null)
        assertEquals(urlWithQuery, requests.last().url.toString())
        assertNull(requests.last().headers[HttpHeaders.Authorization])
    }

    @Test fun savedWebhookWithPreviouslySelectedPluginNeedsExplicitActivation() = runTest {
        val key = "jotring.openclaw.v1"
        val hook = """{"endpoint":"$address","token":"fixture","generation":"hook","since":1,"gesture":true,"agentId":"","kind":"webhook","title":"Webhook"}"""
        secrets.saveToken("$key.webhook", hook)
        for (kind in listOf("plugin", "openclaw")) {
            secrets.saveToken(key, """{"endpoint":"https://prior.example/agent","token":"old","generation":"old","since":1,"gesture":true,"agentId":"abc","kind":"$kind"}""")
            assertEquals(address, agent.storedEndpoint())
            assertEquals("", agent.title())
            assertNull(agent.targetAt(now()))
            assertContains(agent.send("clip", "hello", "old"), "Set up a webhook")
        }
        agent.configure(address, "")
        assertContains(agent.send("clip", "hello", "old"), "Webhook changed")
        assertTrue(requests.isEmpty())
        agent.send("clip", "hello", null)
        assertEquals("Bearer fixture", requests.single().headers[HttpHeaders.Authorization])
        agent.disconnect()
        assertEquals("", agent.storedEndpoint())
    }

    @Test fun existingActiveWebhookKeepsItsRecordingBindings() = runTest {
        secrets.saveToken("jotring.openclaw.v1", """{"endpoint":"$address","token":"","generation":"existing","since":1,"gesture":true,"agentId":"","kind":"webhook","title":"Webhook"}""")
        agent.configure(address, "")
        assertEquals("existing", agent.targetAt(now()))
        assertEquals("Sent to webhook", agent.send("clip", "hello", "existing"))
    }

    @Test fun gestureOffPreservesManualSending() = runTest {
        agent.configure(address, "sample")
        val original = assertNotNull(agent.targetAt(now()))
        agent.setGesture(false)
        agent.configure(address, "updated")
        assertEquals("Off", agent.gestureTitle())
        assertNull(agent.targetAt(now()))
        assertContains(agent.send("clip", "hello", original), "Webhook changed")
        assertTrue(requests.isEmpty())
        assertEquals("Sent to webhook", agent.send("clip", "hello", null))
        agent.setGesture(true)
        assertNotNull(agent.targetAt(now()))
    }
}
