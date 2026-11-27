package coredevices.jotring

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlin.test.assertNull

class ScreenshotMatchTest {
    @Test fun showsWhereALateVisualMatchOccurred() {
        val description = "Window description. ".repeat(42) + "The sleeve is ORANGE with blue stitching."
        val match = requireNotNull(screenshotMatch("Prototype review\nFrom Browser", description, "orange"))
        assertEquals("Prototype review", match.title)
        assertEquals("ORANGE", match.hit)
        assertTrue(match.before.endsWith("The sleeve is "))
        assertEquals(" with blue stitching.", match.after)
    }

    @Test fun showsTheActualSourceWhenOnlyTheNoteMatches() {
        val note = "Prototype review\nFrom Browser\nFollow up on the buttons"
        assertEquals("buttons", screenshotMatch(note, "A blue rectangle.", "BUTTONS")?.hit)
        assertNull(screenshotMatch(note, null, "review")?.title)
        assertNull(screenshotMatch(note, null, "orange"))
        assertNull(screenshotMatch(note, null, ""))
    }
}
