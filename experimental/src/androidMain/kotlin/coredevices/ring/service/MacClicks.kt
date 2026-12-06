package coredevices.ring.service

import android.content.Context
import coredevices.jotring.MacLink
import coredevices.jotring.book
import org.koin.mp.KoinPlatform

internal actual fun routeMacClickPreview(observed: Long, hint: RingClickHint, collection: Int?) {
    MacLink.previewClicks(KoinPlatform.getKoin().get<Context>(), observed, hint, collection)
}

internal actual fun routeMacCommand(command: MacRingCommand, released: Long, collectionStart: Int?): Boolean =
    MacLink.routeCommand(KoinPlatform.getKoin().get<Context>(), command, released, collectionStart)

actual fun macPickerOpen(released: Long): Boolean =
    MacLink.pickerOpen(KoinPlatform.getKoin().get<Context>(), released)

internal actual fun phoneMediaRoutingEnabled(): Boolean =
    KoinPlatform.getKoin().get<Context>().book().getBoolean("ring.media", false)
