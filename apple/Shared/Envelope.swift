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
    var requestInsertionReceipt: Bool? = nil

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
        case .recording: return "Recording on ring"
        case .receiving: return "Receiving recording…"
        case .transcribing: return "Transcribing…"
        }
    }
}
enum DictationTarget: String, Codable {
    case iphone, android, mac, notebook
    var label: String {
        switch self {
        case .iphone: return "Dictation · iPhone"
        case .android: return "Dictation · Android"
        case .mac: return "Dictation · Mac"
        case .notebook: return "Capture · Notebook"
        }
    }
}
struct CaptureUpdate: Codable {
    let activity: IndexCaptureActivity
    let sentAt: TimeInterval
    var validUntil: TimeInterval? = nil

    var holdStartedAt: TimeInterval? = nil

    var dictationTarget: DictationTarget? = nil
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

// A tap also advertises the collection bit. Duplicate packets from the same
// brief press must not start recording UI. Require another observation or an audio chunk.
struct RingHoldCandidate {
    private var first: TimeInterval?
    private var firstCount: Int?
    private var sameCountSince: TimeInterval?
    private var last: TimeInterval?
    private(set) var pendingCount: Int?

    mutating func observe(count: Int, at time: TimeInterval) -> TimeInterval? {
        let gap = last.map { time - $0 }
        // A short press advances the counter once. A held recording can produce
        // several audio collections between two Bluetooth advertisements.
        let step = pendingCount.map { (count - $0) & 255 } ?? 0
        if first == nil || gap.map({ !(0...3).contains($0) }) != false || step > 16 {
            first = time
            firstCount = count
            sameCountSince = time
        } else if pendingCount != count {
            sameCountSince = time
        }
        pendingCount = count
        last = time
        guard let first, let firstCount, let sameCountSince else { return nil }
        if time - sameCountSince >= 0.4 { return sameCountSince }
        let advance = (count - firstCount) & 255
        if (0.4...3).contains(time - first), (4...16).contains(advance) { return first }
        return nil
    }

    func pressForAudio(at time: TimeInterval) -> TimeInterval? {
        guard let last, (0...3).contains(time - last) else { return nil }
        return first
    }

