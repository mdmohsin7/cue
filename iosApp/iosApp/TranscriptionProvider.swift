import Foundation

enum TranscriptionProvider: String {
    case hosted, onDevice, appleSpeech

    var name: String {
        switch self {
        case .hosted: return "Cue Cloud"
        case .onDevice: return "Cactus Whistle"
        case .appleSpeech: return "Apple Speech"
        }
    }

    var isLocal: Bool { self != .hosted }

    static func selection(for storedValue: String?) -> Self {
        storedValue.flatMap(Self.init(rawValue:)) ?? .onDevice
    }

    static var selected: Self {
        selection(for: UserDefaults.standard.string(forKey: "voice.provider"))
    }
}

enum TranscriptionFailure: Error {
    case noSpeech, unreadable

    var message: String {
        switch self {
        case .noSpeech: return "No speech was recognized in this recording."
        case .unreadable: return "Couldn’t read the transcription."
        }
    }
}


// Each saved WAV owns its retry deadline. Persisted deadlines survive backgrounding and relaunch.
struct RecordingRetrySchedule: Codable {
    private struct Retry: Codable {
        let next: TimeInterval
        let delay: TimeInterval
    }

    private var retries: [String: Retry] = [:]

    mutating func deferRecording(_ id: String, now: TimeInterval) {
        let delay = min((retries[id]?.delay ?? 2.5) * 2, 300)
        retries[id] = Retry(next: now + delay, delay: delay)
    }

    func contains(_ id: String) -> Bool { retries[id] != nil }

    mutating func remove(_ id: String) { retries.removeValue(forKey: id) }

    func ready(in recordings: [String: TimeInterval], now: TimeInterval) -> String? {
        let eligible = recordings.filter { (retries[$0.key]?.next ?? 0) <= now }
        // Keep live dictation responsive even when older recordings are being recovered.
        let live = eligible.filter { retries[$0.key] == nil && (0...60).contains(now - $0.value) }
        return (live.isEmpty ? eligible : live).min { ($0.value, $0.key) < ($1.value, $1.key) }?.key
    }

    func nextRetry(for ids: Dictionary<String, TimeInterval>.Keys) -> TimeInterval? {
        ids.compactMap { retries[$0]?.next }.min()
    }
}
