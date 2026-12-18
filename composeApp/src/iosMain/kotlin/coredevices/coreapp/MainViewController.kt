package coredevices.coreapp

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import HaversineSatelliteLibrary.HaversineAdvertisement
import HaversineSatelliteLibrary.HaversinePermissionsDelegateProtocol
import HaversineSatelliteLibrary.HaversineSatellite
import HaversineSatelliteLibrary.HaversineSatelliteManager
import HaversineSatelliteLibrary.HaversineSatelliteManagerListenerProtocol
import kotlinx.cinterop.ExperimentalForeignApi
import platform.darwin.NSObject
import platform.Foundation.timeIntervalSince1970
import coredevices.haversine.KMPHaversineSatelliteManager
import coredevices.libindex.database.BasePreferences
import coredevices.libindex.database.repository.RingTransferRepository
import coredevices.libindex.LibIndex
import coredevices.libindex.device.IndexPairingResult
import coredevices.libindex.device.InterviewedIndexDevice
import coredevices.libindex.device.KnownIndexDevice
import coredevices.libindex.device.PairableIndexDevice
import coredevices.ring.service.RingSync
import coredevices.ring.battery.RingBatteryLifeState
import coredevices.ring.battery.RingBatteryLifeStore
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import org.koin.core.component.KoinComponent
import org.koin.core.component.inject
import kotlin.math.roundToInt
import kotlin.time.Duration.Companion.seconds

class IndexAgent {
    private val named get() = coredevices.jotring.spokenAgents
    fun accountsController(scope: String) = androidx.compose.ui.window.ComposeUIViewController {
        val colors = if (androidx.compose.foundation.isSystemInDarkTheme()) {
            androidx.compose.material3.darkColorScheme(primary = Color(0xfff5f3ee), surface = Color(0xff1b1c1a),
                surfaceContainer = Color(0xff292a28), secondary = Color(0xff349361), onSecondary = Color.White,
                onSurface = Color(0xfff5f3ee), onSurfaceVariant = Color(0xffb9b6b0), outlineVariant = Color(0xff42403e))
        } else {
            androidx.compose.material3.lightColorScheme(primary = Color(0xff232722), surface = Color(0xfff3f3f1),
                surfaceContainer = Color.White, secondary = Color(0xff23764f), onSecondary = Color.White,
                onSurface = Color(0xff232722), onSurfaceVariant = Color(0xff65625d), outlineVariant = Color(0xffd6d8cf))
        }
        androidx.compose.material3.MaterialTheme(colorScheme = colors) {
            androidx.compose.material3.Surface(color = colors.surface) {
                coredevices.jotring.PersonalAgentAccounts(scope, horizontalInset = 16.dp)
            }
        }
    }
    fun addressedAt(pressed: Long, scope: String) = named.activeAt(pressed, scope)
    fun addressedTarget(text: String, pressed: Long, scope: String) = named.target(text, pressed, scope)
    @Throws(Exception::class) suspend fun deliverAddressed(id: String, uuid: String, text: String, pressed: Long, scope: String) = named.deliver(id, uuid, text, pressed, scope)
    fun armRecallInsert(confirm: ((Boolean) -> Unit) -> Unit) {
        coredevices.ring.service.RecallClick.arm {
            kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.Main) {
                kotlinx.coroutines.suspendCancellableCoroutine { continuation ->
                    confirm { accepted -> if (continuation.isActive) continuation.resumeWith(Result.success(accepted)) }
                }
            }
        }
    }

    @Throws(Exception::class) suspend fun gestureTitle() = service.gestureTitle()
    @Throws(Exception::class) suspend fun title() = service.title()
    private val service get() = coredevices.jotring.jotringAgent
    @Throws(Exception::class) suspend fun storedEndpoint() = service.storedEndpoint()
    fun supportsLiveStatus(endpoint: String) = service.supportsLiveStatus(endpoint)
    @Throws(Exception::class) suspend fun liveStatusEnabled() = service.liveStatusEnabled()
    @Throws(Exception::class) suspend fun setLiveStatus(enabled: Boolean) = service.setLiveStatus(enabled)
    fun reportRingStatus(stage: String, clip: String?) = service.reportCapture(stage, clip)
    @Throws(Exception::class) suspend fun saveWebhook(endpoint: String, token: String) = service.configure(endpoint, token)
    @Throws(Exception::class) suspend fun removeWebhook() = service.disconnect()
    @Throws(Exception::class) suspend fun setAskGesture(scope: String?) = service.setAskGesture(scope)
    @Throws(Exception::class) suspend fun setWebhookGesture(enabled: Boolean) = service.setGesture(enabled)
    fun grokDraftUrl(text: String) = service.grokDraftUrl(text)
    fun sessionUrl(id: String) = service.sessionUrl(id)
    fun status(id: String) = named.status(id) ?: service.status(id)
    @Throws(Exception::class) suspend fun send(id: String, text: String, target: String?) = service.send(id, text, target)
}

