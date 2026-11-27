package coredevices.ring.service

import android.content.Context
import coredevices.jotring.MacLink
import org.koin.mp.KoinPlatform

internal actual fun routeMacClickPreview(observed: Long, hint: RingClickHint) {
    MacLink.previewClicks(KoinPlatform.getKoin().get<Context>(), observed, hint)
}

internal actual fun routeMacClicks(count: Int, released: Long): Boolean =
    MacLink.routeClicks(KoinPlatform.getKoin().get<Context>(), count, released)
