package coredevices.ring.service

import kotlinx.coroutines.flow.MutableStateFlow
import kotlin.time.Clock

/** A short press has a temporary meaning only after a Mac acknowledges a preview. */
object RecallClick {
    private class Pending(val opened: Long, val confirm: suspend () -> Boolean)
    private val pending = MutableStateFlow<Pending?>(null)

    fun arm(confirm: suspend () -> Boolean) {
        pending.value = Pending(Clock.System.now().toEpochMilliseconds(), confirm)
    }

    internal suspend fun consume(released: Long): Boolean {
        val request = pending.value ?: return false
        val now = Clock.System.now().toEpochMilliseconds()
        if (now - request.opened !in 0L..30_000L) {
            pending.compareAndSet(request, null)
            return false
        }
        if (released !in request.opened..now + 250 || !pending.compareAndSet(request, null)) return false
        return request.confirm()
    }
}
