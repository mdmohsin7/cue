import CryptoKit
import SwiftUI
import Network
import ApplicationServices
import OSLog

final class Inbox: ObservableObject {
    struct Contact: Identifiable, Codable {
        var phone: PhoneIdentity
        var lastSeen: Date
        var helloSentAt: Date?
        var ringControlsEnabled: Bool?
        var disconnectedAt: Date?
        var id: UUID { phone.id }
    }
    @Published private(set) var phones: [Contact] = [] {
        didSet { ringControls.hasRingPhone = phones.contains { $0.disconnectedAt == nil && $0.ringControlsEnabled == true } }
    }
    @Published var status = ""

    @Published private(set) var notebooks: [UUID: [Capture]] = [:]
    private var digests: [UUID: String] = [:]
    private var transfers: [UUID: (digest: String, total: Int, bytes: Data)] = [:]
    private let notebookDirectory: URL
    private let port: NWEndpoint.Port

    private func notebookFile(_ id: UUID) -> URL {
        notebookDirectory.appendingPathComponent(id.uuidString + ".json")
    }

    func accept(_ chunk: NotebookChunk) throws -> NotebookReceipt {
        let id = chunk.phone.id
        guard chunk.phone.platform == "ios", chunk.digest.utf8.count == 64,
              (1...NotebookChunk.maximumSize).contains(chunk.total),
              !chunk.bytes.isEmpty, chunk.bytes.count <= NotebookChunk.chunkSize,
              chunk.offset >= 0, chunk.offset <= chunk.total - chunk.bytes.count
        else { throw CocoaError(.fileReadCorruptFile) }
        if chunk.offset == 0 { transfers[id] = (chunk.digest, chunk.total, Data()) }
        guard transfers[id]?.digest == chunk.digest, transfers[id]?.total == chunk.total,
              transfers[id]?.bytes.count == chunk.offset else { throw CocoaError(.fileReadCorruptFile) }
        transfers[id]?.bytes.append(chunk.bytes)
        let next = chunk.offset + chunk.bytes.count
        if next == chunk.total {
            guard let data = transfers.removeValue(forKey: id)?.bytes, NotebookChunk.digest(of: data) == chunk.digest
            else { throw CocoaError(.fileReadCorruptFile) }
            let entries = try JSONDecoder().decode([Capture].self, from: data)
            guard Set(entries.map(\.id)).count == entries.count else { throw CocoaError(.fileReadCorruptFile) }
            try FileManager.default.createDirectory(at: notebookDirectory, withIntermediateDirectories: true)
            try data.write(to: notebookFile(id), options: .atomic)
            notebooks[id] = entries
            digests[id] = chunk.digest
        }
        return NotebookReceipt(digest: chunk.digest, nextOffset: next)
    }

    func connectedPhones(at date: Date) -> [Contact] {
        phones.filter { $0.disconnectedAt == nil && date.timeIntervalSince($0.lastSeen) < 40 }
    }

    private func disconnect(_ notice: MacDisconnect) {
        guard let index = phones.firstIndex(where: { $0.id == notice.phone.id }),
              notice.disconnectedAt >= (phones[index].helloSentAt ?? .distantPast),
              notice.disconnectedAt > (phones[index].disconnectedAt ?? .distantPast) else { return }
        closeRecallPreview()
        phones[index].disconnectedAt = notice.disconnectedAt
        transfers.removeValue(forKey: notice.phone.id)
        ringControls.forgetOffers(from: notice.phone.id)
        persistPhones()
    }

    private func heard(_ phone: PhoneIdentity, hello: MacHello?) {
        guard ["ios", "android"].contains(phone.platform), !phone.name.isEmpty, phone.name.count <= 128 else { return }
        var contact = Contact(phone: phone, lastSeen: Date(), helloSentAt: hello?.sentAt, ringControlsEnabled: hello?.ringControlsEnabled)
        if let index = phones.firstIndex(where: { $0.id == phone.id }) {
            let previous = phones[index]
            if let ended = previous.disconnectedAt {
                guard let hello, hello.sentAt.map({ $0 > ended }) ?? true else { return }
            }
            contact.helloSentAt = max(hello?.sentAt ?? .distantPast, previous.helloSentAt ?? .distantPast)
            if hello == nil || (hello?.sentAt ?? .distantPast) < (previous.helloSentAt ?? .distantPast) {
                contact.ringControlsEnabled = previous.ringControlsEnabled
            }
            if previous.disconnectedAt == nil && previous.phone == phone && contact.helloSentAt == previous.helloSentAt &&
                contact.ringControlsEnabled == previous.ringControlsEnabled &&
                contact.lastSeen.timeIntervalSince(previous.lastSeen) < 2 { return }
            phones[index] = contact
        } else {
            phones.append(contact)
            phones.sort { $0.phone.name.localizedCaseInsensitiveCompare($1.phone.name) == .orderedAscending }
        }
        persistPhones()
    }

