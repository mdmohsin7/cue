import Foundation

@main
enum RingButtonEvidenceCheck {
    static func main() {
        // XR trace, seconds relative to the physical release. The first byte-sized
        // count was 193. Five copies with count 194 followed the finished transfer.
        var ring = RingButtonEvidence()
        let release = 100.0
        let press = release - 8.659
        precondition(ring.receive(held: true, count: 193, at: press, now: press))
        for offset in [-6.536, -6.086, -5.690, -5.084, -4.703, -4.335, -4.024,
                       -3.627, -3.185, -2.550, -2.116, -1.757, -1.310, -0.957,
                       -0.640, -0.050, 0.465, 0.884, 1.264, 1.763, 2.075, 2.370,
                       2.661, 2.972, 3.267, 3.594] {
            let time = release + offset
            precondition(ring.activity(at: time) == .recording)
            _ = ring.receiveAudioChunk(at: time, now: time)
        }
        ring.finish(at: release, first: 702, last: 728, now: release + 3.895)
        ring.finish(at: release, first: 702, last: 729, now: release + 4.145)
        ring.finish(at: release, first: nil, last: nil, now: release + 4.358)
        for offset in [5.103, 5.412, 6.584, 7.204, 7.528] {
            let time = release + offset
            precondition(!ring.receive(held: true, count: 194, at: time, now: time))
            precondition(ring.activity(at: time) == .idle)
        }
        // A new press can arrive before an idle advertisement. A late release
        // from the previous hold must leave that new press active.
        precondition(ring.receive(held: true, count: 218, at: 108, now: 108))
        ring.finish(at: release, first: nil, last: nil, now: 109)
        precondition(ring.activity(at: 109) == .recording)
        precondition(ring.receive(held: false, count: 220, at: 110, now: 110))
        precondition(ring.activity(at: 111) == .receiving)

        var rollover = RingButtonEvidence()
        _ = rollover.receive(held: true, count: 255, at: 99, now: 99)
        rollover.finish(at: 98, first: 65532, last: 3, now: 100)
        precondition(rollover.activity(at: 100) == .idle)
        precondition(!rollover.receive(held: true, count: 0, at: 101, now: 101))
        precondition(rollover.receive(held: true, count: 4, at: 102, now: 102))
        precondition(rollover.activity(at: 109) == .idle)
        precondition(CaptureUpdate(activity: .receiving, sentAt: 100).current(at: 101) == .receiving)
        var handoff = RingButtonEvidence()
        _ = handoff.receive(held: true, count: 249, at: 102.9, now: 102.9)
        precondition(handoff.activity(at: 103) == .recording)
        _ = handoff.receiveAudioChunk(at: 105, now: 105)
        for tick in 0...12 {
            let time = 105 + Double(tick) / 2
            _ = handoff.receiveAudioChunk(at: time, now: time)
            precondition(handoff.activity(at: time) == .recording)
        }
        handoff.finish(at: 105.02, first: 752, last: 767, now: 111, expectsSpeech: true)
        precondition(handoff.activity(at: 113) == .receiving)
        handoff.speechStarted(pressedAt: 100)
        precondition(handoff.activity(at: 113.01) == .idle)
        // A 7.69-second XR recording. The first chunk arrived 4.499 seconds
        // before release and the phone learned the release time 4.21 seconds late.
        var longHold = RingButtonEvidence()
        _ = longHold.receive(held: true, count: 5, at: 93.59, now: 93.59)
        for offset in [-4.499, -3.982, -3.567, -3.162, -2.480, -1.985, -1.632,
                       -1.234, -0.849, -0.429, 0.223, 0.620, 1.017, 1.426,
                       1.879, 2.245, 2.849, 3.477, 3.870] {
            let time = release + offset
            _ = longHold.receiveAudioChunk(at: time, now: time)
            precondition(longHold.activity(at: time) == .recording)
        }
        let live = CaptureUpdate(activity: .recording, sentAt: 99, validUntil: 110, holdStartedAt: 93.59)
        precondition(live.keyboardActivity(at: 99.5, observedRelease: 90) == .recording)
        precondition(live.keyboardActivity(at: 106.5, observedRelease: release) == .receiving)
        longHold.finish(at: release, first: 773, last: 792, now: 104.21, expectsSpeech: true)
        precondition(longHold.activity(at: 104.21) == .receiving)
        _ = longHold.receiveAudioChunk(at: 105, now: 105)
        precondition(longHold.activity(at: 105) == .receiving)
        print("Passed long-hold XR replay, keyboard release, speech handoff, rapid second hold, counter wrap and expiry")
    }
}
