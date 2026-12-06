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
    fun routeMediaAndPickerClicks() {
        fun route(count: Int, state: String?, music: Boolean = true, first: Boolean = false,
                  picker: Boolean = false, paired: Boolean = true) =
            RingMediaRouting.destination(count, picker, state, paired, first, music)
        assertEquals("media", route(1, "active"))
        assertEquals("mac", route(2, "active"))
        assertEquals("media", route(2, "idle"))
        assertEquals("mac", route(2, "idle", first = true))
        assertEquals("media", route(2, "asleep", first = true))
        assertEquals("media", route(2, null, paired = false))
        for (n in 1..2) {
            assertEquals("mac", route(n, "picker"))
            assertEquals("mac", route(n, "approval"))
            assertEquals("mac", route(n, "idle", picker = true))
        }
        assertEquals("none", route(1, "idle", music = false))
        assertEquals("mac", route(2, "idle", music = false))
        assertEquals("mac", route(3, "idle"))
    }

    @Test
    fun confirmedIndexSequencesMapLiterally() {
        assertEquals(MacRingCommand.Cycle, MacRingCommand.fromSequence("short"))
        assertEquals(MacRingCommand.Activate, MacRingCommand.fromSequence("short short"))
        assertEquals(MacRingCommand.Favorite, MacRingCommand.fromSequence("short short short"))
        for (other in listOf("", "long", "short long", "short unknown", "short short short short")) {
            assertNull(MacRingCommand.fromSequence(other))
        }
    }

    @Test
    fun advertisementsOnlyReportFreshContact() {
        val hints = mutableListOf<RingClickHint>()
        val ring = RingClickPreview { _, hint -> hints.add(hint) }
        ring.packet(false, 1000, 1000)
        ring.packet(true, 1200, 1200)
        ring.packet(true, 1250, 1250)
        ring.packet(false, 1300, 1300)
        ring.packet(true, 1100, 1310)
        ring.packet(true, 1350, 5000)
        assertEquals(listOf(RingClickHint.Contact), hints)
    }

    @Test
    fun pickerPreviewsFirstReleaseImmediately() {
        val hints = mutableListOf<Int>()
        var open = true
        val picker = RingPickerBroadcasts({ open }) { _, index -> hints.add(index) }
        fun packet(held: Boolean, count: Int, time: Long) = picker.packet(held, count, time, time)

        packet(false, 255, 1000)
        packet(true, 255, 1100)
        packet(false, 0, 1200)
        assertEquals(listOf(255), hints)
        packet(false, 0, 1200)
        packet(false, 1, 2000)
        assertEquals(listOf(255, 0), hints)
        packet(true, 1, 2150)
        packet(false, 2, 2230) // The second tap should not advance the preview again.
        packet(true, 2, 3000)
        packet(false, 3, 3600) // Held to record.
        packet(false, 5, 4400) // Missed packets.
        open = false
        packet(false, 6, 5000)
        assertEquals(listOf(255, 0), hints)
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
