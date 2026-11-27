package coredevices.jotring

/** Status for the UI only. The SDK's completed gesture still decides which action runs. */
internal class RingCaptureEvidence {
    var pressedAt: Long? = null
        private set
    var receiving = false
        private set
    var deadline = 0L
        private set

    private var candidateAt: Long? = null
    private var firstCount = 0
    private var sameCountSince = 0L
    private var count: Int? = null
    private var latestPacket = 0L
    private var latestDirect = 0L
    private var lastRelease = 0L
    private var closedStart = 0
    private var closedLength = -1
    private var closedUntil = 0L

    private fun finished(index: Int?, now: Long) =
        index != null && now < closedUntil && ((index - closedStart) and 255) <= closedLength

    fun expire(now: Long) {
        if (now >= deadline) {
            pressedAt = null
            receiving = false
        }
    }

    fun packet(held: Boolean, index: Int, time: Long, direct: Boolean, now: Long) {
        expire(now)
        // Direct scan timestamps reflect radio receipt. SDK callbacks can lag a release.
        if (time < latestPacket && !(direct && latestPacket - time <= 300 && time >= latestDirect)) return
        if (held && (now - time !in -250L..3000L || finished(index, now))) return
        if (held && !direct && time - latestDirect in 0L until 2000L) return
        if (direct) latestDirect = time
        val previous = latestPacket
        latestPacket = maxOf(time, latestPacket)
        if (!held) {
            candidateAt = null
            if (pressedAt != null && !receiving) {
                receiving = true
                deadline = now + 6000
            }
            return
        }
        if (pressedAt == null || receiving) {
            val step = count?.let { (index - it) and 255 } ?: 0
            if (candidateAt == null || time - previous !in 0L..3000L || step > 16) {
                candidateAt = time
                firstCount = index
                sameCountSince = time
            } else if (count != index) {
                sameCountSince = time
            }
            count = index
            val first = candidateAt ?: return
            pressedAt = when {
                time - sameCountSince >= 400 -> sameCountSince
                time - first in 400L..3000L && ((index - firstCount) and 255) in 4..16 -> first
                else -> return
            }
            receiving = false
        }
        count = index
        deadline = time + 6000
    }

    fun audio(time: Long, now: Long) {
        expire(now)
        if (receiving || now - time !in -250L until 3000L) return
        if (pressedAt == null) {
            val first = candidateAt ?: return
            if (time - latestPacket !in 0L..3000L) return
            pressedAt = first
        }
        deadline = maxOf(deadline, time + 3000)
    }

    fun release(time: Long, first: Int?, last: Int?, expectsSpeech: Boolean, now: Long) {
        expire(now)
        if (now - time !in -250L..30_000L || time < lastRelease) return
        if (time > lastRelease) closedLength = -1
        lastRelease = time
        if (last != null) {
            closedStart = first ?: last
            val length = (last - closedStart) and 65535
            closedLength = if (length < 255) length else -1
            closedUntil = now + 15_000
        }
        val matches = finished(count, now) || time >= latestPacket
        if (matches) candidateAt = null
        val press = pressedAt ?: return
        if (!matches && !(receiving && press <= time)) return
        if (expectsSpeech) {
            receiving = true
            deadline = now + 8000
        } else {
            clear()
        }
    }

    fun speechStarted(time: Long) {
        if (receiving && time > 0 && time <= lastRelease) clear()
    }

    private fun clear() {
        pressedAt = null
        receiving = false
        deadline = 0
    }
}
