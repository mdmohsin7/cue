package coredevices.jotring

import coredevices.ring.service.RingMediaRouting
import coredevices.ring.service.MacRingCommand
import kotlinx.coroutines.channels.Channel
import android.content.Context
import android.content.SharedPreferences
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.util.Base64
import java.io.DataOutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import javax.crypto.Cipher
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.isActive
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject

suspend fun watchRingMediaPresence(ctx: Context) = MacLink.watchRingState(ctx)

internal object MacLink {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private const val prefix = "indexvoice:pair:"
    private const val type = "_indexvoice._tcp."
    data class Presence(val name: String = "Mac connection", val label: String = "Not paired")
    private val state = kotlinx.coroutines.flow.MutableStateFlow(Presence())
    val presence: kotlinx.coroutines.flow.StateFlow<Presence> = state
    data class Delivery(val pressed: Long, val text: String, val inserted: Boolean?)
    private val delivered = kotlinx.coroutines.flow.MutableStateFlow<Delivery?>(null)
    val lastReceipt: kotlinx.coroutines.flow.StateFlow<Delivery?> = delivered
    private fun appleTime() = System.currentTimeMillis() / 1000.0 - 978307200.0

    @Synchronized private fun rememberPage(ctx: Context, key: String, released: Long, saving: Boolean) {
        if (Secrets.read(ctx, "mac") != key) return
        val prefs = ctx.book()
        val gestures = prefs.getStringSet("mac.pageGestures", emptySet()).orEmpty()
            .mapNotNull(String::toLongOrNull).filter { System.currentTimeMillis() - it < 30L * 86400000 }
        val updated = if (saving) gestures + released else gestures - released
        prefs.edit().putStringSet("mac.pageGestures", updated.distinct().sorted().takeLast(256).map(Long::toString).toSet()).apply()
    }

    @Synchronized private fun rememberPicker(ctx: Context, key: String, released: Long, until: Long) {
        val prefs = ctx.book()
        if (Secrets.read(ctx, "mac") == key && released >= prefs.getLong("mac.pickerGesture", 0L)) {
            pickerReceiptAt = android.os.SystemClock.elapsedRealtime()
            prefs.edit().putLong("mac.pickerGesture", released).putLong("mac.pickerUntil", until).apply()
        }
    }

    fun pickerOpen(ctx: Context, released: Long): Boolean = with(ctx.book()) {
        getBoolean("mac.ringControls", false) && released >= getLong("mac.pickerGesture", 0L) && released <= getLong("mac.pickerUntil", 0L)
    }

