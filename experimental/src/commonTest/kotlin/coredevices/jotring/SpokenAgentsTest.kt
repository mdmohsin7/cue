package coredevices.jotring

import com.russhwolf.settings.MapSettings
import coredevices.ring.agent.pebble_plugin.FakePlugin
import coredevices.ring.agent.pebble_plugin.FakePlugins
import io.rebble.libpebblecommon.plugin.*
import io.rebble.libpebblecommon.connection.Plugins
import kotlin.time.Duration
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.*
import kotlin.test.*
import kotlin.time.Clock
import kotlin.uuid.Uuid

class SpokenAgentsTest {
    @Test fun directsRequestsAndLeavesIncidentalMentionsAlone() {
        assertEquals("what is on my calendar?", RingAgent.Grok.message("Grok Bot, what is on my calendar?"))
        assertEquals("can you check the build?", RingAgent.Grok.message("Grokbot can you check the build?"))
        assertEquals("draft a reply", RingAgent.Claude.message("Tell Claude to draft a reply"))
        assertEquals("review this", RingAgent.ChatGPT.message("Send to Chat GPT: review this"))
        assertEquals("plan dinner", RingAgent.Muse.message("Hey Muse, plan dinner"))
        for (note in listOf("We used Claude today", "Claude is useful", "Claude’s announcement", "Claude", "Claude, ...")) {
            assertNull(RingAgent.Claude.message(note))
        }
    }

    @Test fun readsFreshRepliesFromTheBotThatAcceptedTheMessage() = runTest {
        val agent = RingAgent.Grok
        val plugin = FakePlugin(pluginUuid = Uuid.parse(agent.uuid),
            actions = listOf(ActionDeclaration(name = "send_to_agent"), ActionDeclaration(name = "read_grok_bot")),
            sources = listOf(SourceDeclaration(category = "agent", items = listOf("configured"))),
            envelope = SourceEnvelope(pluginUuid = agent.uuid, instances = listOf(SourceInstance(instanceId = "account",
                properties = mapOf("configured" to mapOf("boolean" to buildJsonObject { put("value", true) }))))),
        )
        val host = FakePlugins(plugin)
        var reads = 0
        var sends = 0
        val scripted = object : Plugins by host {
            override suspend fun invoke(caller: PluginCaller, plugin: PluginMetadata, action: String, args: JsonObject, timeout: Duration?): ActionResult {
                if (action == "send_to_agent") {
                    sends++
                    return ActionResult(true, text = "Delivered", semanticResult = """{"contactId":"bot123"}""")
                }
                assertEquals("read_grok_bot", action)
                if (reads++ > 0) assertEquals(JsonPrimitive("bot123"), args["chat_id"])
                return ActionResult(true, text = if (reads < 3) "Work: Yesterday" else "Work: Build passed")
            }
        }
        val service = SpokenAgents(MapSettings(), scripted)
        service.setEnabled(agent.uuid, true, "me")
        val status = service.deliver("ring01", agent.uuid, "Grok Bot, check the build", Clock.System.now().toEpochMilliseconds(), "me")
        assertEquals("Latest from Grok Bot · Work: Build passed", status)
        assertEquals(1, sends)
        assertEquals(3, reads)
    }

    @Test fun usesTheConfiguredPluginOncePerRecordingAndHonorsDisconnect() = runTest {
        val agent = RingAgent.Claude
        val settings = MapSettings()
        val plugin = FakePlugin(pluginUuid = Uuid.parse(agent.uuid), name = agent.title,
            actions = listOf(ActionDeclaration(name = "send_to_agent")),
            sources = listOf(SourceDeclaration(category = "agent", items = listOf("configured"))),
            envelope = SourceEnvelope(pluginUuid = agent.uuid, instances = listOf(SourceInstance(instanceId = "account",
                properties = mapOf("configured" to mapOf("boolean" to buildJsonObject { put("value", true) }))))),
            result = ActionResult(ok = true, text = "Sent to Claude"))
        val host = FakePlugins(plugin)
        val router = SpokenAgents(settings, host)
        val text = "Ask Claude to draft a reply"
        router.setEnabled(agent.uuid, true, "me")
        val now = Clock.System.now().toEpochMilliseconds()
        assertNull(router.target(text, 1, "me"))
        assertEquals(agent.uuid, router.target(text, now, "me"))
        assertNull(router.target(text, now, "different-account"))
        assertEquals("Sent to Claude", router.deliver("recording", agent.uuid, text, now, "me"))
        assertEquals("Sent to Claude", SpokenAgents(settings, host).deliver("recording", agent.uuid, text, now, "me"))
        assertEquals(listOf("send_to_agent" to buildJsonObject { put("message", "draft a reply") }), plugin.invoked)
        router.setEnabled(agent.uuid, false, "me")
        assertNull(router.target(text, now, "me"))
        router.deliver("second", agent.uuid, text, now, "me")
        assertEquals(1, plugin.invoked.size)
    }
}
