import Foundation

@main
enum TranscriptionProvidersCheck {
    static func main() throws {
        for legacy in ["deepgram", "assemblyai", "unknown", nil] {
            precondition(TranscriptionProvider.selection(for: legacy) == .onDevice)
        }
        for current in [TranscriptionProvider.onDevice, .appleSpeech, .hosted] {
            precondition(TranscriptionProvider.selection(for: current.rawValue) == current)
        }
        var queue = RecordingRetrySchedule()
        let backlog = ["older": 10.0, "recent": 450.0]
        queue.deferRecording("older", now: 500)
        precondition(queue.ready(in: backlog, now: 500) == "recent")
        let onlyOlder = ["older": 10.0]
        precondition(queue.ready(in: onlyOlder, now: 503) == nil)
        precondition(queue.nextRetry(for: onlyOlder.keys) == 505)
        let restored = try JSONDecoder().decode(RecordingRetrySchedule.self, from: JSONEncoder().encode(queue))
        precondition(restored.ready(in: onlyOlder, now: 505) == "older")
        // Retry of the old clip is due, but a live dictation has arrived.
        precondition(restored.ready(in: backlog, now: 505) == "recent")
        queue.deferRecording("older", now: 505)
        precondition(queue.nextRetry(for: onlyOlder.keys) == 515)
        queue.remove("older")
        precondition(queue.nextRetry(for: onlyOlder.keys) == nil)
        print("Passed provider selection, isolated retries, live priority, and restored retry deadlines.")
    }
}