    // Use elapsed time so stale observations cannot revive after sleep or a clock change.
    @Volatile private var pickerReceiptAt = 0L
    private data class RingPresence(val key: String, val state: String, val at: Long)
    @Volatile private var ringPresence: RingPresence? = null
    suspend fun watchRingState(ctx: Context) = withContext(Dispatchers.IO) {
        val prefs = ctx.book()
        val credentials = ctx.getSharedPreferences("jotring.credentials", Context.MODE_PRIVATE)
        callbackFlow {
            fun publish() {
                val enabled = prefs.getBoolean("ring.media", false) && prefs.getBoolean("mac.ringControls", false)
                trySend(if (enabled) Secrets.read(ctx, "mac") else null)
            }
            val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, field ->
                if (field == null || field in setOf("ring.media", "mac.ringControls", "mac")) publish()
            }
            prefs.registerOnSharedPreferenceChangeListener(listener)
            credentials.registerOnSharedPreferenceChangeListener(listener)
            publish()
            awaitClose {
                prefs.unregisterOnSharedPreferenceChangeListener(listener)
                credentials.unregisterOnSharedPreferenceChangeListener(listener)
            }
        }.distinctUntilChanged().collectLatest { key ->
            ringPresence = null
            if (key != null) subscribeToRingState(ctx, key)
        }
    }

    private suspend fun subscribeToRingState(ctx: Context, key: String) {
        var retry = 1000L
        while (kotlinx.coroutines.currentCoroutineContext().isActive) {
            val nonce = UUID.randomUUID().toString()
            val request = JSONObject().put("watchRingState", nonce)
                .putOpt("previous", ringPresence?.takeIf { it.key == key }?.state)
            try {
                val reply = JSONObject(exchange(ctx, serviceName(key), key, request, readTimeout = 30_000))
                check(reply.getString("watchRingState").equals(nonce, true))
                ringPresence = RingPresence(key, reply.getString("state"), android.os.SystemClock.elapsedRealtime())
                retry = 1000L
            } catch (e: kotlinx.coroutines.CancellationException) { throw e }
            catch (_: Exception) {
                ringPresence = null
                kotlinx.coroutines.delay(retry)
                retry = (retry * 2).coerceAtMost(15_000L)
            }
        }
    }

    fun previewClicks(ctx: Context, observed: Long, hint: coredevices.ring.service.RingClickHint, collection: Int?) {
        if (!ctx.book().getBoolean("mac.ringControls", false)) return
        if (ctx.book().getBoolean("ring.media", false) && !pickerOpen(ctx, observed) &&
            hint == coredevices.ring.service.RingClickHint.PickerStep) return
        scope.launch {
            val key = Secrets.read(ctx, "mac") ?: return@launch
            runCatching {
                exchange(ctx, serviceName(key), key, JSONObject().put("type", hint.wireType)
                    .put("observed", observed / 1000.0).putOpt("collectionStart", collection))
            }
        }
    }

    private val commands = Channel<() -> Unit>(Channel.UNLIMITED)
    init {
        scope.launch { for (send in commands) send() }
    }

    private val mediaReceipts = mutableMapOf<Triple<Long, Int?, MacRingCommand>, Long>()
    @Synchronized private fun duplicateMediaClick(released: Long, index: Int?, command: MacRingCommand): Boolean {
        val now = android.os.SystemClock.elapsedRealtime()
        mediaReceipts.entries.removeAll { now - it.value > 12_000L }
        return mediaReceipts.put(Triple(released, index, command), now) != null
    }

    fun routeCommand(ctx: Context, command: MacRingCommand, released: Long, collectionStart: Int?): Boolean {
        val prefs = ctx.book()
        val key = if (prefs.getBoolean("mac.ringControls", false)) Secrets.read(ctx, "mac") else null
        val useMedia = prefs.getBoolean("ring.media", false) && command != MacRingCommand.Favorite
        if (!useMedia && key == null) return false
        commands.trySend {
            if (System.currentTimeMillis() - released !in -250L..6000L) return@trySend
            if (useMedia) {
                if (!prefs.getBoolean("ring.media", false) || duplicateMediaClick(released, collectionStart, command)) return@trySend
                val report = ringPresence?.takeIf { it.key == key && android.os.SystemClock.elapsedRealtime() - it.at < 32_000 }
                val useReceipt = report == null || pickerReceiptAt > report.at
                val picker = if (useReceipt) pickerOpen(ctx, released) else report?.state == "picker"
                val state = report?.state?.takeUnless { useReceipt && it == "picker" }
                val audio = ctx.getSystemService(android.media.AudioManager::class.java)
                // Android remembers the last media-button receiver even when playback is paused.
                // Allow a single click to reach it without requesting notification access.
                val playing = audio.isMusicActive
                val pausedAt = prefs.getLong("ring.mediaPausedAt", 0)
                val recentlyPaused = pausedAt > 0 && System.currentTimeMillis() - pausedAt in 0..86_400_000L
                val mediaAvailable = command == MacRingCommand.Cycle || playing || recentlyPaused || key == null
                val target = RingMediaRouting.destination(if (command == MacRingCommand.Cycle) 1 else 2, picker, state, key != null,
                    prefs.getBoolean("ring.macFirst", false), mediaAvailable)
                if (target == "media") {
                    if (command == MacRingCommand.Cycle) {
                        prefs.edit().putLong("ring.mediaPausedAt", if (playing) System.currentTimeMillis() else 0L).apply()
                        coredevices.ring.service.onPlayPause()
                    } else coredevices.ring.service.onNextTrack()
                    return@trySend
                }
                if (target == "none") return@trySend
            }
            if (key == null || Secrets.read(ctx, "mac") != key || !prefs.getBoolean("mac.ringControls", false)) return@trySend
            runCatching {
                if (command == MacRingCommand.Activate && ctx.book().getBoolean("mac.pageRecovery", false)) rememberPage(ctx, key, released, true)
                val reply = exchange(ctx, serviceName(key), key, JSONObject().put("type", "ring.command")
                    .put("sentAt", System.currentTimeMillis() / 1000.0).put("command", command.wire).put("collectionStart", collectionStart).put("released", released / 1000.0).put("wantsPageReceipt", true))
                if (reply.startsWith("{")) {
                    val result = JSONObject(reply)
                    if (command != MacRingCommand.Cycle) rememberPage(ctx, key, released, result.optBoolean("savingPage"))
                    rememberPicker(ctx, key, released, (result.optDouble("pickerUntil", 0.0) * 1000).toLong())
                }
            }
        }
        return true
    }

    suspend fun forget(ctx: Context) = withContext(Dispatchers.IO) {
        checkLock.withLock {
            val key = Secrets.read(ctx, "mac")
            check(ctx.getSharedPreferences("jotring.credentials", Context.MODE_PRIVATE).edit().remove("mac").commit())
            clearMacState(ctx)
            state.value = Presence()
            if (key != null) runCatching {
                exchange(ctx, serviceName(key), key, JSONObject().put("disconnectedAt", appleTime()))
            }
            Unit
        }
    }
    private fun clearMacState(ctx: Context) {
        ctx.getSharedPreferences("jotring.device", Context.MODE_PRIVATE).edit().remove("macName").apply()
        val prefs = ctx.book()
        val edit = prefs.edit().remove("mac.ringControls").remove("mac.pageGestures").remove("mac.pageRecovery").remove("mac.pickerGesture").remove("mac.pickerUntil")
        prefs.all.keys.filter { it.startsWith("mac.field.") }.forEach(edit::remove)
        edit.apply()
        delivered.value = null
    }

    private val checkLock = kotlinx.coroutines.sync.Mutex()
    private var identity: JSONObject? = null
    @Synchronized private fun phone(ctx: Context): JSONObject {
        identity?.let { return it }
        val prefs = ctx.getSharedPreferences("jotring.device", Context.MODE_PRIVATE)
        val id = prefs.getString("id", null) ?: UUID.randomUUID().toString().also {
            check(prefs.edit().putString("id", it).commit())
        }
        val name = android.provider.Settings.Global.getString(ctx.contentResolver, "device_name")
            ?.takeIf { it.isNotBlank() } ?: android.os.Build.MODEL
        return JSONObject().put("id", id).put("platform", "android").put("name", name.take(128)).also { identity = it }
    }
    suspend fun refresh(ctx: Context) = checkLock.withLock {
        if (Secrets.read(ctx, "mac") == null) { state.value = Presence(); return@withLock }
        val last = ctx.getSharedPreferences("jotring.device", Context.MODE_PRIVATE).getString("macName", null) ?: "Mac"
        if (state.value.label in listOf("Not paired", "Paired")) state.value = Presence(last, "Checking…")
        try {
            val name = check(ctx)
            if (state.value.label != "Connected") JotringSpeech.retryPageComments(ctx)
            state.value = Presence(name, "Connected")
            ctx.getSharedPreferences("jotring.device", Context.MODE_PRIVATE).edit().putString("macName", name).apply()
        } catch (cancel: kotlinx.coroutines.CancellationException) { throw cancel }
        catch (_: Exception) { state.value = Presence(last, "Unavailable") }
    }
    fun pauseChecks() {
        if (state.value.label != "Not paired") state.value = presence.value.copy(label = "Paired")
    }
    private var cached: Pair<String, InetSocketAddress>? = null

    private fun serviceName(token: String): String {
        val hash = MessageDigest.getInstance("SHA-256").digest(token.toByteArray())
        return "IndexDesk-" + hash.take(12).joinToString("") { "%02x".format(it) }
    }

    @Suppress("DEPRECATION")
    @Synchronized private fun resolve(ctx: Context, name: String): InetSocketAddress {
        cached?.takeIf { it.first == name }?.let { return it.second }
        val nsd = ctx.getSystemService(NsdManager::class.java)
        val future = CompletableFuture<InetSocketAddress>()
        val discovery = object : NsdManager.DiscoveryListener {
            override fun onServiceFound(info: NsdServiceInfo) {
                if (info.serviceName != name || future.isDone) return
                nsd.resolveService(info, object : NsdManager.ResolveListener {
                    override fun onResolveFailed(s: NsdServiceInfo, error: Int) { future.completeExceptionally(IllegalStateException("Mac discovery failed")) }
                    override fun onServiceResolved(s: NsdServiceInfo) { future.complete(InetSocketAddress(s.host, s.port)) }
                })
            }
            override fun onDiscoveryStarted(t: String) {}
            override fun onDiscoveryStopped(t: String) {}
            override fun onStartDiscoveryFailed(t: String, error: Int) { future.completeExceptionally(IllegalStateException("Mac discovery unavailable")) }
            override fun onStopDiscoveryFailed(t: String, error: Int) {}
            override fun onServiceLost(s: NsdServiceInfo) {}
        }
        nsd.discoverServices(type, NsdManager.PROTOCOL_DNS_SD, discovery)
        try { return future.get(4, TimeUnit.SECONDS).also { cached = name to it } }
        finally { runCatching { nsd.stopServiceDiscovery(discovery) } }
    }

    private fun exchange(ctx: Context, service: String, token: String, message: JSONObject, readTimeout: Int = 5000): String {
        val key = SecretKeySpec(Base64.decode(token, Base64.DEFAULT), "ChaCha20")
        val nonce = ByteArray(12).also(SecureRandom()::nextBytes)
        val cipher = Cipher.getInstance("ChaCha20/Poly1305/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key, IvParameterSpec(nonce))
        val body = nonce + cipher.doFinal(message.put("phone", phone(ctx)).toString().toByteArray())
        require(body.size <= 131072)
        return try {
            Socket().use { socket ->
                socket.connect(resolve(ctx, service), 2500)
                socket.soTimeout = readTimeout
                DataOutputStream(socket.getOutputStream()).apply { writeInt(body.size); write(body); flush() }
                val bytes = java.io.ByteArrayOutputStream()
                val buffer = ByteArray(1024)
                val input = socket.getInputStream()
                while (true) {
                    val count = input.read(buffer)
                    if (count == -1) break
                    require(bytes.size() + count <= 8192)
                    bytes.write(buffer, 0, count)
                }
                val reply = bytes.toByteArray()
                require(reply.size >= 28)
                cipher.init(Cipher.DECRYPT_MODE, key, IvParameterSpec(reply, 0, 12))
                cipher.doFinal(reply, 12, reply.size - 12).decodeToString()
            }
        } catch (e: Exception) {
            synchronized(this) { if (cached?.first == service) cached = null }
            throw e
        }
    }

    suspend fun pair(ctx: Context, code: String) = withContext(Dispatchers.IO) {
        require(code.startsWith(prefix) && code.length <= 1024)
        val invite = JSONObject(Base64.decode(code.removePrefix(prefix), Base64.DEFAULT).decodeToString())
        val name = invite.getString("service")
        require(invite.getInt("version") == 1 && name.matches(Regex("IndexDesk-[0-9a-f]{24}")))
        val nonce = UUID.randomUUID().toString()
        val reply = JSONObject(exchange(ctx, name, invite.getString("secret"), JSONObject().put("claim", nonce)))
        val key = reply.getString("credential")
        require(reply.getString("claim").equals(nonce, true) && Base64.decode(key, Base64.DEFAULT).size == 32 && serviceName(key) == name)
        checkLock.withLock {
            val changingMac = Secrets.read(ctx, "mac") != key
            Secrets.save(ctx, "mac", key)
            if (changingMac) {
                clearMacState(ctx)
                state.value = Presence("Mac", "Checking…")
            }
        }
    }

    suspend fun check(ctx: Context): String = withContext(Dispatchers.IO) {
        val key = requireNotNull(Secrets.read(ctx, "mac"))
        val nonce = UUID.randomUUID().toString()
        val reply = JSONObject(exchange(ctx, serviceName(key), key, JSONObject().put("challenge", nonce).put("sentAt", appleTime())
            .put("ringControlsEnabled", ctx.book().getBoolean("mac.ringControls", false))))
        require(reply.getString("challenge").equals(nonce, true))
        if (Secrets.read(ctx, "mac") == key) ctx.book().edit().putBoolean("mac.pageRecovery", reply.optBoolean("savedPageRecovery")).apply()
        reply.getString("computerName")
    }

    fun capture(ctx: Context, activity: String, time: Double, target: String?, press: Long?) {
        val key = Secrets.read(ctx, "mac") ?: return
        runCatching { exchange(ctx, serviceName(key), key, JSONObject().put("activity", activity).put("sentAt", time).put("dictationTarget", target)
            .put("holdStartedAt", press?.div(1000.0))) }
    }

    private data class FocusProbe(val field: String?, val durablePage: Boolean = false)
    private fun probeFocus(ctx: Context, key: String, pressed: Long, phone: JotringKeyboard.Focus?, annotationIntent: String? = null): FocusProbe? {
        val nonce = UUID.randomUUID().toString()
        val reply = runCatching { JSONObject(exchange(ctx, serviceName(key), key,
            JSONObject().put("nonce", nonce).put("pressedAt", pressed / 1000.0).put("annotationIntent", annotationIntent))) }.getOrNull()
        if (reply == null || !reply.optString("nonce").equals(nonce, true)) return null
        val focus = reply.optJSONObject("focus") ?: return FocusProbe(null)
        return FocusProbe(focus.getString("token").takeIf { reply.optBoolean("pageAnnotation") || phone == null || focus.getDouble("activity") * 1000 > phone.activity + 1000 }, reply.optBoolean("durableAnnotation"))
    }

    fun previewTarget(ctx: Context, pressed: Long): String? {
        val phone = JotringKeyboard.atPress(pressed)
        val local = if (phone == null) "notebook" else "android"
        val key = Secrets.read(ctx, "mac") ?: return local
        val probe = probeFocus(ctx, key, pressed, phone, "preview") ?: return null
        return if (probe.field != null) "mac" else local
    }

    fun recallContext(ctx: Context, pressed: Long, account: CloudAccount): JSONObject {
        val context = JSONObject().put("at", pressed)
        val key = Secrets.read(ctx, "mac") ?: return context
        val gesture = ctx.book().getStringSet("mac.pageGestures", emptySet()).orEmpty()
            .mapNotNull(String::toLongOrNull).filter { pressed - it in 0L..120000L }.maxOrNull() ?: return context
        context.put("after", gesture)
        val scope = MessageDigest.getInstance("SHA-256").digest((account.server.trimEnd('/') + "|" + account.userId).toByteArray())
            .joinToString("") { "%02x".format(it) }
        val nonce = UUID.randomUUID().toString()
        val probe = JSONObject().put("nonce", nonce).put("pressedAt", pressed / 1000.0)
            .put("savedGesture", gesture / 1000.0).put("notebookScope", scope)
        val reply = runCatching { JSONObject(exchange(ctx, serviceName(key), key, probe)) }.getOrNull()
        if (reply != null && reply.optString("nonce").equals(nonce, true) && Secrets.read(ctx, "mac") == key)
            reply.optString("savedCaptureID").takeIf { it.startsWith("saved-") }?.let { context.put("id", it) }
        return context
    }

    fun previewRecall(ctx: Context, id: String, query: String, answer: JSONObject, pressed: Long, accountScope: String): Boolean {
        if (pressed <= 0 || System.currentTimeMillis() - pressed !in 0L..120000L) return false
        val key = Secrets.read(ctx, "mac") ?: return false
        val field = probeFocus(ctx, key, pressed, JotringKeyboard.atPress(pressed))?.field ?: return false
        val packet = JSONObject().put("type", "recall.preview").put("id", id).put("query", query)
            .put("answer", answer.getString("answer")).put("sources", answer.getJSONArray("sources"))
            .put("field", field).put("pressedAt", pressed / 1000.0)
        packet.put("canConfirm", true)
        val receipt = runCatching { exchange(ctx, serviceName(key), key, packet) }.getOrNull() ?: return false
        if (receipt == "previewed:$id") return true
        val prefix = "previewed:$id:"
        if (!receipt.startsWith(prefix)) return false
        val ticket = runCatching { UUID.fromString(receipt.removePrefix(prefix)) }.getOrNull() ?: return false
        coredevices.ring.service.RecallClick.arm {
            withContext(Dispatchers.IO) {
                if (CloudAccount.read(ctx)?.scope != accountScope || Secrets.read(ctx, "mac") != key) return@withContext false
                val command = JSONObject().put("type", "recall.insert").put("ticket", ticket.toString())
                // An absent receipt is ambiguous. Avoid triggering a second action.
                runCatching { exchange(ctx, serviceName(key), key, command) != "inactive" }.getOrDefault(true)
            }
        }
        return true
    }

    data class CaptureRoute(val target: String, val field: String? = null, val peer: String? = null, val page: Boolean = false, val gesture: Long? = null)

    fun resolveCapture(ctx: Context, pressed: Long): CaptureRoute {
        val key = Secrets.read(ctx, "mac")
        val gesture = ctx.book().getStringSet("mac.pageGestures", emptySet()).orEmpty().mapNotNull(String::toLongOrNull)
            .filter { pressed - it in 0L..40000L }.maxOrNull()
        val pending = if (key != null && gesture != null) CaptureRoute("mac", peer = serviceName(key), page = true, gesture = gesture) else null
        if (pressed <= 0 || System.currentTimeMillis() - pressed !in 0L..120000L) return pending ?: CaptureRoute("notebook")
        val phone = JotringKeyboard.atPress(pressed)
        if (key != null) {
            val probe = probeFocus(ctx, key, pressed, phone, "claim")
            if (probe == null && pending != null) return pending
            if (probe?.field != null) return CaptureRoute("mac", probe.field, serviceName(key), page = probe.durablePage)
        }
        return phone?.let { CaptureRoute("android", it.token) } ?: CaptureRoute("notebook")
    }

    enum class Destination { Notebook, Handled, Retry }
    fun route(ctx: Context, entry: Entry, pressed: Long): Destination {
        if (entry.dictationTarget == null) return Destination.Notebook
        val prefs = ctx.book()
        val field = prefs.getString("speech.field." + entry.id, null)
        if (prefs.getBoolean("speech.page." + entry.id, false)) {
            val key = Secrets.read(ctx, "mac") ?: return Destination.Handled
            if (serviceName(key) != prefs.getString("speech.peer." + entry.id, null)) return Destination.Handled
            val packet = JSONObject().put("type", "page.comment").put("recordingID", entry.id)
                .put("words", entry.text).put("pressedAt", pressed / 1000.0).put("token", field)
            if (prefs.contains("speech.gesture." + entry.id)) packet.put("gesture", prefs.getLong("speech.gesture." + entry.id, 0) / 1000.0)
            return when (runCatching { exchange(ctx, serviceName(key), key, packet) }.getOrNull()) {
                "annotated:" + entry.id, "unavailable:" + entry.id -> Destination.Handled
                else -> Destination.Retry
            }
        }
        if (field == null) return Destination.Handled
        if (System.currentTimeMillis() - pressed !in 0L..120000L) return Destination.Handled
        if (entry.dictationTarget == "android") {
            JotringKeyboard.offer(entry, field)
            return Destination.Handled
        }
        val key = Secrets.read(ctx, "mac") ?: return Destination.Handled
        if (serviceName(key) != prefs.getString("speech.peer." + entry.id, null)) return Destination.Handled
        val note = JSONObject().put("id", entry.id).put("time", pressed / 1000.0).put("text", entry.text).put("field", field)
            .put("requestInsertionReceipt", true)
        val sendMs = System.currentTimeMillis()
        val reply = runCatching { exchange(ctx, serviceName(key), key, note) }.getOrNull()
        val outcome = when (reply) {
            "annotated:" + entry.id -> "annotated"
            "inserted:" + entry.id -> "inserted"
            "saved:" + entry.id -> "saved"
            "received:" + entry.id -> "received"
            else -> "unconfirmed"
        }
        android.util.Log.i("DictationTiming", "pressMs=$pressed sendMs=$sendMs receiptMs=${System.currentTimeMillis()} outcome=$outcome")
        if (reply == "annotated:" + entry.id) return Destination.Handled
        val inserted = when (reply) {
            "inserted:" + entry.id -> true
            "saved:" + entry.id -> false
            "received:" + entry.id, "deferred:" + entry.id -> null
            else -> return Destination.Retry
        }
        if (reply != "deferred:" + entry.id) delivered.value = Delivery(pressed, entry.text, inserted)
        return Destination.Handled
    }
}
