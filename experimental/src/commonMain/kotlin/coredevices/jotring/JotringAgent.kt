package coredevices.jotring

import com.russhwolf.settings.Settings
import coredevices.util.integrations.IntegrationTokenStorage
import io.ktor.client.HttpClient
import io.ktor.client.plugins.HttpTimeout
import io.ktor.client.request.*
import io.ktor.client.statement.bodyAsText
import io.ktor.http.*
import io.ktor.util.sha1
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.*
import org.koin.mp.KoinPlatform
import kotlin.time.Clock
import kotlin.uuid.Uuid

@Serializable
private data class AgentConnection(val endpoint: String, val token: String, val generation: String, val since: Long, val gesture: Boolean, val agentId: String, val kind: String = "openclaw", val title: String = "OpenClaw")

// Match only the documented Anthropic trigger. Other endpoints keep the generic webhook contract.
private val claudeRoutine = Regex("https://api[.]anthropic[.]com/v1/claude_code/routines/trig_[A-Za-z0-9_-]+/fire")
private val claudeSessionId = Regex("session_[A-Za-z0-9_-]{1,128}")

val jotringAgent by lazy {
    val dependencies = KoinPlatform.getKoin()
    JotringAgent(dependencies.get(), dependencies.get(), HttpClient {
        followRedirects = false
        install(HttpTimeout) { requestTimeoutMillis = 25_000 }
    })
}

