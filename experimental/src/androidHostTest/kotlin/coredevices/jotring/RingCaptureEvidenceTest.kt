package coredevices.jotring

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class RingCaptureEvidenceTest {
    @Test fun doubleClickStaysIdleThroughBothTransfers() {
        for (direct in listOf(false, true)) {
            val ring = RingCaptureEvidence()
            for (time in listOf(24858L, 24879L)) {
                ring.packet(true, 119, time, direct, time)
                assertNull(ring.pressedAt)
            }
            ring.packet(false, 121, 25163, direct, 25163)
            ring.release(24001, null, 887, false, 26262)
            ring.release(24001, null, 888, false, 26333)
            assertNull(ring.pressedAt)
            assertFalse(ring.receiving)
            ring.packet(true, 121, 27000, direct, 27000)
            ring.packet(true, 122, 27450, direct, 27450)
            assertNull(ring.pressedAt)
        }
    }

    @Test fun sparseHeldPacketsWithSeveralAudioCollectionsPreserveThePress() {
        val ring = RingCaptureEvidence()
        ring.packet(true, 253, 50239, true, 50239)
        ring.packet(true, 253, 50243, true, 50243)
        ring.packet(true, 4, 52013, true, 52013)
        assertEquals(50239L, ring.pressedAt)
        assertFalse(ring.receiving)
        ring.packet(false, 9, 53815, true, 53815)
        assertTrue(ring.receiving)
    }

    @Test fun holdUsesItsOriginalPressForRoutingAndEndsWithSpeech() {
        val ring = RingCaptureEvidence()
        ring.packet(true, 95, 25822, true, 25822)
        ring.packet(true, 95, 26239, true, 26239)
        assertEquals(25822L, ring.pressedAt)
        ring.packet(false, 98, 28000, true, 28000)
        assertTrue(ring.receiving)
        ring.packet(true, 95, 28100, false, 28100)
        ring.release(27900, 863, 866, true, 29000)
        assertTrue(ring.receiving)
        ring.speechStarted(25500)
        assertNull(ring.pressedAt)
        ring.release(27900, 863, 866, true, 29100)
        assertFalse(ring.receiving)
    }

    @Test fun sparseVoiceHoldCanBeConfirmedByAudioAndExpiresIfReleaseIsLost() {
        val ring = RingCaptureEvidence()
        ring.packet(true, 255, 10000, false, 10000)
        ring.audio(11500, 11500)
        assertEquals(10000L, ring.pressedAt)
        ring.audio(14000, 14000)
        ring.expire(16000)
        assertEquals(10000L, ring.pressedAt)
        ring.expire(17000)
        assertNull(ring.pressedAt)
        ring.audio(18000, 18000)
        assertNull(ring.pressedAt)
    }

    @Test fun delayedWrappedReleaseCannotEndANewerHold() {
        val ring = RingCaptureEvidence()
        ring.packet(true, 4, 20000, true, 20000)
        ring.packet(true, 4, 20500, true, 20500)
        ring.release(19000, 65532, 3, false, 21000)
        assertEquals(20000L, ring.pressedAt)
        ring.release(20700, 4, 4, false, 21200)
        assertNull(ring.pressedAt)
        ring.packet(true, 4, 21300, true, 21300)
        ring.packet(true, 4, 21800, true, 21800)
        assertNull(ring.pressedAt)
    }
}