    private func persistPhones() {
        if let data = try? JSONEncoder().encode(phones) { defaults.set(data, forKey: "knownPhones") }
    }
    struct Dictation: Codable, Identifiable {
        let id: String
        var text: String
        let date: Date
        var inserted: Bool? = nil
    }
    @Published private(set) var dictations: [Dictation] = []
    var latest: String { dictations.first?.text ?? "" }
    var latestDate: Date? { dictations.first?.date }
    let recoveryPanel = DictationRecoveryPanel()
    private let deliveryLog = Logger(subsystem: "Jotring", category: "Dictation")
    private var pendingReceipts: [String: [(String) -> Void]] = [:]

    private func offerCopy(for id: String, reason: String) {
        status = reason + ". Saved in Recent dictations."
        guard RingControls.unlocked else { return }
        recoveryPanel.show(id: id, reason: reason) { [weak self] board in
            guard let self, let text = self.dictations.first(where: { $0.id == id })?.text else { return false }
            board.clearContents()
            guard board.setString(text, forType: .string) else { return false }
            self.deliveryLog.info("dictation recovery=copied id=\(id, privacy: .private(mask: .hash))")
            return true
        }
    }

    func removeDictation(_ id: String) {
        if recoveryPanel.id == id { recoveryPanel.close() }
        dictations.removeAll { $0.id == id }
        persistDictations()
    }
    private func persistDictations() {
        if let data = try? JSONEncoder().encode(dictations) {
            defaults.set(data, forKey: "dictationHistory")
            defaults.removeObject(forKey: "lastText")
            defaults.removeObject(forKey: "lastDictationDate")
        }
    }
    @Published private(set) var capture: IndexCaptureActivity = .idle
    @Published private var dictationTarget: DictationTarget?
    var captureLabel: String { capture == .recording ? dictationTarget?.label ?? capture.label : capture.label }
    private var latestCaptureTime = -Double.infinity
    private var captureExpiry: DispatchWorkItem?