class IndexNoteAudio {
    @Throws(Exception::class)
    suspend fun recordingPath(id: String): String? =
        coredevices.ring.service.recordings.button.localNotebookRecording(id)
}

class NearbyIndex(val id: String, val name: String)

class RingFirmwareReading(val ringId: String, val message: String, val canInstall: Boolean, val busy: Boolean)

class RingPanelReading(
    val pairedId: String?,
    val name: String?,
    val firmware: String?,
    val serial: String?,
    val battery: String?,
    val scanning: Boolean,
    val nearby: List<NearbyIndex>,
)

/** Observes the existing companion. Only explicit scan, pair and signal actions use the radio. */
class IndexRingPanel : KoinComponent {
    private val index: LibIndex by inject()
    private val prefs: BasePreferences by inject()
    private val transfers: RingTransferRepository by inject()
    private val batteryStore: RingBatteryLifeStore by inject()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private var startedScan = false

    private val updates: coredevices.ring.service.RingFirmwareUpdates by inject()
    fun observeFirmware(receive: (RingFirmwareReading) -> Unit) {
        scope.launch { updates.status.collect { receive(RingFirmwareReading(it.ringId, it.message, it.canInstall, it.busy)) } }
    }
    fun checkFirmware(id: String, server: String) = updates.check(id, server)
    fun installFirmware(id: String, server: String) = updates.install(id, server)

    fun observe(receive: (RingPanelReading) -> Unit) {
        scope.launch {
            combine(index.rings, index.isScanning, batteryStore.changes, prefs.ringPaired) { rings, scanning, _, id ->
                Triple(rings, scanning, id)
            }.collectLatest { (rings, scanning, id) ->
                val paired = rings.filterIsInstance<KnownIndexDevice>().firstOrNull {
                    it.identifier.asString.equals(id, ignoreCase = true)
                }
                val details = paired as? InterviewedIndexDevice
                val serial = details?.serialNumber?.takeIf(String::isNotBlank) ?: batteryStore.connectedSerial(id)
                val battery = try {
                    when (val state = batteryStore.localState(serial)) {
                        is RingBatteryLifeState.Estimated -> if (state.replaceSoon) "Replace soon" else "About ${state.remainingPct}% remaining"
                        is RingBatteryLifeState.Learning -> "Learning · ${state.daysCollected} of ${state.daysNeeded} days"
                        else -> null
                    }
                } catch (e: CancellationException) { throw e }
                catch (_: Exception) { null }
                receive(RingPanelReading(id, paired?.name ?: prefs.ringPairedName.value, details?.firmwareVersion, serial, battery, scanning,
                    rings.filterIsInstance<PairableIndexDevice>().map { NearbyIndex(it.identifier.asString, it.name) }))
            }
        }
    }

    fun scan() {
        if (index.isScanning.value) {
            index.stopScan()
            startedScan = false
        } else {
            startedScan = true
            index.startScan()
        }
    }

