package coredevices.ring.service

import com.russhwolf.settings.MapSettings
import coredevices.ring.database.PreferencesImpl
import coredevices.ring.service.button.GestureDestination
import coredevices.ring.service.button.GestureRoutingPreferences
import coredevices.ring.service.button.RingGesture
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class IndexButtonActionHandlerTest {
    @Test
    fun onlyFreshReleasedCounterAdvancesPreviewAGesture() {
        val previews = mutableListOf<Pair<Long, RingClickHint>>()
        val ring = RingClickPreview { at, hint -> previews.add(at to hint) }
        fun packet(count: Int, time: Long, held: Boolean = false, now: Long = time) =
            ring.packet(held, count, time, now)
        packet(255, 1000)
        packet(1, 1500)
        packet(1, 1500)
        packet(2, 1400)
        packet(2, 1800, held = true)
        packet(2, 1801, held = true)
        packet(3, 2000)
        packet(5, 2100, now = 6000)
        packet(19, 7000)
        packet(20, 100000)
        packet(21, 100100)
        assertEquals(listOf(1500L to RingClickHint.Reading, 1800L to RingClickHint.Contact, 100100L to RingClickHint.Reading), previews)
    }

    @Test
    fun onlyTheRecordingFollowingTheSameDoubleClickReportsAudio() {
        val progress = FollowUpAudioProgress()
        progress.afterDouble("ring", 936, 7000)
        assertNull(progress.chunk("other", 937, 937, 10787))
        assertNull(progress.chunk("ring", 938, 938, 10787))
        assertEquals(7000L, progress.chunk("ring", 937, 937, 10787))
        assertNull(progress.chunk("ring", 937, 938, 11382))
        assertEquals(7000L, progress.chunk("ring", 937, 945, 15394))
        progress.afterDouble("ring", 65535, 21000)
        assertNull(progress.chunk("ring", 0, 0, 40000))
    }

    @Test
    fun recallOnlyConsumesANewClickOnce() = kotlinx.coroutines.test.runTest {
        val before = kotlin.time.Clock.System.now().toEpochMilliseconds() - 1_000
        var count = 0
        RecallClick.arm { count++; true }
        assertEquals(false, RecallClick.consume(before))
        val release = kotlin.time.Clock.System.now().toEpochMilliseconds()
        assertEquals(true, RecallClick.consume(release))
        assertEquals(false, RecallClick.consume(release))
        assertEquals(1, count)
    }


    private val routing = GestureRoutingPreferences(MapSettings(), PreferencesImpl(MapSettings()))

    private val click = listOf(ButtonPress.Short)
    private val doubleClick = listOf(ButtonPress.Short, ButtonPress.Short)

    @Test
    fun musicRoutesMapToMediaActions() {
        routing.setRoute(RingGesture.Click, GestureDestination.PlayPause)
        routing.setRoute(RingGesture.DoubleClick, GestureDestination.NextTrack)

        assertEquals(ButtonAction.PlayPause, routing.buttonActionFor(click))
        assertEquals(ButtonAction.NextTrack, routing.buttonActionFor(doubleClick))
    }

    @Test
    fun webhookRouteCarriesTheGesture() {
        routing.setRoute(RingGesture.DoubleClick, GestureDestination.Webhook)

        assertEquals(ButtonAction.Webhook(RingGesture.DoubleClick), routing.buttonActionFor(doubleClick))
    }

    @Test
    fun agentCommandRouteCarriesTheTrimmedCommandAndSequence() {
        routing.setRoute(RingGesture.DoubleClick, GestureDestination.AgentCommand)
        routing.setCommand(RingGesture.DoubleClick, "  Unlock front door ")

        assertEquals(
            ButtonAction.AgentCommand(command = "Unlock front door", buttonSequence = "short short"),
            routing.buttonActionFor(doubleClick),
        )
    }

    @Test
    fun agentCommandRouteWithoutACommandDoesNothing() {
        routing.setRoute(RingGesture.Click, GestureDestination.AgentCommand)
        routing.setCommand(RingGesture.Click, "   ")

        assertNull(routing.buttonActionFor(click))
    }

    @Test
    fun nothingAndUnknownSequencesDoNothing() {
        routing.setRoute(RingGesture.Click, GestureDestination.Nothing)

        assertNull(routing.buttonActionFor(click))
        assertNull(routing.buttonActionFor(listOf(ButtonPress.Long, ButtonPress.Long)))
    }

    @Test
    fun recordingGesturesAreNotButtonActions() {
        routing.setRoute(RingGesture.Hold, GestureDestination.IndexAgent)

        assertNull(routing.buttonActionFor(listOf(ButtonPress.Long)))
    }
}