    private func applyCapture(_ update: CaptureUpdate) {
        let age = Date().timeIntervalSince1970 - update.sentAt
        guard abs(age) < CaptureUpdate.lifetime, update.sentAt > latestCaptureTime else { return }
        latestCaptureTime = update.sentAt
        captureExpiry?.cancel()
        captureExpiry = nil
        dictationTarget = update.dictationTarget
        if capture != update.activity { capture = update.activity }
        guard capture != .idle else { return }
        let expiry = DispatchWorkItem { [weak self] in self?.capture = .idle }
        captureExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + CaptureUpdate.lifetime - max(0, age), execute: expiry)
    }

    @Published private(set) var accessibilityGranted = AXIsProcessTrusted()
    private var pastePending = false
    @Published var automatic: Bool {
        didSet { defaults.set(automatic, forKey: "autoInsert"); sampleFocus(reset: true) }
    }
    @Published var voiceEdits: Bool {
        didSet {
            defaults.set(voiceEdits, forKey: "voiceEdits")
            if !voiceEdits { selectedPassages.removeAll() }
        }
    }
    var rewriteSelection: (@MainActor (String, String) async throws -> String)?
    private struct SelectedPassage {
        let field: UUID
        let press: Double
        let text: String?
    }
    private var selectedPassages: [SelectedPassage] = []

    private var history = FocusHistory()
    private var field: AXUIElement?
    private var targetPID: pid_t?
    private var window: AXUIElement?
    private var selection: CFTypeRef?
    private var fieldToken: UUID?
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private struct RingWatcher {
        let request: RingStateWatch
        let connection: NWConnection
        let key: SymmetricKey
        let expires: TimeInterval
    }
    private var ringWatchers: [UUID: RingWatcher] = [:]
    private func publishRingState() {
        for (id, watcher) in ringWatchers {
            guard phones.contains(where: { $0.id == id && $0.disconnectedAt == nil }) else {
                ringWatchers.removeValue(forKey: id)?.connection.cancel()
                continue
            }
            let state = ringControls.mediaRoutingState(for: id)
            if state != watcher.request.previous || ProcessInfo.processInfo.systemUptime >= watcher.expires {
                ringWatchers.removeValue(forKey: id)
                respond(RingStateReport(watchRingState: watcher.request.watchRingState, state: state),
                        key: watcher.key, to: watcher.connection)
            }
        }
    }
    private var awake = true
    let token: String
    @Published private(set) var invitation: PairingInvite?
    private var expires = Date.distantPast
    private var listener: NWListener?

    func showPairingCode() {
        startListening()
        guard listener != nil, !token.isEmpty else { status = "Restart Cue after unlocking your Keychain."; return }
        let invite = PairingInvite(token: token)
        invitation = invite
        expires = Date().addingTimeInterval(120)
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in
            if self?.invitation?.secret == invite.secret { self?.closePairingCode() }
        }
    }

    func closePairingCode() { invitation = nil; expires = .distantPast }

    private func respond<T: Encodable>(_ value: T, key: SymmetricKey, to connection: NWConnection) {
        guard let payload = try? JSONEncoder().encode(value), let sealed = try? Envelope.seal(payload, key: key)
        else { connection.cancel(); return }
        connection.send(content: sealed, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in })
    }

    private func redeem(_ body: Data, on connection: NWConnection) {
        guard Date() < expires, let invitation, let key = Envelope.key(invitation.secret),
              let plain = try? Envelope.open(body, key: key),
              let request = try? JSONDecoder().decode(PairRequest.self, from: plain)
        else { connection.cancel(); return }
        defaults.set(true, forKey: "pairedReceiver")
        closePairingCode()
        respond(PairResponse(claim: request.claim, credential: token), key: key, to: connection)
    }
    let ringControls: RingControls
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard, port: NWEndpoint.Port = 47391, notebookDirectory: URL? = nil) {
        ringControls = RingControls(defaults: defaults)
        self.port = port
        self.notebookDirectory = notebookDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Jotring/Notebooks")
        self.defaults = defaults
        defaults.register(defaults: ["autoInsert": true, "voiceEdits": true])
        voiceEdits = defaults.bool(forKey: "voiceEdits")
        automatic = defaults.bool(forKey: "autoInsert")
        if defaults === UserDefaults.standard {
            do { token = try MacCredential.migrate(defaults: defaults, oldKey: "pairKey", create: true) ?? "" }
            catch { token = ""; status = "Unlock your Keychain and restart Cue to enable pairing." }
        } else { token = Envelope.newKey() } // Isolated local test receiver
        deliveryLog.info("Mac dictation ready automatic=\(self.automatic) accessibility=\(self.accessibilityGranted)")
        guard !token.isEmpty else { return }
        if let data = defaults.data(forKey: "knownPhones"), let saved = try? JSONDecoder().decode([Contact].self, from: data) { phones = saved }
        ringControls.hasRingPhone = phones.contains { $0.disconnectedAt == nil && $0.ringControlsEnabled == true }
        for contact in phones {
            if let data = try? Data(contentsOf: notebookFile(contact.id)),
               let entries = try? JSONDecoder().decode([Capture].self, from: data) {
                notebooks[contact.id] = entries
                digests[contact.id] = NotebookChunk.digest(of: data)
            }
        }
        if let data = defaults.data(forKey: "dictationHistory") {
            dictations = (try? JSONDecoder().decode([Dictation].self, from: data)) ?? []
        } else if let text = defaults.string(forKey: "lastText"), !text.isEmpty {
            dictations = [Dictation(id: "legacy", text: text, date: defaults.object(forKey: "lastDictationDate") as? Date ?? .distantPast)]
            persistDictations()
        }
        let center = NSWorkspace.shared.notificationCenter
        for (name, enabled) in [(NSWorkspace.screensDidSleepNotification, false), (NSWorkspace.sessionDidResignActiveNotification, false), (NSWorkspace.screensDidWakeNotification, true), (NSWorkspace.sessionDidBecomeActiveNotification, true)] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.awake = enabled; self?.ringControls.resetFocus(awake: enabled); self?.sampleFocus(reset: true) })
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in self?.sampleFocus(); self?.publishRingState() }
        if !phones.isEmpty || latestDate != nil || !latest.isEmpty || defaults.bool(forKey: "pairedReceiver") {
            startListening()
        }
    }

    private func startListening() {
        guard listener == nil, !token.isEmpty else { return }
        do {
            listener = try NWListener(using: .tcp, on: port)
            listener?.service = NWListener.Service(name: MacService.name(for: token), type: MacService.type)
            listener?.stateUpdateHandler = { [weak self] state in
                if case let .failed(error) = state { self?.listener = nil; self?.status = error.localizedDescription }
            }
            listener?.newConnectionHandler = { [weak self] conn in self?.receive(conn) }
            listener?.start(queue: .main)
        } catch { status = error.localizedDescription }
    }
    private func attribute(_ element: AXUIElement, _ key: CFString) -> CFTypeRef? {
        var value: CFTypeRef?
        AXUIElementSetMessagingTimeout(element, 0.15)
        guard AXUIElementCopyAttributeValue(element, key, &value) == .success else { return nil }
        return value
    }
    private func sampleFocus(reset: Bool = false) {
        let now = Date().timeIntervalSince1970
        if reset { fieldToken = nil }
        if !awake { selectedPassages.removeAll() }
        selectedPassages.removeAll { now - $0.press > FocusHistory.maxAge }
        let trusted = AXIsProcessTrusted()
        if accessibilityGranted != trusted { accessibilityGranted = trusted }
        guard automatic, awake, trusted,
              let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let obj = attribute(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedUIElementAttribute as CFString),
              CFGetTypeID(obj) == AXUIElementGetTypeID() else { fieldToken = nil; return }
        let current = obj as! AXUIElement
        var writable: DarwinBoolean = false
        let canReplaceSelection = AXUIElementIsAttributeSettable(current, kAXSelectedTextAttribute as CFString, &writable) == .success && writable.boolValue
        let role = attribute(current, kAXRoleAttribute as CFString) as? String
        guard attribute(current, kAXSubroleAttribute as CFString) as? String != "AXSecureTextField",
              canReplaceSelection || role == (kAXTextAreaRole as String) || role == (kAXTextFieldRole as String),
              let win = attribute(current,kAXWindowAttribute as CFString), CFGetTypeID(win) == AXUIElementGetTypeID(),
              let range = attribute(current,kAXSelectedTextRangeAttribute as CFString) else { fieldToken = nil; return }
        if fieldToken == nil || field != current || window != (win as! AXUIElement) || selection.map({ !CFEqual($0, range) }) != false {
            fieldToken = UUID()
        }
        targetPID = app.processIdentifier
        field = current; window = (win as! AXUIElement); selection = range
        let idle = [CGEventType.keyDown, .leftMouseDown, .rightMouseDown].map {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0)
        }.min() ?? .infinity
        guard idle.isFinite, idle <= FocusHistory.maxAge else { fieldToken = nil; return }
        let activity = floor((now-idle)*4)/4
        history.observe(token: fieldToken, at: now, activity: activity)
    }
    // Only read selected text for a ring press directed at this exact editable field.
    private func selectedPassage(field token: UUID, press: Double) -> SelectedPassage? {
        if let saved = selectedPassages.last(where: { $0.field == token && $0.press == press }) { return saved }
        guard token == fieldToken, let field, let length = selectedLength, length > 0 else { return nil }
        let text = length <= 16384 ? attribute(field, kAXSelectedTextAttribute as CFString) as? String : nil
        let snapshot = SelectedPassage(field: token, press: press, text: text?.utf16.count == length ? text : nil)
        if selectedPassages.count >= 16 { selectedPassages.removeFirst() }
        selectedPassages.append(snapshot)
        return snapshot
    }

    private var selectedLength: Int? {
        guard let selection, CFGetTypeID(selection) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(selection as! AXValue, .cfRange, &range), range.length >= 0 else { return nil }
        return range.length
    }

    // Require an instruction directed at the selection. Ordinary replacement dictation stays literal.
    static func isVoiceEdit(_ words: String) -> Bool {
        let prefix = #"(?i)^\s*(?:(?:can|could|would) you\s+)?(?:please[,\s]+)?"#
        let object = #"(?:this|that|it|the (?:selection|selected (?:text|passage)|highlighted text))"#
        let editVerb = #"(?:rewrite|rephrase|reword|shorten|condense|simplify|translate|summarize|expand|polish|format)\s+"#
        let style = #"(?:(?:sound|read|a (?:bit|little)|more|less|much)\s+)*(?:shorter|longer|polite|formal|casual|concise|clearer|clear|friendly|friendlier|professional|direct)"#
        let end = #"(?:[,\s]+please)?[.!?\s]*$"#
        let patterns = [
            editVerb + object + #"(?:\s+(?:in|into|as|to|for|using|without|with|so)\b.*)?"# + end,
            #"make\s+"# + object + #"\s+"# + style + end,
            #"(?:make|turn)\s+"# + object + #"\s+into\s+.+$"#,
            #"(?:fix|correct)\s+(?:(?:the|its)\s+)?(?:typos?|grammar|spelling|punctuation)(?:\s+in\s+"# + object + #")?"# + end,
        ]
        return patterns.contains { words.range(of: prefix + $0, options: .regularExpression) != nil }
    }

    @MainActor func runVoiceEdit(_ note: Utterance, source: String?, target: UUID) async {
        guard let source, !source.isEmpty, note.text.utf16.count <= 2048 else {
            offerCopy(for: note.id, reason: "Couldn’t read this selection or instruction")
            return
        }
        status = "Rewriting selection…"
        do {
            guard let rewriteSelection else { throw CocoaError(.featureUnsupported) }
            let replacement = try await rewriteSelection(source, note.text)
            guard let index = dictations.firstIndex(where: { $0.id == note.id }) else { return }
            dictations[index].text = replacement
            persistDictations()
            sampleFocus()
            guard voiceEdits, fieldToken == target, let field,
                  attribute(field, kAXSelectedTextAttribute as CFString) as? String == source else {
                offerCopy(for: note.id, reason: "Selection changed. Copy your edit")
                return
            }
            if replacement == source { status = "Selection already matches"; return }
            guard insert(replacement, into: field, expectedSelection: source, completion: { verified in
                guard let i = self.dictations.firstIndex(where: { $0.id == note.id }) else { return }
                if verified {
                    self.dictations[i].inserted = true
                    self.persistDictations()
                } else { self.offerCopy(for: note.id, reason: "Couldn’t confirm edit") }
            }) else {
                offerCopy(for: note.id, reason: "Couldn’t replace selection")
                return
            }
        } catch {
            guard dictations.contains(where: { $0.id == note.id }) else { return }
            offerCopy(for: note.id, reason: "Edit failed. " + error.localizedDescription)
        }
    }

    deinit {
        timer?.invalidate()
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
    }
    var sourceImage: (String) async throws -> Data = { _ in throw URLError(.fileDoesNotExist) }
    var ownsCapture: (String, String) -> Bool = { _, _ in false }
    var pageSource: (String) -> URL? = { _ in nil }
    private let recallPanel = DeskRecallPreview()
    private var previewReceipts: [String: Date] = [:]

    func closeRecallPreview() { recallPanel.close() }

    @discardableResult
    func previewRecall(query: String, answer: String, sources: [RecallSource], field expected: UUID? = nil, canConfirm: Bool = false) -> UUID? {
        recallPanel.show(query: query, answer: answer, sources: sources, sourceURL: pageSource, sourceImage: sourceImage, pickField: expected == nil, canConfirm: canConfirm) { [weak self] in
            guard let self else { return false }
            self.sampleFocus()
            guard let current = self.fieldToken, expected == nil || expected == current,
                  let field = self.field, !self.pastePending else { return false }
            return self.insert(answer, into: field)
        }
    }

    private func acceptPreview(_ packet: RingRecallPacket) -> String {
        let now = Date()
        previewReceipts = previewReceipts.filter { now.timeIntervalSince($0.value) < 120 }
        let receipt = "previewed:" + packet.id
        let deferred = "deferred:" + packet.id
        guard !packet.id.isEmpty, !packet.answer.isEmpty else { return deferred }
        if previewReceipts[packet.id] != nil { return receipt }
        guard packet.field == fieldToken,
              history.atPress(packet.pressedAt, now: now.timeIntervalSince1970)?.token == packet.field else { return deferred }
        let ticket = previewRecall(query: packet.query, answer: packet.answer, sources: packet.sources,
                                   field: packet.field, canConfirm: packet.canConfirm == true)
        previewReceipts[packet.id] = now
        return ticket.map { receipt + ":" + $0.uuidString } ?? receipt
    }

    private func receive(_ conn: NWConnection) {
        conn.start(queue: .main)
        let readDeadline = DispatchWorkItem { conn.cancel() }
        DispatchQueue.main.asyncAfter(deadline: .now()+8, execute: readDeadline)
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { data, _, _, _ in
            guard let data, data.count == 4 else { conn.cancel(); return }
            let count = data.reduce(0) { ($0 << 8) + Int($1) }
            guard (29...131072).contains(count) else { conn.cancel(); return }
            conn.receive(minimumIncompleteLength: count, maximumLength: count) { body, _, _, _ in
                guard let body, body.count == count, let key = Envelope.key(self.token) else { conn.cancel(); return }
                guard let plain = try? Envelope.open(body, key: key) else { self.redeem(body, on: conn); return }
                if let watch = try? JSONDecoder().decode(RingStateWatch.self, from: plain) {
                    guard self.phones.contains(where: { $0.id == watch.phone.id && $0.disconnectedAt == nil }) else {
                        conn.cancel(); return
                    }
                    readDeadline.cancel()
                    let watcher = RingWatcher(request: watch, connection: conn, key: key,
                                              expires: ProcessInfo.processInfo.systemUptime + 25)
                    self.ringWatchers.updateValue(watcher, forKey: watch.phone.id)?.connection.cancel()
                    self.publishRingState()
                    return
                }
                if let notice = try? JSONDecoder().decode(MacDisconnect.self, from: plain) {
                    self.disconnect(notice)
                    self.respond(notice, key: key, to: conn)
                    return
                }
                if let activity = try? JSONDecoder().decode(RingActivityPreview.self, from: plain), ["ring.activity", "ring.contact", "ring.twoPresses", "ring.followUpAudio", "ring.pickerStep", "ring.broadcastStep", "ring.firmwareClicks"].contains(activity.type) {
                    let ready = self.phones.contains { $0.id == activity.phone.id && $0.disconnectedAt == nil && $0.ringControlsEnabled == true }
                    let accepted = ready && self.awake && self.ringControls.previewClicks(activity)
                    if activity.wantsPageReceipt == true && ["ring.twoPresses", "ring.firmwareClicks"].contains(activity.type) {
                        self.respond(PageGestureReply(accepted: accepted, savingPage: self.ringControls.isSaving(phone: activity.phone.id, gesture: activity.observed),
                                                     pickerUntil: self.ringControls.pickerDeadline(for: activity.phone.id)), key: key, to: conn)
                    } else { self.respond(accepted, key: key, to: conn) }
                    return
                }
                if let clicks = try? JSONDecoder().decode(MacClicks.self, from: plain), ["ring.command", "ring.clicks"].contains(clicks.type) {
                    let paired = self.phones.contains { $0.id == clicks.phone.id && $0.disconnectedAt == nil }
                    if !paired { self.ringControls.feedback = "Pair this phone with Cue before using ring controls." }
                    let handled = paired && self.awake && self.ringControls.accept(clicks)
                    if clicks.wantsPageReceipt == true {
                        self.respond(PageGestureReply(accepted: handled, savingPage: self.ringControls.isSaving(phone: clicks.phone.id, gesture: clicks.released), pickerUntil: self.ringControls.pickerDeadline(for: clicks.phone.id)), key: key, to: conn)
                    } else { self.respond(handled, key: key, to: conn) }
                    return
                }
                let hello = try? JSONDecoder().decode(MacHello.self, from: plain)
                struct Sender: Decodable { var phone: PhoneIdentity? }
                let sender = try? JSONDecoder().decode(Sender.self, from: plain)
                if let packet = try? JSONDecoder().decode(PageCommentPacket.self, from: plain), packet.type == "page.comment" {
                    guard let phone = sender?.phone, self.phones.contains(where: { $0.id == phone.id && $0.disconnectedAt == nil }),
                          !packet.recordingID.isEmpty, packet.recordingID.count <= 512, !packet.words.isEmpty else { conn.cancel(); return }
                    let result = self.ringControls.attach(packet, from: phone.id)
                    let prefix = result == .added ? "annotated:" : result == .unavailable ? "unavailable:" : "retry:"
                    guard let data = try? Envelope.seal(Data((prefix + packet.recordingID).utf8), key: key) else { conn.cancel(); return }
                    conn.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                    return
                }
                if let phone = sender?.phone { self.heard(phone, hello: hello) }
                if let hello {
                    self.respond(MacHelloReply(challenge: hello.challenge, computerName: Host.current().localizedName ?? "Mac",
                                               savedPageRecovery: true, notebookVersion: 1, notebookDigest: hello.phone.flatMap { self.digests[$0.id] }),
                                 key: key, to: conn)
                    return
                }
                if let chunk = try? JSONDecoder().decode(NotebookChunk.self, from: plain) {
                    do { self.respond(try self.accept(chunk), key: key, to: conn) }
                    catch { conn.cancel() }
                    return
                }
                if let update = try? JSONDecoder().decode(CaptureUpdate.self, from: plain) {
                    if let phone = sender?.phone { self.ringControls.annotationActivity(update, from: phone.id) }
                    self.applyCapture(update)
                    self.respond(update, key: key, to: conn)
                    return
                }
                self.sampleFocus()
                if let probe = try? JSONDecoder().decode(FocusProbe.self, from: plain) {
                    let annotation = sender?.phone.flatMap { phone in
                        probe.annotationIntent.flatMap { self.ringControls.annotationFocus(phone: phone.id, press: probe.pressedAt, intent: $0) }
                    }
                    var captureID: String?
                    if let phone = sender?.phone, let gesture = probe.savedGesture, let scope = probe.notebookScope,
                       let id = self.ringControls.savedCaptureID(phone: phone.id, gesture: gesture), self.ownsCapture(id, scope) {
                        captureID = id
                    }
                    let focus = self.history.atPress(probe.pressedAt, now: Date().timeIntervalSince1970)
                    if self.voiceEdits, annotation == nil, probe.savedGesture == nil, let focus {
                        _ = self.selectedPassage(field: focus.token, press: probe.pressedAt)
                    }
                    let reply = FocusReply(savedCaptureID: captureID, pageAnnotation: annotation == nil ? nil : true, durableAnnotation: annotation == nil ? nil : true, nonce: probe.nonce, focus: annotation ?? focus)
                    guard let payload = try? JSONEncoder().encode(reply), let data = try? Envelope.seal(payload, key: key) else {conn.cancel(); return}
                    conn.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                    return
                }
                struct Confirmation: Decodable { let type: String; let ticket: UUID }
                var recallReceipt: String?
                if let confirm = try? JSONDecoder().decode(Confirmation.self, from: plain), confirm.type == "recall.insert" {
                    recallReceipt = self.recallPanel.confirm(confirm.ticket)
                } else if let packet = try? JSONDecoder().decode(RingRecallPacket.self, from: plain), packet.type == "recall.preview" {
                    recallReceipt = self.acceptPreview(packet)
                }
                if let receipt = recallReceipt {
                    guard let ack = try? Envelope.seal(Data(receipt.utf8), key: key) else { conn.cancel(); return }
                    conn.send(content: ack, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                    return
                }
                guard let note = try? JSONDecoder().decode(Utterance.self, from: plain),
                      !note.text.isEmpty, abs(Date().timeIntervalSince1970 - note.time) < 86400 else { conn.cancel(); return }
                var seen = self.defaults.dictionary(forKey: "receipts") as? [String: Double] ?? [:]
                seen = seen.filter { Date().timeIntervalSince1970 - $0.value < 172800 }
                var deferred = self.defaults.dictionary(forKey: "deferredDictations") as? [String: Double] ?? [:]
                deferred = deferred.filter { Date().timeIntervalSince1970 - $0.value < 172800 }
                func acknowledge(_ result: String) {
                    guard let ack = try? Envelope.seal(Data((result + note.id).utf8), key: key) else { conn.cancel(); return }
                    conn.send(content: ack, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                }
                var annotations = self.defaults.dictionary(forKey: "pageAnnotationReceipts") as? [String: Double] ?? [:]
                annotations = annotations.filter { Date().timeIntervalSince1970 - $0.value < 172800 }
                if let phone = sender?.phone {
                    let receiptKey = phone.id.uuidString + ":" + note.id
                    if annotations[receiptKey] != nil { acknowledge("annotated:"); return }
                    if self.ringControls.attach(note, from: phone.id) {
                        annotations[receiptKey] = Date().timeIntervalSince1970
                        self.defaults.set(annotations, forKey: "pageAnnotationReceipts")
                        acknowledge("annotated:")
                        return
                    }
                }
                if note.requestInsertionReceipt == true, self.pendingReceipts[note.id] != nil {
                    self.pendingReceipts[note.id]?.append(acknowledge)
                    return
                }
                var awaitingInsertion = false
                if seen[note.id] == nil && deferred[note.id] == nil {
                    let now = Date().timeIntervalSince1970
                    self.dictations.removeAll { $0.id == note.id }
                    self.dictations.insert(Dictation(id: note.id, text: note.text, date: Date(timeIntervalSince1970: note.time)), at: 0)
                    self.dictations = Array(self.dictations.prefix(50))
                    self.persistDictations()
                    if self.automatic, self.voiceEdits, let token = note.field, Self.isVoiceEdit(note.text),
                       self.history.atPress(note.time, now: now)?.token == token,
                       let passage = self.selectedPassage(field: token, press: note.time) {
                        seen[note.id] = now
                        self.defaults.set(seen, forKey: "receipts")
                        // Model latency can exceed the phone's delivery timeout. The Mac owns this request now.
                        acknowledge("received:")
                        Task { @MainActor in await self.runVoiceEdit(note, source: passage.text, target: token) }
                        return
                    }
                    if let field = note.field, field != self.fieldToken || self.history.atPress(note.time, now: now)?.token != field {
                        deferred[note.id] = now
                        self.offerCopy(for: note.id, reason: "Text field changed")
                    } else {
                        seen[note.id] = now
                        if self.automatic, note.field != nil, let field = self.field {
                            self.pendingReceipts[note.id] = note.requestInsertionReceipt == true ? [acknowledge] : []
                            awaitingInsertion = self.insert(note.text, into: field) { verified in
                                if verified, let index = self.dictations.firstIndex(where: { $0.id == note.id }) {
                                    self.dictations[index].inserted = true
                                    self.persistDictations()
                                }
                                if !verified, self.dictations.contains(where: { $0.id == note.id }) {
                                    self.offerCopy(for: note.id, reason: "Couldn’t confirm insertion")
                                }
                                for reply in self.pendingReceipts.removeValue(forKey: note.id) ?? [] {
                                    reply(verified ? "inserted:" : "saved:")
                                }
                            }
                            if !awaitingInsertion {
                                self.pendingReceipts.removeValue(forKey: note.id)
                                self.offerCopy(for: note.id, reason: "Couldn’t insert dictation")
                            }
                        } else if self.automatic, note.field != nil {
                            self.offerCopy(for: note.id, reason: "Text field unavailable")
                        } else { self.status = "Saved in Recent dictations" }
                    }
                    self.defaults.set(seen, forKey: "receipts")
                    self.defaults.set(deferred, forKey: "deferredDictations")
                }
                if note.requestInsertionReceipt == true {
                    if !awaitingInsertion {
                        if let entry = self.dictations.first(where: { $0.id == note.id }) {
                            acknowledge(entry.inserted == true ? "inserted:" : "saved:")
                        } else { acknowledge("received:") }
                    }
                } else { acknowledge(deferred[note.id] == nil ? "received:" : "deferred:") }
            }
        }
    }
    @discardableResult private func insert(_ text: String, into field: AXUIElement, expectedSelection: String? = nil, completion: ((Bool) -> Void)? = nil) -> Bool {
        guard let pid = targetPID,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let token = fieldToken,
              let selected = selection, CFGetTypeID(selected) == AXValueGetTypeID(), AXValueGetType(selected as! AXValue) == .cfRange else {
            status = "Focus changed. Use Copy dictation."
            return false
        }
        let before = selected as! AXValue
        let previousText = attribute(field, kAXValueAttribute as CFString) as? String
        let app = AXUIElementCreateApplication(pid)
        // Invoke the editor's ordinary Paste action so web composers receive a paste/input event.
        // Some Electron editors report success for an AXSelectedText write but ignore the edit.
        guard !pastePending else { status = "Another paste is finishing. Use Copy dictation."; return false }
        guard let menu = pasteItem(in: app) else {
            // Native text fields may be writable even in an app with no Edit menu.
            sampleFocus()
            guard fieldToken == token,
                  expectedSelection.map({ attribute(field, kAXSelectedTextAttribute as CFString) as? String == $0 }) ?? true,
                  AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString) == .success else {
                status = "This editor did not accept dictation. Use Copy dictation."
                return false
            }
            status = "Text edit requested"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                let verified = self?.verifyInsertion(text, field: field, pid: pid, before: before, previousText: previousText) == true
                completion?(verified)
            }
            return true
        }
        let board = NSPasteboard.general
        let oldCount = board.changeCount
        var oldItems: [NSPasteboardItem] = []
        for item in board.pasteboardItems ?? [] {
            let copy = NSPasteboardItem()
            for type in item.types {
                guard let data = item.data(forType: type), copy.setData(data, forType: type) else {
                    status = "Could not preserve the clipboard. Use Copy dictation."
                    return false
                }
            }
            oldItems.append(copy)
        }
        sampleFocus()
        guard board.changeCount == oldCount, fieldToken == token,
              expectedSelection.map({ attribute(field, kAXSelectedTextAttribute as CFString) as? String == $0 }) ?? true,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            status = "Focus or clipboard changed. Use Copy dictation."
            return false
        }
        pastePending = true
        board.clearContents()
        let wrote = board.setString(text, forType: .string)
        let stagedCount = board.changeCount
        let pasted = wrote && AXUIElementPerformAction(menu, kAXPressAction as CFString) == .success
        status = pasted ? "Paste requested in " + (NSWorkspace.shared.frontmostApplication?.localizedName ?? "editor") : "Paste failed. Use Copy dictation."
        // Never overwrite a newer copy operation while the target is handling Paste.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            if board.changeCount == stagedCount {
                board.clearContents()
                if !oldItems.isEmpty { board.writeObjects(oldItems) }
            }
            self?.pastePending = false
            if pasted {
                let verified = self?.verifyInsertion(text, field: field, pid: pid, before: before, previousText: previousText) == true
                completion?(verified)
            }
        }
        return pasted
    }

    private func verifyInsertion(_ text: String, field: AXUIElement, pid: pid_t, before: AXValue, previousText: String?) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let previousText, let value = attribute(field, kAXValueAttribute as CFString) as? NSString,
              value as String != previousText else { return false }
        var range = CFRange()
        let length = (text as NSString).length
        guard AXValueGetValue(before, .cfRange, &range), range.location >= 0,
              range.location <= value.length, length <= value.length - range.location,
              value.substring(with: NSRange(location: range.location, length: length)) == text else { return false }
        status = "Inserted"
        return true
    }

    private func pasteItem(in app: AXUIElement) -> AXUIElement? {
        guard let object = attribute(app, kAXMenuBarAttribute as CFString),
              CFGetTypeID(object) == AXUIElementGetTypeID(),
              let headings = attribute(object as! AXUIElement, kAXChildrenAttribute as CFString) as? [AXUIElement] else { return nil }
        for heading in headings {
            guard let menus = attribute(heading, kAXChildrenAttribute as CFString) as? [AXUIElement],
                  let menu = menus.first,
                  let items = attribute(menu, kAXChildrenAttribute as CFString) as? [AXUIElement] else { continue }
            for item in items {
                let shortcut = attribute(item, kAXMenuItemCmdCharAttribute as CFString) as? String
                let modifiers = attribute(item, kAXMenuItemCmdModifiersAttribute as CFString) as? NSNumber
                if shortcut?.lowercased() == "v" && modifiers?.intValue == 0 { return item }
            }
        }
        return nil
    }
}