    mutating func discard(first: Int?, last: Int?, released: TimeInterval) {
        guard let count = pendingCount, let seen = self.last else { return }
        if seen <= released {
            self = Self()
        } else if let first, let last, ((count - first) & 255) <= ((last - first) & 65535) {
            self = Self()
        }
    }
}

struct RingButtonEvidence {
    private var candidate = RingHoldCandidate()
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
                guard let press = candidate.observe(count: count, at: time) else { return false }
                holdStartedAt = press
                receiving = false
                awaitingSpeech = false
            }
            latestCount = count
            validUntil = max(validUntil, min(time, now) + 6)
        } else {
            candidate = RingHoldCandidate()
            guard latestCount != nil else { return false }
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
        candidate.discard(first: first ?? last, last: last, released: time)
        if time > lastRelease {
            closedRange = nil
            lastRelease = time
        }
        if let first = first ?? last, let last, now - time < 30 {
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
        guard time <= now + 0.25, deadline > now else { return false }
        if latestCount == nil, !receiving, let press = candidate.pressForAudio(at: time) {
            holdStartedAt = press
            latestCount = candidate.pendingCount
            validUntil = deadline
            return true
        }
        guard !awaitingSpeech, validUntil > now,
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

// A separate packet keeps delayed comments out of ordinary dictation, even on older receivers.
struct PageCommentPacket: Codable {
    var type = "page.comment"
    let recordingID: String
    let words: String
    let pressedAt: Double
    var token: UUID?
    var gesture: Double?
}

struct PageGestureReply: Codable {
    let accepted: Bool
    let savingPage: Bool
    var pickerUntil: Double? = nil
}

struct SavedCaptureContext: Codable {
    let at: Int64
    var id: String? = nil
    var after: Int64? = nil
}

struct FocusProbe: Codable {
    var savedGesture: Double? = nil
    var notebookScope: String? = nil
    var annotationIntent: String? = nil
    let nonce: UUID
    let pressedAt: Double
}
struct FocusReply: Codable {
    var savedCaptureID: String? = nil
    var pageAnnotation: Bool? = nil
    var durableAnnotation: Bool? = nil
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

struct SavedNoteSummary: Codable, Equatable {
    let summary: String
    let sourceText: String
}

struct Capture: Codable, Identifiable, Equatable {
    let id: String
    let created: Date
    let fromRing: Bool
    var text: String
    var kind: CaptureKind
    var dictationTarget: DictationTarget?
    var isDictation: Bool { dictationTarget == .iphone || dictationTarget == .mac }
    var imageDescription: String?
    var savedSummary: SavedNoteSummary?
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

struct ScreenshotSearchMatch {
    let title: String?
    let before, hit, after: String
    var phrase: String { before + hit + after }

    init?(text: String, description: String?, query: String) {
        guard !query.isEmpty else { return nil }
        let heading = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        for (visual, candidate) in [(true, description), (false, text as String?)] {
            guard let source = candidate else { continue }
            guard let range = source.localizedStandardRange(of: query) else { continue }
            let leadingWindow = source[..<range.lowerBound].suffix(24)
            let leading = leadingWindow.lastIndex(where: \.isNewline).map { leadingWindow[leadingWindow.index(after: $0)...] } ?? leadingWindow
            let trailing = source[range.upperBound...].prefix(74).prefix { !$0.isNewline }
            var left = String(leading)
            var right = String(trailing)
            if leading.count == 24 && leading.startIndex != source.startIndex {
                if let space = left.firstIndex(where: \.isWhitespace) { left = String(left[space...]) }
                left = "…" + left
            }
            if trailing.count == 74 && trailing.endIndex != source.endIndex {
                if let space = right.lastIndex(where: \.isWhitespace) { right = String(right[..<space]) }
                right += "…"
            }
            before = left
            hit = String(source[range])
            after = right
            title = heading.isEmpty || (!visual && range.lowerBound < (text.firstIndex(where: \.isNewline) ?? text.endIndex)) ? nil : heading
            return
        }
        return nil
    }
}

enum WindowImageTransfer {
    static func request(id: String, origin: URL, token: String) -> URLRequest {
        var parts = URLComponents(url: origin.appendingPathComponent("v1/screenshot"), resolvingAgainstBaseURL: false)!
        parts.queryItems = [URLQueryItem(name: "id", value: id)]
        var request = URLRequest(url: parts.url!)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }
    static func read(id: String, origin: URL, token: String, session: URLSession) async throws -> Data {
        let (bytes, response) = try await session.data(for: request(id: id, origin: origin, token: token))
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.mimeType == "image/jpeg",
              bytes.count <= 3 * 1024 * 1024 else { throw URLError(.badServerResponse) }
        return bytes
    }
}

/// The page travels as ordinary searchable notebook text, including on older clients.
struct SavedPage {
    let title: String
    let url: URL
    let excerpt: String
    let annotation: String

    static func webURL(_ value: String) -> URL? {
        guard let url = URL(string: value), ["http", "https"].contains(url.scheme?.lowercased()),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        return url
    }

    init(title: String, url: URL, excerpt: String = "", annotation: String = "") {
        let line = title.split(whereSeparator: \.isNewline).joined(separator: " ")
        self.title = line.isEmpty ? url.host ?? "Saved page" : String(line.prefix(350))
        self.url = url
        self.excerpt = String(excerpt.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4000))
        self.annotation = annotation
    }

    var text: String {
        var value = title + "\n" + url.absoluteString
        if !excerpt.isEmpty {
            value += "\n\n" + excerpt.components(separatedBy: .newlines).map { "> " + $0 }.joined(separator: "\n")
        }
        if !annotation.isEmpty { value += "\n\n" + annotation }
        return value
    }

    init?(id: String, text: String) {
        guard id.hasPrefix("web-") else { return nil }
        let lines = text.components(separatedBy: "\n")
        guard lines.count >= 2, let url = Self.webURL(lines[1]) else { return nil }
        var rest = lines.dropFirst(2).drop(while: { $0.isEmpty })
        let quote = rest.prefix(while: { $0.hasPrefix("> ") })
        rest = rest.dropFirst(quote.count).drop(while: { $0.isEmpty })
        self.init(title: lines[0], url: url, excerpt: quote.map { String($0.dropFirst(2)) }.joined(separator: "\n"),
                  annotation: rest.joined(separator: "\n"))
    }

}

/// Plain text keeps captured material readable in search, Recall and older notebooks.
struct SavedCaptureNote {
    #if os(macOS)
    // Pixels are written to this account’s local attachments, never into the synced text.
    var windowPNG: Data?
    #endif
    let title: String
    let source: String
    let url: URL?
    let excerpt: String
    var annotation: String
    var legacyBody = false

    init(title: String, source: String, url: URL? = nil, excerpt: String = "", annotation: String = "") {
        self.source = source.split(whereSeparator: \.isNewline).joined(separator: " ")
        let heading = title.split(whereSeparator: \.isNewline).joined(separator: " ")
        self.title = heading.isEmpty ? self.source : String(heading.prefix(350))
        self.url = url
        self.excerpt = excerpt
        self.annotation = annotation
    }

    static func site(_ url: URL) -> String {
        let host = url.host?.lowercased() ?? "Website"
        return ["chatgpt.com", "www.chatgpt.com", "chat.openai.com"].contains(host) ? "ChatGPT" : host
    }

    var text: String {
        var result = title + "\nFrom " + source
        if let url { result += "\n" + url.absoluteString }
        if !excerpt.isEmpty {
            result += "\n\nSelected text\n" + excerpt.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
        }
        if !annotation.isEmpty { result += "\n\nYour note\n" + annotation }
        return result
    }

    init?(id: String, text: String) {
        if let page = SavedPage(id: id, text: text) {
            self.init(title: page.title, source: Self.site(page.url), url: page.url, excerpt: page.excerpt, annotation: page.annotation)
            return
        }
        if id.hasPrefix("clip-") {
            let chunks = text.components(separatedBy: "\n\n")
            let header = chunks[0].components(separatedBy: "\n")
            guard (1...2).contains(header.count), let title = header.first, !title.isEmpty else { return nil }
            self.init(title: title, source: header.last ?? title, excerpt: chunks.dropFirst().joined(separator: "\n\n"))
            legacyBody = true
            return
        }
        guard id.hasPrefix("saved-") else { return nil }
        var lines = text.components(separatedBy: "\n")[...]
        guard let title = lines.popFirst(), let from = lines.popFirst(), from.hasPrefix("From ") else { return nil }
        var url: URL?
        if let line = lines.first, !line.isEmpty {
            guard let link = SavedPage.webURL(line) else { return nil }
            url = link
            lines = lines.dropFirst()
        }
        lines = lines.drop(while: { $0.isEmpty })
        var excerpt = ""
        if lines.first == "Selected text" {
            lines = lines.dropFirst()
            let quotes = lines.prefix(while: { $0.hasPrefix("> ") })
            excerpt = quotes.map { String($0.dropFirst(2)) }.joined(separator: "\n")
            lines = lines.dropFirst(quotes.count).drop(while: { $0.isEmpty })
        }
        guard lines.isEmpty || lines.first == "Your note" else { return nil }
        self.init(title: title, source: String(from.dropFirst(5)), url: url, excerpt: excerpt,
                  annotation: lines.dropFirst().joined(separator: "\n"))
    }
}
