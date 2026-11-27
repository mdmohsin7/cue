package coredevices.ring.service

import platform.Foundation.NSNotificationCenter
import platform.Foundation.NSUserDefaults
import kotlin.time.Clock

internal actual fun routeMacClickPreview(observed: Long, hint: RingClickHint) {
    if (NSUserDefaults.standardUserDefaults.boolForKey("mac.ringControls")) {
        NSNotificationCenter.defaultCenter.postNotificationName("JotringMacClickPreview", observed, mapOf<Any?, Any?>("type" to hint.wireType))
    }
}

internal actual fun routeMacClicks(count: Int, released: Long): Boolean {
    if (!NSUserDefaults.standardUserDefaults.boolForKey("mac.ringControls")) return false
    if (Clock.System.now().toEpochMilliseconds() - released in -250L..12_000L) {
        NSNotificationCenter.defaultCenter.postNotificationName("JotringMacClicks", released, mapOf<Any?, Any?>("count" to count))
    }
    return true
}
