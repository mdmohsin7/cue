package coredevices.ring.service

import platform.Foundation.NSNotificationCenter
import platform.Foundation.NSUserDefaults
import kotlin.time.Clock

internal actual fun routeMacClickPreview(observed: Long, hint: RingClickHint, collection: Int?) {
    if (NSUserDefaults.standardUserDefaults.boolForKey("mac.ringControls")) {
        NSNotificationCenter.defaultCenter.postNotificationName("JotringMacClickPreview", observed, buildMap<Any?, Any?> {
            put("type", hint.wireType)
            collection?.let { put("collectionStart", it) }
        })
    }
}

internal actual fun routeMacCommand(command: MacRingCommand, released: Long, collectionStart: Int?): Boolean {
    val prefs = NSUserDefaults.standardUserDefaults
    if (!prefs.boolForKey("mac.ringControls") && !(command != MacRingCommand.Favorite && phoneMediaRoutingEnabled())) return false
    if (Clock.System.now().toEpochMilliseconds() - released in -250L..12_000L) {
        NSNotificationCenter.defaultCenter.postNotificationName("JotringMacClicks", released, buildMap<Any?, Any?> {
            put("command", command.wire)
            collectionStart?.let { put("collectionStart", it) }
        })
    }
    return true
}

actual fun macPickerOpen(released: Long): Boolean = with(NSUserDefaults.standardUserDefaults) {
    boolForKey("mac.ringControls") && released >= doubleForKey("mac.pickerGesture") && released <= doubleForKey("mac.pickerUntil")
}

internal actual fun phoneMediaRoutingEnabled(): Boolean = NSUserDefaults.standardUserDefaults.run {
    boolForKey("ring.appleMusic")
}
