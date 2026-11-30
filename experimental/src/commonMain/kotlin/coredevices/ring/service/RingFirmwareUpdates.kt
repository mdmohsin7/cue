package coredevices.ring.service

import coredevices.haversine.KMPHaversineSatellite
import coredevices.haversine.KMPHaversineSatelliteManager
import coredevices.haversine.SatelliteStatus
import coredevices.ring.database.Preferences
import coredevices.util.sha256
import io.ktor.client.HttpClient
import io.ktor.client.request.get
import io.ktor.client.statement.bodyAsChannel
import io.ktor.http.Url
import io.ktor.http.isSuccess
import io.ktor.utils.io.readRemaining
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.io.readByteArray
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlin.io.encoding.Base64
import org.koin.core.component.KoinComponent
import org.koin.core.component.inject
import org.koin.core.component.get

@Serializable
data class RingRelease(val hardware: String, val version: String, val sha256: String)
@Serializable
private data class FirmwareCatalog(val release: RingRelease?)
@Serializable
private data class RingImage(val firmwareVersionMajor: Int, val firmwareVersionMinor: Int,
    val hardwareVersionMajor: Int, val hardwareVersionMinor: Int, val image: String)

internal fun ringVersion(value: String): Int? {
    val parts = value.removePrefix("v").split(".")
    if (parts.size !in 2..3 || (parts.size == 3 && parts.last() != "0")) return null
    val numbers = parts.take(2).map { it.toIntOrNull()?.takeIf { n -> n in 0..255 } ?: return null }
    return numbers[0] * 256 + numbers[1]
}

internal fun verifiedRingImage(bytes: ByteArray, release: RingRelease): String {
    require(sha256(bytes).toHexString() == release.sha256) { "Firmware download failed integrity verification." }
    val text = bytes.decodeToString(throwOnInvalidSequence = true)
    val img = Json.decodeFromString<RingImage>(text)
    require("${img.hardwareVersionMajor}.${img.hardwareVersionMinor}" == release.hardware &&
        "${img.firmwareVersionMajor}.${img.firmwareVersionMinor}" == release.version && img.image.isNotBlank()) {
        "Firmware file does not match this release."
    }
    require(Base64.decode(img.image).isNotEmpty()) { "Firmware package contains no image." }
    return text
}

enum class RingUpdatePhase { Idle, Checking, Available, Downloading, Waiting, Installing, Result }

data class RingUpdateStatus internal constructor(
    val ringId: String = "", val phase: RingUpdatePhase = RingUpdatePhase.Idle, val message: String = "",
    internal val origin: String = "", internal val release: RingRelease? = null, internal val image: String? = null
) {
    val canInstall get() = phase == RingUpdatePhase.Available
    val busy get() = phase in setOf(RingUpdatePhase.Checking, RingUpdatePhase.Downloading, RingUpdatePhase.Waiting, RingUpdatePhase.Installing)
}

class RingFirmwareUpdates(private val client: HttpClient, private val scope: RecordingBackgroundScope) : KoinComponent {
    private val current = MutableStateFlow(RingUpdateStatus())
    val status = current.asStateFlow()
    private val prefs: Preferences by inject()
    private fun same(a: String?, b: String?) = a != null && b != null && a.replace(":", "").equals(b.replace(":", ""), true)

    private suspend fun ring(id: String): KMPHaversineSatellite {
        check(same(prefs.ringPaired.value, id)) { "The paired ring changed. Check again." }
        val manager = get<KMPHaversineSatelliteManager>()
        return manager.lastRing.value?.takeIf { same(it.id, id) }
            ?: manager.getSatelliteById(id)?.takeIf { same(it.id, id) }
            ?: error("Wake your ring nearby and check again.")
    }

    private suspend fun download(url: String, limit: Int): ByteArray = withTimeoutOrNull(30_000) {
        val response = client.get(url)
        check(response.status.isSuccess()) { "Firmware server unavailable. Check again." }
        val data = response.bodyAsChannel().readRemaining(limit.toLong() + 1).readByteArray()
        require(data.size in 1..limit) { "Invalid firmware response." }
        data
    } ?: error("The firmware server timed out. Check again.")

    private fun eligible(device: KMPHaversineSatellite, release: RingRelease): Boolean {
        val s = device.state.value ?: return false
        val installed = ringVersion(s.firmwareVersion) ?: return false
        val offered = ringVersion(release.version) ?: return false
        return !s.isInFailsafeMode && release.hardware == "${s.hardwareVersion.first}.${s.hardwareVersion.second}" && offered > installed
    }

    private fun finish(from: RingUpdateStatus, message: String) {
        current.compareAndSet(from, RingUpdateStatus(from.ringId, RingUpdatePhase.Result, message))
    }

