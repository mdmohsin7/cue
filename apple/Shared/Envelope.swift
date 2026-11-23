import Foundation
import CryptoKit
#if os(iOS)
import notify
#endif

struct Utterance: Codable {
    let id: String
    let text: String
    var field: UUID? = nil
    let time: Double
    // Set only when the phone was selected and the host had no field snapshot.
    var matchKeyboardFocus: Bool? = nil

    func matchesKeyboard(_ token: UUID, history: FocusHistory, now: Double) -> Bool {
        guard time > 0, time <= now, now - time <= FocusHistory.maxAge else { return false }
        if let field { return field == token }
        return matchKeyboardFocus == true && history.atPress(time, now: now, activeKeyboard: true)?.token == token
    }
}

enum IndexCaptureActivity: String, Codable {
    case idle, recording, receiving, transcribing

    var label: String {
        switch self {
        case .idle: return ""
        case .recording: return "Ring dictation"
        case .receiving: return "Receiving recording…"
        case .transcribing: return "Transcribing…"
        }
    }
}
struct CaptureUpdate: Codable {
    let activity: IndexCaptureActivity
    let sentAt: TimeInterval
    var validUntil: TimeInterval? = nil

    var holdStartedAt: TimeInterval? = nil

    static let keyboardKey = "voice.keyboardCapture.v1"

    func current(at now: TimeInterval) -> IndexCaptureActivity {
        guard (0..<Self.lifetime).contains(now - sentAt), now < (validUntil ?? .infinity) else { return .idle }
        return activity
    }

    func keyboardActivity(at now: TimeInterval, observedRelease: TimeInterval) -> IndexCaptureActivity {
        let state = current(at: now)
        guard state == .recording, let holdStartedAt, holdStartedAt > 0,
              observedRelease >= holdStartedAt, observedRelease <= now else { return state }
        return .receiving
    }

    static let refreshInterval: TimeInterval = 4
    static let lifetime: TimeInterval = 12
}

struct RingButtonEvidence {
    private var latestEvent = -Double.infinity
    private(set) var holdStartedAt: TimeInterval?
    private var latestCount: Int?
    private var receiving = false
    private var awaitingSpeech = false
    private var lastRelease = -Double.infinity
    private var closedRange: ClosedRange<Int>?
    private var rangeExpires = -Double.infinity
    private(set) var validUntil = -Double.infinity

    func activity(at now: TimeInterval) -> IndexCaptureActivity {
        guard now < validUntil else { return .idle }
        return receiving ? .receiving : .recording
    }

    // Advertisements contain the low eight bits of the next collection index.
    // A buffered "held" packet from inside a finished transfer can arrive after
    // release with a fresh Bluetooth receipt timestamp.
    private func belongsToFinishedHold(_ count: Int, now: TimeInterval) -> Bool {
        guard now < rangeExpires, let range = closedRange else { return false }
        let offset = (count - range.lowerBound) & 0xff
        return offset <= range.upperBound - range.lowerBound
    }

    mutating func receive(held: Bool, count: Int, at time: TimeInterval, now: TimeInterval) -> Bool {
        guard time.isFinite, time <= now + 0.25, time >= latestEvent else { return false }
        if held && (time == latestEvent || now - time > 3 || belongsToFinishedHold(count, now: now)) { return false }
        let wasLive = validUntil > now
        latestEvent = time
        if held {
            if latestCount == nil || !wasLive {
                holdStartedAt = time
                receiving = false
                awaitingSpeech = false
            }
            latestCount = count
            validUntil = max(validUntil, min(time, now) + 6)
        } else if latestCount != nil {
            latestCount = nil
            if wasLive {
                receiving = true
                validUntil = now + 6
            }
        }
        return true
    }

    mutating func finish(at time: TimeInterval, first: Int?, last: Int?, now: TimeInterval, expectsSpeech: Bool = false) {
        guard time.isFinite, time <= now + 0.25, time >= lastRelease else { return }
        if time > lastRelease {
            closedRange = nil
            lastRelease = time
        }
        if let first, let last, now - time < 30 {
            // Collection indexes wrap at 16 bits. A range spanning a full
            // advertisement-counter cycle cannot uniquely identify a packet.
            let distance = (last - first) & 0xffff
            if distance < 255 {
                closedRange = first...(first + distance)
                rangeExpires = now + 15
            }
        }
        let alreadyReleased = receiving && latestCount == nil && holdStartedAt.map { $0 <= time } == true
        guard time >= latestEvent || alreadyReleased || latestCount.map({ belongsToFinishedHold($0, now: now) }) == true else { return }
        let waitForSpeech = expectsSpeech && validUntil > now
        latestEvent = max(latestEvent, time)
        latestCount = nil
        receiving = waitForSpeech
        awaitingSpeech = waitForSpeech
        validUntil = waitForSpeech ? now + 8 : -Double.infinity
    }