    fun pair(id: String, finished: (String?) -> Unit) {
        scope.launch {
            val ring = index.rings.value.filterIsInstance<PairableIndexDevice>().firstOrNull { it.identifier.asString == id }
            if (ring == null) { finished("Ring is no longer nearby. Wake it and scan again."); return@launch }
            val message = try {
                when (ring.pair()) {
                    IndexPairingResult.Success -> { index.stopScan(); startedScan = false; null }
                    is IndexPairingResult.PairingFailure -> "Pairing failed. Check the Bluetooth prompt, then scan again."
                    is IndexPairingResult.EraseFailed -> "Setup did not finish. Wake the ring and try again."
                }
            } catch (e: CancellationException) { throw e }
            catch (_: Exception) { "Couldn’t pair. Wake the ring and try again." }
            finished(message)
        }
    }

    fun forget(id: String) {
        if (!id.equals(prefs.ringPaired.value, ignoreCase = true)) return
        prefs.setRingPaired(null)
        prefs.setRingPairedName(null)
        prefs.setRingPairingKeyHash(null)
    }

    fun repairSync(id: String, finished: (String?) -> Unit) {
        scope.launch {
            if (!id.equals(prefs.ringPaired.value, ignoreCase = true)) {
                finished("The paired ring has changed.")
                return@launch
            }
            try {
                // The same ring can keep its Bluetooth identifier after resetting its collection counter.
                transfers.markTransfersAsPreviousIndexIteration()
                prefs.setLastSyncIndex(null)
                finished(null)
            } catch (e: CancellationException) { throw e }
            catch (_: Exception) { finished("Couldn’t restart recording sync. Try again.") }
        }
    }

    fun checkSignal(id: String, finished: (String?) -> Unit) {
        scope.launch {
            val ring = index.rings.value.filterIsInstance<KnownIndexDevice>().firstOrNull { it.identifier.asString == id }
            val result = try {
                withTimeoutOrNull(15.seconds) { ring?.measureRSSI(10.seconds)?.deviceRSSI }?.takeIf { it.isFinite() && it < 0 }?.roundToInt()?.let { "$it dBm" }
            } catch (_: TimeoutCancellationException) { null }
            catch (e: CancellationException) { throw e }
            catch (_: Exception) { null }
            finished(result)
        }
    }

    fun close() {
        scope.cancel()
        if (startedScan) index.stopScan()
    }
}

object IndexMediaRouting {
    fun destination(count: Int, picker: Boolean, state: String?, paired: Boolean, macFirst: Boolean, mediaAvailable: Boolean) =
        coredevices.ring.service.RingMediaRouting.destination(count, picker, state, paired, macFirst, mediaAvailable)
}

object IndexRadioStartup {
    fun setWaiting(waiting: Boolean, reason: String) {
        if (waiting != isWaiting) {
            co.touchlab.kermit.Logger.withTag("PickerStartup").i { "waiting=$waiting reason=$reason" }
            coredevices.ring.service.RingScanStartup.setWaiting(waiting)
        }
    }
    val isWaiting get() = coredevices.ring.service.RingScanStartup.isWaiting
}

