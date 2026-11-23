package coredevices.jotring

import android.content.Context
import android.util.Log
import coredevices.haversine.KMPHaversineSatelliteManager
import coredevices.ring.database.Preferences
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import org.koin.core.component.KoinComponent
import org.koin.core.component.get
import coredevices.ring.service.RingSync

internal object CaptureState : KoinComponent {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val recording = MutableStateFlow(false)
    private val uploads = MutableStateFlow(emptySet<String>())
    val activity = combine(recording, uploads) { held, pending ->
        if (held) "recording" else if (pending.isNotEmpty()) "transcribing" else "idle"
    }.stateIn(scope, SharingStarted.Eagerly, "idle")
    fun transcribing(id: String, active: Boolean) { uploads.update { if (active) it + id else it - id } }
    private data class ButtonSample(val id: String, val held: Boolean, val time: Long, val foreground: Boolean = false)
    private val foregroundSamples = MutableSharedFlow<ButtonSample>(extraBufferCapacity = 32,
        onBufferOverflow = kotlinx.coroutines.channels.BufferOverflow.DROP_OLDEST)
    fun foregroundPacket(id: String, held: Boolean, time: Long) {
        foregroundSamples.tryEmit(ButtonSample(id, held, time, foreground = true))
    }
    private var started = false
    @OptIn(ExperimentalCoroutinesApi::class)
    @Synchronized fun start(context: Context) {
        if (started) return
        started = true
        val ctx = context.applicationContext
        val manager = get<KMPHaversineSatelliteManager>()
        scope.launch {
            get<Preferences>().ringPaired.collectLatest { id ->
                recording.value = false
                if (id == null) return@collectLatest
                fun matches(other: String) = other.replace(":", "").equals(id.replace(":", ""), true)
                val packets = manager.advertisements.mapNotNull { packet ->
                    packet.inCollectionState?.let { ButtonSample(packet.id, it, packet.timestamp.toEpochMilliseconds()) }
                }
                val releases = get<RingSync>().buttonReleases.map { (ring, time) ->
                    ButtonSample(ring, false, time.toEpochMilliseconds())
                }
                var newest = 0L
                var latestForeground = 0L
                merge(packets, foregroundSamples, releases).filter { sample ->
                    if (!matches(sample.id)) return@filter false
                    // The SDK stamps packets at delivery, the foreground scan at radio receipt.
                    // Allow the direct scanner to correct a slightly newer SDK timestamp.
                    if (sample.time < newest && !(sample.foreground && newest - sample.time <= 300 && sample.time >= latestForeground)) return@filter false
                    if (sample.held && System.currentTimeMillis() - sample.time !in 0L..3000L) return@filter false
                    // The SDK may deliver a cached positive after the unbatched scanner saw a release.
                    if (sample.held && !sample.foreground && sample.time - latestForeground < 2000) return@filter false
                    if (sample.foreground) latestForeground = sample.time
                    newest = maxOf(newest, sample.time)
                    true
                }.collectLatest { sample ->
                    if (recording.value != sample.held) {
                        val age = System.currentTimeMillis() - sample.time
                        Log.d("JotringCapture", "Recording ${if (sample.held) "started" else "cleared"}, event age ${age}ms")
                    }
                    recording.value = sample.held
                    if (sample.held) { delay(60000); recording.value = false }
                }
            }
        }
        scope.launch(Dispatchers.IO) {
            activity.dropWhile { it == "idle" }.collectLatest { value ->
                do {
                    MacLink.capture(ctx, value, System.currentTimeMillis() / 1000.0)
                    if (value != "idle") delay(4000)
                } while (value != "idle")
            }
        }
    }
}