class JotringAgent internal constructor(
    private val secrets: IntegrationTokenStorage,
    private val settings: Settings,
    private val client: HttpClient
) {
    private val lock = Mutex()
    private val updates = MutableStateFlow(0L)
    internal val statusChanges = updates.asStateFlow()
    private val unassignedOff = "jotring.gesture.unassigned.off"
    private val credential = "jotring.openclaw.v1"
    // Keep the original storage keys so existing webhook settings and delivery IDs survive updates.
    private suspend fun webhook(key: String): AgentConnection? =
        secrets.getToken(key)?.let { Json.decodeFromString<AgentConnection>(it) }?.takeIf { it.kind == "webhook" }

    private suspend fun connection() = webhook(credential)
    private suspend fun storedHook() = connection() ?: webhook("$credential.webhook")
    suspend fun storedEndpoint() = storedHook()?.endpoint.orEmpty()
    suspend fun title() = if (connection() == null) "" else "Webhook"
    private val askScope = "jotring.ask.scope"
    private val askSince = "jotring.ask.since"

    suspend fun gestureEnabled() = settings.getStringOrNull(askScope) == null && connection()?.gesture == true
    suspend fun gestureTitle() = when {
        settings.getStringOrNull(askScope) != null -> "Ask Jotring"
        gestureEnabled() -> "Webhook"
        else -> "Off"
    }

    suspend fun setAskGesture(scope: String?) = lock.withLock {
        if (scope == null) {
            settings.remove(askScope)
        } else {
            require(scope.isNotBlank() && scope.length <= 128)
            connection()?.takeIf { it.gesture }?.let { save(it.copy(gesture = false)) }
            settings.putBoolean(unassignedOff, true)
            settings.putLong(askSince, Clock.System.now().toEpochMilliseconds())
            settings.putString(askScope, scope)
        }
    }

    suspend fun setGesture(enabled: Boolean) = lock.withLock {
        val current = connection()
        if (enabled) requireNotNull(current) { "Set up a webhook in Settings first." }
        settings.putBoolean(unassignedOff, !enabled)
        settings.remove(askScope)
        if (current != null && current.gesture != enabled) {
            save(current.copy(gesture = enabled))
        }
    }

    private suspend fun save(hook: AgentConnection) {
        val updated = hook.copy(generation = Uuid.random().toString(), since = Clock.System.now().toEpochMilliseconds())
        secrets.saveToken(credential, Json.encodeToString(updated))
    }

    suspend fun configure(endpoint: String, token: String) = lock.withLock {
        val address = endpoint.trim()
        val url = runCatching { Url(address) }.getOrNull()
        require(url != null && address.startsWith("https://", true) && url.protocol == URLProtocol.HTTPS &&
            url.host.isNotBlank() && url.user == null && url.password == null && '#' !in address &&
            address.none { it.isWhitespace() || it == '\\' }) { "Enter a full HTTPS webhook URL." }
        val old = connection()
        val secret = token.trim().ifEmpty { storedHook()?.takeIf { it.endpoint == address }?.token.orEmpty() }
        require(secret.none { it.isWhitespace() }) { "The bearer token cannot contain spaces." }
        if (old?.endpoint == address && old.token == secret) return@withLock
        val enabled = old?.gesture ?: !settings.getBoolean(unassignedOff, false)
        save(AgentConnection(address, secret, "", 0L, enabled, "", "webhook", "Webhook"))
        secrets.deleteToken("$credential.webhook")
    }

    suspend fun disconnect() = lock.withLock {
        secrets.deleteToken("$credential.webhook")
        if (connection() != null) secrets.deleteToken(credential)
    }

    suspend fun targetAt(pressed: Long?): String? = lock.withLock {
        if (pressed == null || pressed > Clock.System.now().toEpochMilliseconds() + 1000) return@withLock null
        val scope = settings.getStringOrNull(askScope)
        if (scope != null) return@withLock if (pressed >= settings.getLong(askSince, Long.MAX_VALUE)) "ask:$scope" else null
        connection()?.takeIf { it.gesture && pressed >= it.since }?.generation
    }

    fun status(id: String): String = settings.getString("jotring.agent.status.$id", "")

    fun grokDraftUrl(text: String): String? {
        val draft = text.trim()
        if (draft.isEmpty() || draft.length > 1000) return null
        return "grokbot://app/v1/prompt?text=" + draft.encodeURLParameter()
    }

    fun sessionUrl(id: String): String? = settings.getStringOrNull("jotring.agent.delivery.$id")
        ?.let { settings.getStringOrNull("jotring.agent.accepted.$it.session") }
        ?.takeIf(claudeSessionId::matches)?.let { "https://claude.ai/code/$it" }

    suspend fun send(id: String, text: String, boundTarget: String?): String = lock.withLock {
        val statusKey = "jotring.agent.status.$id"
        val message = text.trim()
        val result = try {
            val config = connection()
            when {
                config == null -> "Saved in Notebook. Set up a webhook in Settings to send."
                boundTarget != null && config.generation != boundTarget -> "Webhook settings changed. Review this note before sending."
                message.isEmpty() -> "Enter a request before sending."
                else -> {
                    val key = sha1(listOf(config.generation, id, message).joinToString("\u0000").encodeToByteArray()).toHexString()
                    val accepted = "jotring.agent.accepted.$key"
                    val attempted = "jotring.agent.attempted.$key"
                    val isRoutine = claudeRoutine.matches(config.endpoint)
                    val success = if (isRoutine) "Sent to Claude Code" else "Sent to webhook"
                    settings.putString("jotring.agent.delivery.$id", key)
                    if (settings.getBoolean(accepted, false)) success
                    else if (boundTarget != null && settings.getBoolean(attempted, false))
                        "Delivery unconfirmed. Open the note before sending again."
                    else {
                        settings.putBoolean(attempted, true)
                        val result = post(config, message, key, success, isRoutine) { session ->
                            settings.putString("$accepted.session", session)
                        }
                        if (result == success) settings.putBoolean(accepted, true)
                        result
                    }
                }
            }
        } catch (cancel: CancellationException) { throw cancel }
        catch (_: Exception) { "Delivery unconfirmed. Review this note and retry." }
        settings.putString(statusKey, result)
        updates.value += 1
        result
    }

    private suspend fun post(config: AgentConnection, message: String, key: String, success: String, isRoutine: Boolean, saveSession: (String) -> Unit): String {
        val payload = buildJsonObject { put("text", message) }
        val response = client.post(config.endpoint) {
            if (config.token.isNotEmpty()) bearerAuth(config.token)
            if (isRoutine) {
                header("anthropic-version", "2023-06-01")
                header("anthropic-beta", "experimental-cc-routine-2026-04-01")
            }
            header("Idempotency-Key", key)
            contentType(ContentType.Application.Json)
            setBody(payload.toString())
        }
        return when (response.status.value) {
            in 200..299 -> {
                if (isRoutine) {
                    // The trigger has already accepted the request even if its receipt is unreadable.
                    try {
                        val receipt = Json.parseToJsonElement(response.bodyAsText()).jsonObject
                        (receipt["claude_code_session_id"] as? JsonPrimitive)?.content
                            ?.takeIf(claudeSessionId::matches)?.let(saveSession)
                    } catch (cancel: CancellationException) { throw cancel }
                    catch (_: Exception) { /* Keep the successful delivery receipt. */ }
                }
                success
            }
            401, 403 -> "Webhook rejected the request. Check the token in Settings."
            404 -> "Webhook not found. Check the URL in Settings."
            else -> "Webhook returned HTTP ${response.status.value}. Review this note and retry."
        }
    }
}
