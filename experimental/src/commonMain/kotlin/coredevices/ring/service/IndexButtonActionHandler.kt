package coredevices.ring.service

import co.touchlab.kermit.Logger
import coredevices.ring.external.indexwebhook.IndexWebhookApi
import coredevices.ring.service.button.GestureDestination
import coredevices.ring.service.button.GestureRoutingPreferences
import coredevices.ring.service.button.RingGesture
import coredevices.ring.service.recordings.RecordingProcessingQueue
import kotlinx.coroutines.CancellationException
import kotlin.time.Clock

internal enum class MacRingCommand(val sequence: String, val wire: String) {
    Cycle("short", "cycle"),
    Activate("short short", "activate"),
    Favorite("short short short", "favorite");

    companion object {
        fun fromSequence(sequence: String) = entries.firstOrNull { it.sequence == sequence.trim() }
    }
}

// Both phones use the Mac's authenticated, expiring activity report. Text focus
// is deliberately irrelevant: scrolling a web page counts as using the Mac.
object RingMediaRouting {
    fun destination(count: Int, picker: Boolean, state: String?, paired: Boolean,
                    macFirst: Boolean, mediaAvailable: Boolean): String {
        if (count !in 1..2) return if (paired) "mac" else "none"
        if (paired && (picker || state == "picker" || state == "approval")) return "mac"
        val reachable = paired && (state == "active" || state == "idle")
        if (count == 2 && reachable && (macFirst || state == "active")) return "mac"
        if (mediaAvailable) return "media"
        if (paired && count == 2 && state != "asleep") return "mac"
        return "none"
    }
}

enum class RingClickHint(val wireType: String) {
    Contact("ring.contact"), FollowUpAudio("ring.followUpAudio"), PickerStep("ring.pickerStep"),
    BroadcastStep("ring.broadcastStep")
}

/** A connected ring can stream the follow-up without broadcasting another button-down.
 * Only report chunks in the recording immediately following the same ring's double-click. */
internal class FollowUpAudioProgress {
    private var ringId = ""
    private var nextIndex = -1
    private var doubleReleased = 0L
    private var lastReport: Long? = null

    fun afterDouble(ring: String, index: Int, released: Long) {
        ringId = ring
        nextIndex = (index + 1) and 65535
        doubleReleased = released
        lastReport = null
    }

    fun chunk(ring: String, start: Int, index: Int, now: Long): Long? {
        if (ring != ringId || start != nextIndex || now - doubleReleased !in -250L..120_000L) return null
        val last = lastReport
        if (last == null && (start != index || now - doubleReleased > 12_000L)) return null
        if (last != null && now - last < 4000L) return null
        lastReport = now
        return doubleReleased
    }
}

class RingClickPreview(
    private val notify: (Long, RingClickHint) -> Unit = { observed, hint -> routeMacClickPreview(observed, hint) },
) {
    private var lastPacket = 0L
    private var sawHold = false

    fun packet(held: Boolean, observed: Long, now: Long) {
        if (now - observed !in -250L..1500L || observed < lastPacket) return
        lastPacket = observed
        if (held && !sawHold) notify(observed, RingClickHint.Contact)
        sawHold = held
    }
}

/** Advertisements contain a wrapping collection count. This provides visual feedback
 * during an open picker; only the transferred firmware sequence can run an action. */
class RingPickerBroadcasts(
    private val open: (Long) -> Boolean = ::macPickerOpen,
    private val preview: (Long, Int) -> Unit = { time, index ->
        routeMacClickPreview(time, RingClickHint.BroadcastStep, index)
    },
) {
    private var lastCount: Int? = null
    private var lastPacket = Long.MIN_VALUE
    private var down: Long? = null
    private var lastRelease: Long? = null

    fun packet(held: Boolean, counter: Int, time: Long, now: Long) {
        if (now - time !in -250L..1500L || time < lastPacket) return
        lastPacket = time
        val count = counter and 255
        val previous = lastCount
        lastCount = count
        if (held) {
            if (down == null) down = time
            return
        }
        val started = down
        down = null
        if (previous == null || count == previous) return
        val earlier = lastRelease
        lastRelease = time
        if (((count - previous) and 255) != 1 || !open(time)) return
        if (started != null && time - started >= 400) return
        // During a quick sequence the release count also advances for each tap.
        if (earlier != null && (started ?: time) - earlier in 0L..350L) return
        preview(time, (count - 1) and 255)
    }
}