    fun check(id: String, server: String) {
        val previous = current.value
        if (previous.busy && same(previous.ringId, prefs.ringPaired.value)) return
        val checking = RingUpdateStatus(id, RingUpdatePhase.Checking, "Checking for updates…", server.trimEnd('/'))
        if (!current.compareAndSet(previous, checking)) return
        scope.launch {
            try {
                check(server.isNotBlank()) { "Set up a Jotring server to check for updates." }
                val url = Url(server)
                require(url.protocol.name == "https" || (url.protocol.name == "http" && url.host in setOf("localhost", "127.0.0.1", "10.0.2.2", "::1"))) { "Use a secure firmware server." }
                val device = ring(id)
                val s = device.state.value ?: error("Wake your ring nearby and check again.")
                check(!s.isInFailsafeMode) { "The ring is in recovery. Reconnect after recovery finishes." }
                val hw = "${s.hardwareVersion.first}.${s.hardwareVersion.second}"
                check(ringVersion(hw) != null && s.hardwareVersion.first > 0 && ringVersion(s.firmwareVersion) != null) { "Wake the ring to read its version." }
                val result = Json.decodeFromString<FirmwareCatalog>(download("${checking.origin}/v1/ring/firmware?hardware=$hw", 4096).decodeToString())
                val release = result.release
                if (release == null) finish(checking, "No firmware release published for this ring.")
                else {
                    require(release.hardware == hw && ringVersion(release.version) != null && release.sha256.matches(Regex("[a-f0-9]{64}"))) { "Invalid firmware catalog." }
                    if (eligible(device, release)) current.compareAndSet(checking, checking.copy(phase = RingUpdatePhase.Available,
                        message = "Version ${release.version} is available.", release = release))
                    else finish(checking, "No newer compatible release.")
                }
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) { finish(checking, e.message?.takeIf { e is IllegalStateException || e is IllegalArgumentException } ?: "Couldn’t check for updates. Try again.") }
        }
    }

    fun install(id: String, server: String) {
        val offer = current.value
        val release = offer.release ?: return
        if (!offer.canInstall || !same(offer.ringId, id)) return
        if (server.trimEnd('/') != offer.origin) { finish(offer, "Server changed. Check again."); return }
        val loading = offer.copy(phase = RingUpdatePhase.Downloading, message = "Downloading firmware…")
        if (!current.compareAndSet(offer, loading)) return
        scope.launch {
            try {
                val path = "${offer.origin}/v1/ring/firmware?hardware=${release.hardware}&sha256=${release.sha256}"
                val image = verifiedRingImage(download(path, 1024 * 1024), release)
                check(eligible(ring(id), release)) { "Ring version changed. Check again." }
                val waiting = loading.copy(phase = RingUpdatePhase.Waiting, message = "Wake the ring and keep it near your phone.", image = image)
                if (current.compareAndSet(loading, waiting)) {
                    delay(90_000)
                    finish(waiting, "Update did not start. Wake the ring and check again.")
                }
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) { finish(loading, "Couldn’t prepare this firmware. Check again.") }
        }
    }

    fun approvedImage(device: KMPHaversineSatellite): String? {
        val s = current.value
        if (s.phase !in setOf(RingUpdatePhase.Waiting, RingUpdatePhase.Installing) ||
            !same(s.ringId, device.id) || !same(prefs.ringPaired.value, device.id)) return null
        val release = s.release ?: return null
        return s.image?.takeIf { eligible(device, release) }
    }

    fun observed(event: SatelliteStatus.FirmwareUpdating) {
        val s = current.value
        if (!same(s.ringId, event.satellite.id) || s.phase !in setOf(RingUpdatePhase.Waiting, RingUpdatePhase.Installing)) return
        val target = when (event) {
            is SatelliteStatus.FirmwareUpdating.Started -> event.newVersion
            is SatelliteStatus.FirmwareUpdating.Success -> event.newVersion
            is SatelliteStatus.FirmwareUpdating.Failed -> event.newVersion
            is SatelliteStatus.FirmwareUpdating.NotStarted -> event.newVersion
            else -> return
        }
        if (ringVersion(target) != s.release?.let { ringVersion(it.version) }) return
        when (event) {
            is SatelliteStatus.FirmwareUpdating.Started -> {
                val active = s.copy(phase = RingUpdatePhase.Installing, message = "Updating firmware. Keep the ring nearby.")
                if (current.compareAndSet(s, active)) scope.launch {
                    delay(300_000)
                    finish(active, "Update result unknown. Reconnect and check the ring’s version.")
                }
            }
            is SatelliteStatus.FirmwareUpdating.Success -> finish(s, "Firmware update complete.")
            is SatelliteStatus.FirmwareUpdating.Failed -> finish(s, "Firmware update failed. Reconnect and check again.")
            is SatelliteStatus.FirmwareUpdating.NotStarted -> Unit // SDK retries while the approved offer is live.
        }
    }
}
