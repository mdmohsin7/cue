package coredevices.jotring

import com.russhwolf.settings.Settings
import coredevices.ring.agent.pebble_plugin.PblPluginActionAgentIntegration
import io.rebble.libpebblecommon.connection.Plugins
import io.rebble.libpebblecommon.plugin.PluginCaller
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.*
import org.koin.mp.KoinPlatform
import kotlin.time.Clock

internal enum class RingAgent(val uuid: String, val title: String, alias: String) {
    Grok("80ee6780-856f-411f-954b-4553ba7f2af8", "Grok Bot", "grok(?:\\s*bot)?"),
    Claude("0d33014e-5d56-42ea-9665-3ebf182b4cfb", "Claude", "claude"),
    ChatGPT("3f97d5c5-bc28-48ba-b4af-e7ad7f6000f0", "ChatGPT", "chat\\s*gpt"),
    Muse("b8346592-cd59-4b83-9185-87d94e0734b0", "Muse", "muse");

    private val directed = Regex("^(?:hey[ ,]+)?(?:ask|tell|message|send to)\\s+(?:$alias)\\b[\\s,:—-]+(?:to\\s+)?(.+)$", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL))
    private val address = Regex("^(?:hey[ ,]+)?(?:$alias)(?:\\s*[,!:—-]\\s*|\\s+(?=(?:can|could|would|please|what|when|why|how|find|check|write|draft|show|read|help|summari[sz]e)\\b))(.+)$", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL))
    fun message(text: String): String? {
        val words = text.trim()
        return (directed.matchEntire(words) ?: address.matchEntire(words))?.groupValues?.get(1)?.trim()?.takeIf { it.any(Char::isLetterOrDigit) }
    }
}

val spokenAgents by lazy {
    val koin = KoinPlatform.getKoin()
    SpokenAgents(koin.get(), koin.get())
}

class SpokenAgents internal constructor(private val settings: Settings, private val plugins: Plugins) {
    private val lock = Mutex()
    private val changes = MutableStateFlow(0L)
    internal val statusChanges = changes.asStateFlow()
    private fun since(uuid: String, scope: String) = settings.getLong("jotring.address.$uuid.$scope", Long.MAX_VALUE)
    fun supports(uuid: String) = RingAgent.entries.any { it.uuid == uuid }
    fun enabled(uuid: String, scope: String) = since(uuid, scope) != Long.MAX_VALUE
    fun setEnabled(uuid: String, enable: Boolean, scope: String) {
        require(RingAgent.entries.any { it.uuid == uuid })
        if (enable && !enabled(uuid, scope)) settings.putLong("jotring.address.$uuid.$scope", Clock.System.now().toEpochMilliseconds())
        if (!enable) settings.remove("jotring.address.$uuid.$scope")
    }
    fun activeAt(pressed: Long, scope: String) = RingAgent.entries.any { since(it.uuid, scope) <= pressed }
    fun target(text: String, pressed: Long, scope: String): String? =
        RingAgent.entries.firstOrNull { since(it.uuid, scope) <= pressed && it.message(text) != null }?.uuid

    suspend fun deliver(id: String, uuid: String, text: String, pressed: Long, scope: String): String = lock.withLock {
        val key = "jotring.named.result.$id"
        settings.getStringOrNull(key)?.let { return@withLock it }
        val agent = RingAgent.entries.singleOrNull { it.uuid == uuid } ?: return@withLock "Unknown agent."
        val message = agent.message(text)
        fun available() = message != null && since(uuid, scope) <= pressed
        val plugin = plugins.getAllPlugins().firstOrNull { it.pluginUuid.toString() == uuid }
        val caller = PluginCaller.Host()
        suspend fun latest(bot: String? = null): String? {
            if (plugin == null || !available() || plugin.action("read_grok_bot") == null) return null
            val args = buildJsonObject { put("limit", 1); bot?.let { put("chat_id", it) } }
            return try {
                val result = plugins.invoke(caller, plugin, "read_grok_bot", args)
                result.text?.trim()?.takeIf { result.ok && it.isNotEmpty() }
            } catch (cancel: CancellationException) { throw cancel }
            catch (_: Exception) { null }
        }
        val result = try {
            if (plugin == null || !available() || !PblPluginActionAgentIntegration(plugin, plugins).isAuthorized()) {
                "Connect ${agent.title} in Settings → Agent accounts. Your note is saved."
            } else if (agent == RingAgent.Grok && Regex("(?:read|show)(?: me)? (?:your |my |the )?(?:last|latest) repl(?:y|ies)[.!?]?", RegexOption.IGNORE_CASE).matches(message.orEmpty())) {
                latest() ?: "Couldn’t read Grok Bot’s latest reply."
            } else {
                val before = if (agent == RingAgent.Grok) latest() else null
                if (!available()) return@withLock "Agent connection changed. Your note is saved."
                // Persist before dispatch. After a process restart an uncertain send is never replayed.
                val uncertain = "Delivery to ${agent.title} is unconfirmed. Check the conversation."
                settings.putString(key, uncertain)
                val sent = plugins.invoke(caller, plugin, "send_to_agent", buildJsonObject { put("message", message!!) })
                if (!sent.ok) sent.message ?: uncertain
                else {
                    val receipt = sent.text?.takeIf(String::isNotBlank) ?: "Sent to ${agent.title}."
                    val bot = sent.semanticResult?.let { runCatching { Json.parseToJsonElement(it).jsonObject["contactId"]?.jsonPrimitive?.contentOrNull }.getOrNull() }
                    settings.putString(key, receipt)
                    var answer = receipt
                    if (before != null && bot != null) {
                        for (pause in listOf(2000L, 4000L, 8000L)) {
                            delay(pause)
                            if (!available()) break
                            val current = latest(bot)
                            if (current != null && current != before && !current.endsWith("has no replies yet.")) {
                                answer = "Latest from Grok Bot · $current"
                                break
                            }
                        }
                    }
                    answer
                }
            }
        } catch (cancel: CancellationException) { throw cancel }
        catch (_: Exception) { settings.getStringOrNull(key) ?: "Couldn’t reach ${agent.title}. Your note is saved." }
        settings.putString(key, result)
        changes.value++
        result
    }

    fun status(id: String): String? = settings.getStringOrNull("jotring.named.result.$id")
}
