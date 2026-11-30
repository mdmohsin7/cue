package coredevices.ring.service

import coredevices.util.sha256
import kotlin.test.*

class RingFirmwareUpdatesTest {
    @Test fun versionsUseNumericFirmwareOrdering() {
        assertEquals(ringVersion("3.85"), ringVersion("3.85.0"))
        assertTrue(ringVersion("3.100")!! > ringVersion("3.99")!!)
        assertNull(ringVersion(""))
        assertNull(ringVersion("3.256"))
        assertNull(ringVersion("3.85.1"))
    }

    @Test fun verifyExactPackageAndHardwareBeforeHandoff() {
        val fixture = """{"firmwareVersionMajor":3,"firmwareVersionMinor":87,"hardwareVersionMajor":11,"hardwareVersionMinor":0,"image":"AAE="}"""
        val bytes = fixture.encodeToByteArray()
        val release = RingRelease("11.0", "3.87", sha256(bytes).toHexString())
        assertEquals(fixture, verifiedRingImage(bytes, release))
        assertFails { verifiedRingImage(bytes, release.copy(hardware = "10.1")) }
        assertFails { verifiedRingImage(bytes, release.copy(version = "3.88")) }
        assertFails { verifiedRingImage(bytes + 32.toByte(), release) }
        val malformed = fixture.replace("AAE=", "???").encodeToByteArray()
        assertFails { verifiedRingImage(malformed, release.copy(sha256 = sha256(malformed).toHexString())) }
    }
}