    mutating func receiveAudioChunk(at time: TimeInterval, now: TimeInterval) -> Bool {
        let deadline = time + 3
        guard !awaitingSpeech, validUntil > now, time <= now + 0.25, deadline > now,
              deadline > validUntil else { return false }
        // The ring streams audio while its button is held. Chunks can keep an
        // observed session alive, but only a release can advance its phase.
        validUntil = deadline
        return true
    }

    mutating func speechStarted(pressedAt: TimeInterval) {
        guard awaitingSpeech, pressedAt > 0, pressedAt <= lastRelease else { return }
        awaitingSpeech = false
        receiving = false
        validUntil = -Double.infinity
    }
}

#if os(iOS)
/// The notification carries no data. Only the two app-group members can read the state.
struct KeyboardCaptureChannel {
    let notification: String
    let file: URL?

    init(appID: String) {
        let group = "group." + appID + ".dictation"
        notification = group + ".captureChanged"
        file = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appendingPathComponent("keyboard-capture.json")
    }

    func publish(_ data: Data) {
        guard let file, (try? data.write(to: file, options: .atomic)) != nil else { return }
        notify_post(notification)
    }

    func latest() -> CaptureUpdate? {
        guard let file, let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(CaptureUpdate.self, from: data)
    }
}
#endif

enum Envelope {
    static func newKey() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
    }
    static func key(_ value: String) -> SymmetricKey? {
        guard let bytes = Data(base64Encoded: value.trimmingCharacters(in: .whitespacesAndNewlines)), bytes.count == 32 else { return nil }
        return SymmetricKey(data: bytes)
    }
    static func seal(_ data: Data, key: SymmetricKey) throws -> Data {
        try ChaChaPoly.seal(data, using: key).combined
    }
    static func open(_ data: Data, key: SymmetricKey) throws -> Data {
        try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: data), using: key)
    }
}

// A span represents an unchanged field and caret. Tokens are random and contain no editor text.
struct FocusSpan: Codable, Equatable {
    let token: UUID
    let start: Double
    var end: Double
    let activity: Double
}

struct FocusHistory: Codable {
    private(set) var spans: [FocusSpan] = []
    static let maxAge: Double = 120
    mutating func observe(token: UUID?, at now: Double, activity: Double) {
        spans.removeAll { $0.end < now - Self.maxAge || $0.start > now }
        guard let token else { return }
        if let last = spans.last, last.token == token, now - last.end <= 2 {
            if last.activity == activity {
                spans[spans.count - 1].end = now
                return
            }
            let boundary = min(now, max(last.end, activity))
            spans[spans.count - 1].end = boundary
            spans.append(FocusSpan(token: token, start: boundary, end: now, activity: activity))
            return
        }
        spans.append(FocusSpan(token: token, start: now, end: now, activity: activity))
    }
    func atPress(_ press: Double, now: Double, activeKeyboard: Bool = false) -> FocusSpan? {
        guard press > 0, now >= press, now - press <= Self.maxAge else { return nil }
        return spans.last { $0.start <= press && press <= $0.end && $0.activity <= press && (activeKeyboard || press - $0.activity <= Self.maxAge) }
    }
}

struct FocusProbe: Codable {
    let nonce: UUID
    let pressedAt: Double
}
struct FocusReply: Codable {
    let nonce: UUID
    let focus: FocusSpan?
}

func macWins(phone: FocusSpan?, mac: FocusSpan) -> Bool {
    guard let phone else { return true }
    // Prefer the keyboard when input timestamps are too close to distinguish across device clocks.
    return mac.activity > phone.activity + 1
}

// Keep earlier entry types readable in saved notebooks and phone-to-Mac sync.
enum CaptureKind: String, Codable {
    case note, todo, reminder
}

struct Capture: Codable, Identifiable, Equatable {
    let id: String
    let created: Date
    let fromRing: Bool
    var text: String
    var kind: CaptureKind
    var audioOnly: Bool?
    var done = false
    var due: Date?

    init(id: String = UUID().uuidString, created: Date = Date(), fromRing: Bool = false,
         text: String = "", kind: CaptureKind = .note) {
        self.id = id; self.created = created; self.fromRing = fromRing; self.text = text; self.kind = kind
    }

    init(_ note: Utterance) {
        self.init(id: note.id, created: note.time > 0 ? Date(timeIntervalSince1970: note.time) : Date(),
                  fromRing: true, text: note.text)
    }
}
