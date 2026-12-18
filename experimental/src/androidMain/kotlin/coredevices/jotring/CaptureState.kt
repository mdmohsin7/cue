package coredevices.jotring

import android.content.Context
import coredevices.ring.database.Preferences
import coredevices.ring.service.RingButtonRelease
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import org.koin.core.component.KoinComponent
import org.koin.core.component.get
import coredevices.ring.service.RingSync

internal object CaptureState : KoinComponent {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val radio = MutableStateFlow("idle")
    private val press = MutableStateFlow<Long?>(null)
    private val target = MutableStateFlow<String?>(null)
    val recordingLabel = target.map {
        when (it) {
            "mac" -> "Dictation · Mac"
            "android" -> "Dictation · Android"
            "notebook" -> "Capture · Notebook"
            else -> "Recording on ring"
        }
    }.stateIn(scope, SharingStarted.Eagerly, "Recording on ring")
    private val uploads = MutableStateFlow(emptySet<String>())
    val activity = combine(radio, uploads) { phase, pending ->
        if (phase != "recording" && pending.isNotEmpty()) "transcribing" else phase
    }.stateIn(scope, SharingStarted.Eagerly, "idle")
    private sealed interface Signal {
        data class Packet(val id: String, val held: Boolean, val count: Int, val time: Long, val direct: Boolean) : Signal
        data class Release(val event: RingButtonRelease) : Signal
        data class Audio(val time: Long) : Signal
        data class Speech(val pressedAt: Long) : Signal
    }

    private val packets = MutableSharedFlow<Signal.Packet>(extraBufferCapacity = 32,
        onBufferOverflow = kotlinx.coroutines.channels.BufferOverflow.DROP_OLDEST)
    private val speechStarts = MutableSharedFlow<Signal.Speech>(extraBufferCapacity = 8,
        onBufferOverflow = kotlinx.coroutines.channels.BufferOverflow.DROP_OLDEST)

    fun packet(id: String, held: Boolean, count: Int, time: Long, direct: Boolean) {
        packets.tryEmit(Signal.Packet(id, held, count, time, direct))
    }

    fun transcribing(id: String, active: Boolean, pressedAt: Long = 0) {
        uploads.update { if (active) it + id else it - id }
        if (active) speechStarts.tryEmit(Signal.Speech(pressedAt))
    }
    private var started = false
    @OptIn(ExperimentalCoroutinesApi::class)
    @Synchronized fun start(context: Context) {
        if (started) return
        started = true
        val ctx = context.applicationContext
        scope.launch {
            activity.dropWhile { it == "idle" }.collect { stage ->
                // Speech workers report their own transitions with a recording ID.
                if (stage != "transcribing") jotringAgent.report(stage)
            }
        }
        scope.launch {
            get<Preferences>().ringPaired.collectLatest { id ->
                radio.value = "idle"
                press.value = null
                target.value = null
                if (id == null) return@collectLatest
                val sync = get<RingSync>()
                fun matches(other: String) = other.replace(":", "").equals(id.replace(":", ""), true)
                val evidence = RingCaptureEvidence()
                val clickPreview = coredevices.ring.service.RingClickPreview()
                val pickerBroadcasts = coredevices.ring.service.RingPickerBroadcasts()
                fun publish() {
                    val activePress = evidence.pressedAt.takeUnless { evidence.receiving }
                    if (press.value != activePress) {
                        target.value = null
                        press.value = activePress
                    }
                    radio.value = when {
                        evidence.receiving -> "receiving"
                        activePress != null -> "recording"
                        else -> "idle"
                    }
                }
                merge(packets.filter { matches(it.id) }, speechStarts,
                    sync.ongoingAudio.filter { matches(it.first) }.map { Signal.Audio(it.second.toEpochMilliseconds()) },
                    sync.buttonReleases.filter { matches(it.ringId) }.map { Signal.Release(it) }
                ).collectLatest { signal ->
                    val now = System.currentTimeMillis()
                    when (signal) {
                        is Signal.Packet -> {
                            clickPreview.packet(signal.held, signal.time, now)
                            pickerBroadcasts.packet(signal.held, signal.count, signal.time, now)
                            evidence.packet(signal.held, signal.count, signal.time, signal.direct, now)
                        }
                        is Signal.Audio -> evidence.audio(signal.time, now)
                        is Signal.Release -> with(signal.event) {
                            val expectsSpeech = !isClick && SpeechProvider.selected(ctx).configured(ctx) && uploads.value.isEmpty()
                            evidence.release(time.toEpochMilliseconds(), collectionStart, collectionEnd, expectsSpeech, now)
                        }
                        is Signal.Speech -> evidence.speechStarted(signal.pressedAt)
                    }
                    evidence.expire(now)
                    publish()
                    if (evidence.deadline > now) {
                        delay(evidence.deadline - now)
                        evidence.expire(evidence.deadline)
                        publish()
                    }
                }
            }
        }
        scope.launch(Dispatchers.IO) {
            press.collectLatest { time ->
                if (time != null) {
                    val result = MacLink.previewTarget(ctx, time)
                    if (press.value == time) target.value = result
                }
            }
        }
        scope.launch(Dispatchers.IO) {
            combine(activity, target) { state, hint -> state to hint.takeIf { state == "recording" } }
                .distinctUntilChanged().dropWhile { it.first == "idle" }.collectLatest { (value, hint) ->
                do {
                    MacLink.capture(ctx, value, System.currentTimeMillis() / 1000.0, hint, press.value)
                    if (value != "idle") delay(4000)
                } while (value != "idle")
            }
        }
    }
}