// Both sources carry the event time, so a delayed download from an earlier
// hold can't clear a new hold. Cached satellite state has no such timestamp.
@OptIn(ExperimentalForeignApi::class)
class IndexCaptureMonitor : KoinComponent {
    private val manager: KMPHaversineSatelliteManager by inject()
    private val sync: RingSync by inject()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)

    private var captureDelegate: HaversinePermissionsDelegateProtocol? = null
    private val foreground = kotlinx.coroutines.flow.MutableStateFlow(false)
    private var originalDelegate: HaversinePermissionsDelegateProtocol? = null
    private var ringId: String? = null
    private var receiver: ((Boolean, Double, Int) -> Unit)? = null
    private var packetListener: HaversineSatelliteManagerListenerProtocol? = null

    private val clickPreview = coredevices.ring.service.RingClickPreview()
    private val pickerBroadcasts = if (platform.Foundation.NSBundle.mainBundle.objectForInfoDictionaryKey("JotringClickBroadcastFirmware") == "YES") null
        else coredevices.ring.service.RingPickerBroadcasts()
    private val publishedResult = kotlinx.coroutines.flow.MutableStateFlow<Pair<Int, Double>?>(null)
    private var previousCounter = -1
    private var previousHeld = false
    private val prefs: BasePreferences by inject()
    private val fallbackLog = co.touchlab.kermit.Logger.withTag("PickerFallback")
    private var deadlineJob: Job? = null
    private var transferInFlight: CompletableDeferred<Unit>? = null
    private var listenUntil = 0.0

    fun startupPacket(held: Boolean, nextCounter: Int, observed: Double): Boolean {
        receiver?.invoke(held, observed, nextCounter)
        return needsTransfer(nextCounter)
    }

    fun receivedRadioResult(nextCounter: Int, observed: Double) {
        publishedResult.value = nextCounter to observed
    }

    private fun controlsEnabled() = platform.Foundation.NSUserDefaults.standardUserDefaults.boolForKey("mac.ringControls")

    private fun needsTransfer(counter: Int): Boolean =
        prefs.lastSyncIndex.value?.let { ((it + 1) and 255) != counter } ?: true

    // A bonded transfer temporarily stops advertisements. Give the final count
    // a short head start, but request the transfer even if the radio goes quiet.
    private fun scheduleFallback(packet: HaversineAdvertisement, counter: Int, deadline: Double) {
        deadlineJob?.cancel()
        deadlineJob = scope.launch {
            val wait = deadline * 1000 - kotlin.time.Clock.System.now().toEpochMilliseconds()
            delay(kotlin.math.ceil(wait).toLong().coerceAtLeast(0))
            transferInFlight?.await()
            val permissions = originalDelegate ?: return@launch
            if (!foreground.value || !controlsEnabled() || previousHeld || previousCounter != counter ||
                !needsTransfer(counter) || !packet.id().UUIDString.equals(ringId, ignoreCase = true) ||
                !permissions.shouldHandleAdvertisement(packet)) return@launch
            val satellite = manager.wrap.retrieveSatelliteForId(packet.id()) ?: return@launch
            if (!permissions.shouldHandleSatellite(satellite) || !permissions.shouldTransferCollectionsOn(satellite)) return@launch
            val finished = CompletableDeferred<Unit>()
            transferInFlight = finished
            val elapsed = kotlin.time.Clock.System.now().toEpochMilliseconds() - (packet.date().timeIntervalSince1970 * 1000).toLong()
            fallbackLog.i { "Requesting counter=$counter after ${elapsed}ms" }
            satellite.transferCollectionsWithCompletionHandler { error ->
                if (error != null) fallbackLog.w { "Transfer failed for counter=$counter: ${error.localizedDescription}" }
                finished.complete(Unit)
            }
        }
    }

    private fun waitingForClickResult(packet: HaversineAdvertisement, allowed: Boolean): Boolean {
        val time = packet.date().timeIntervalSince1970
        val count = packet.truncatedCollectionCount().toInt()
        val held = packet.inCollectionState()
        if (count != previousCounter || held != previousHeld) {
            deadlineJob?.cancel()
            previousCounter = count
            previousHeld = held
            listenUntil = time + 0.60
            if (!held && allowed && needsTransfer(count)) scheduleFallback(packet, count, listenUntil)
        }
        val result = publishedResult.value
        if (!held && result != null && result.first == count && time - result.second in -0.1..0.8) {
            listenUntil = 0.0
        }
        if (transferInFlight?.isActive == true) return true
        if (time < listenUntil) return true
        // The SDK can take this packet normally. It now owns the transfer.
        if (allowed) deadlineJob?.cancel()
        return false
    }

    private fun reportPacket(packet: HaversineAdvertisement) {
        if (!packet.id().UUIDString.equals(ringId, ignoreCase = true)) return
        val held = packet.inCollectionState()
        val time = packet.date().timeIntervalSince1970
        val count = packet.truncatedCollectionCount().toInt()
        scope.launch(Dispatchers.Main.immediate) {
            val now = kotlin.time.Clock.System.now().toEpochMilliseconds()
            val observed = (time * 1000).toLong()
            clickPreview.packet(held, observed, now)
            pickerBroadcasts?.packet(held, count, observed, now)
            receiver?.invoke(held, time, count)
        }
    }
    private var keyboardVisible: (() -> Boolean)? = null

    fun setForeground(active: Boolean) {
        val environment = manager.wrap.environment()
        foreground.value = active
        if (!active) { deadlineJob?.cancel(); previousCounter = -1 }
        if (captureDelegate != null && environment.permissionsDelegate() == captureDelegate) return
        val id = ringId ?: return
        val original = environment.permissionsDelegate() ?: return
        // The keyboard can be in another app. Observe its ring immediately in either
        // lifecycle state, preserving the SDK's normal background transfer decisions.
        val observer = object : NSObject(), HaversinePermissionsDelegateProtocol {
            override fun shouldHandleAdvertisement(advertisement: HaversineAdvertisement): Boolean {
                if (!advertisement.id().UUIDString.equals(id, ignoreCase = true)) {
                    return original.shouldHandleAdvertisement(advertisement)
                }
                val held = advertisement.inCollectionState()
                reportPacket(advertisement)
                val allowed = original.shouldHandleAdvertisement(advertisement)
                if (pickerBroadcasts == null && foreground.value &&
                    controlsEnabled() && waitingForClickResult(advertisement, allowed)) return false
                if (!allowed || !held) return allowed
                // Dictation needs release advertisements. In the Mac action picker let the
                // SDK service the ring on contact so click metadata can arrive sooner.
                if (keyboardVisible?.invoke() == true) return false
                return !foreground.value || coredevices.ring.service.macPickerOpen(
                    (advertisement.date().timeIntervalSince1970 * 1000).toLong()
                )
            }

            override fun shouldHandleSatellite(satellite: HaversineSatellite): Boolean =
                original.shouldHandleSatellite(satellite)

            override fun shouldTransferCollectionsOn(satellite: HaversineSatellite): Boolean =
                original.shouldTransferCollectionsOn(satellite)
        }
        originalDelegate = original
        captureDelegate = observer
        environment.setPermissionsDelegate(observer)
    }

    fun observe(id: String, keyboardActive: () -> Boolean, changed: (Boolean, Double, Int) -> Unit, released: (Double, Int?, Int?, Boolean) -> Unit, audioProgress: (Double) -> Unit) {
        keyboardVisible = keyboardActive
        ringId = id
        receiver = changed
        fun matches(value: String) = value.replace(":", "").equals(id.replace(":", ""), ignoreCase = true)
        // Listen to the native packet on both delivery paths. The SDK flow drops
        // the collection count, which distinguishes repeated packets after a release.
        val listener = object : NSObject(), HaversineSatelliteManagerListenerProtocol {
            override fun satelliteManagerDidDiscoverSatellite(manager: HaversineSatelliteManager, satellite: HaversineSatellite) = Unit
            override fun satelliteManager(manager: HaversineSatelliteManager, didEncounterBluetoothFailure: Long, forSatellite: HaversineSatellite) = Unit
            override fun satelliteManager(manager: HaversineSatelliteManager, didReceiveAdvertisement: HaversineAdvertisement) =
                reportPacket(didReceiveAdvertisement)
        }
        packetListener = listener
        manager.wrap.addListener(listener)
        scope.launch {
            sync.ongoingAudio.collect { (ring, time) ->
                if (matches(ring)) audioProgress(time.toEpochMilliseconds() / 1000.0)
            }
        }
        scope.launch {
            sync.buttonReleases.collect { event ->
                if (matches(event.ringId)) released(event.time.toEpochMilliseconds() / 1000.0, event.collectionStart, event.collectionEnd, event.isClick)
            }
        }
    }

    fun close() {
        val environment = manager.wrap.environment()
        if (captureDelegate != null && environment.permissionsDelegate() == captureDelegate) {
            environment.setPermissionsDelegate(originalDelegate)
        }
        packetListener?.let { manager.wrap.removeListener(it) }
        packetListener = null
        captureDelegate = null
        originalDelegate = null
        receiver = null
        keyboardVisible = null
        scope.cancel()
    }
}