internal expect fun routeMacClickPreview(observed: Long, hint: RingClickHint, collection: Int? = null)
internal expect fun phoneMediaRoutingEnabled(): Boolean
expect fun macPickerOpen(released: Long): Boolean
internal expect fun routeMacCommand(command: MacRingCommand, released: Long, collectionStart: Int?): Boolean

class IndexButtonActionHandler(
    private val gestureRouting: GestureRoutingPreferences,
    sequenceRecorder: IndexButtonSequenceRecorder,
    private val webhookApi: IndexWebhookApi,
    private val recordingQueue: RecordingProcessingQueue,
) {
    companion object {
        private val logger = Logger.withTag("IndexButtonActionHandler")
    }
    private val sequenceEvents = sequenceRecorder.gestureEvents()

    suspend fun handleButtonActions() {
        sequenceEvents.collect { event ->
            val presses = event.sequence.trim().parseAsButtonSequence()
            val released = event.releaseTimestamp?.toEpochMilliseconds()
            val command = MacRingCommand.fromSequence(event.sequence)
            if (command != null && released != null) {
                coredevices.jotring.jotringAgent.report("click", clicks = presses.size, released = released)
            }
            val mediaRouting = command != null && phoneMediaRoutingEnabled()
            if (mediaRouting && (released == null || Clock.System.now().toEpochMilliseconds() - released !in -250L..6000L)) {
                return@collect // Recovered recordings must never control today's player.
            }
            if (released != null && command != null) {
                if (command == MacRingCommand.Cycle && !macPickerOpen(released)) {
                    if (RecallClick.consume(released)) return@collect
                    val action = gestureRouting.buttonActionFor(presses)
                    if (action != null && (!mediaRouting || action is ButtonAction.Webhook || action is ButtonAction.AgentCommand)) {
                        handleSequence(presses)
                        return@collect
                    }
                }
                if (routeMacCommand(command, released, event.collectionStartIndex)) return@collect
            }
            handleSequence(presses)
        }
    }

    private suspend fun handleSequence(buttonPresses: List<ButtonPress>) {
        val action = gestureRouting.buttonActionFor(buttonPresses) ?: return
        try {
            when (action) {
                ButtonAction.PlayPause -> onPlayPause()
                ButtonAction.NextTrack -> onNextTrack()
                ButtonAction.PreviousTrack -> onPreviousTrack()
                is ButtonAction.Webhook -> webhookApi.sendButtonEventIfEnabled(action.gesture, Clock.System.now())
                is ButtonAction.AgentCommand -> recordingQueue.queueTextProcessing(
                    action.command,
                    buttonSequence = action.buttonSequence,
                )
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            logger.e(e) { "Failed to handle button action" }
            return
        }
        logger.i("Handled button action for sequence: ${buttonPresses.joinToString(", ") { it.name }}")
    }
}

sealed interface ButtonAction {
    data object PlayPause : ButtonAction
    data object NextTrack : ButtonAction
    data object PreviousTrack : ButtonAction
    data class Webhook(val gesture: RingGesture) : ButtonAction
    data class AgentCommand(val command: String, val buttonSequence: String) : ButtonAction
}

private val routingLogger = Logger.withTag("IndexButtonActionHandler")

/** What a click sequence should do under the current routes, or null when nothing. */
internal fun GestureRoutingPreferences.buttonActionFor(buttonPresses: List<ButtonPress>): ButtonAction? {
    val gesture = RingGesture.forSequence(buttonPresses)?.takeIf { it.isClick } ?: return null
    return when (destinationFor(gesture)) {
        GestureDestination.PlayPause -> ButtonAction.PlayPause
        GestureDestination.NextTrack -> ButtonAction.NextTrack
        GestureDestination.PreviousTrack -> ButtonAction.PreviousTrack
        GestureDestination.Webhook -> ButtonAction.Webhook(gesture)
        GestureDestination.AgentCommand -> {
            val command = commandFor(gesture).trim()
            if (command.isEmpty()) {
                routingLogger.w { "$gesture is routed to an agent command but none is set" }
                return null
            }
            ButtonAction.AgentCommand(
                command = command,
                buttonSequence = buttonPresses.toButtonSequenceString(),
            )
        }
        else -> null
    }
}
