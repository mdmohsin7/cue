import SwiftUI
import UserNotifications
import Network
import CryptoKit
import ComposeApp

// The containing app owns the ring connection. Only phone-targeted text crosses into the keyboard.
final class VoiceDispatch: ObservableObject {
    static let shared = VoiceDispatch()
    private let prefs = UserDefaults.standard
    private var inFlight = false
    @Published private(set) var hasPendingPageComment = false
    private var sendingComments = Set<String>()
    private var waitingComments = Set<String>()
    func resumePageComments() {
        guard !waitingComments.isEmpty else { return }
        waitingComments.removeAll()
        drain()
    }

    private func deliverComment(slot: String, note: Utterance) {
        guard let row = prefs.dictionary(forKey: slot), !waitingComments.contains(slot),
              !sendingComments.contains(slot) else { return }
        func keepForReview() {
            var saved = row
            saved["target"] = "saved"
            prefs.set(saved, forKey: slot)
            status = "Saved for review on iPhone"
            DispatchQueue.main.async { self.drain() }
        }
        guard let key = PairedMac.shared.credential, row["peer"] as? String == MacService.name(for: key) else {
            keepForReview(); return
        }
        let packet = PageCommentPacket(recordingID: note.id, words: note.text, pressedAt: note.time,
            token: (row["field"] as? String).flatMap(UUID.init(uuidString:)),
            gesture: (row["gesture"] as? String).flatMap(Double.init))
        guard let bytes = try? JSONEncoder().encode(packet) else { keepForReview(); return }
        sendingComments.insert(slot)
        PairedMac.shared.send(bytes, credential: key) { reply in
            self.sendingComments.remove(slot)
            guard PairedMac.shared.credential == key, self.prefs.dictionary(forKey: slot)?["target"] as? String == "page" else { return }
            switch reply.flatMap({ String(data: $0, encoding: .utf8) }) {
            case "annotated:" + note.id:
                self.prefs.removeObject(forKey: slot)
                self.status = "Added to saved page"
                self.drain()
            case "unavailable:" + note.id:
                keepForReview()
            default:
                self.waitingComments.insert(slot)
                self.status = "Waiting for Mac"
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
                    if self.waitingComments.remove(slot) != nil { self.drain() }
                }
            }
        }
    }
    private var unconfirmed = Set<String>()
    private var sendingToAgent = Set<String>()
    private var observer: NSObjectProtocol?
    @Published var status = ""
    struct MacReceipt {
        let text: String
        let time: Double
        let inserted: Bool?
    }
    @Published private(set) var lastMacReceipt: MacReceipt?
    private lazy var keyboardStore: UserDefaults? = {
        let group = "group." + (Bundle.main.bundleIdentifier ?? "") + ".dictation"
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) != nil else { return nil }
        return UserDefaults(suiteName: group)
    }()

    init() {
        observer = NotificationCenter.default.addObserver(forName: Notification.Name("IndexVoiceReady"), object: nil, queue: .main) { [weak self] _ in self?.drain() }
    }
    var canRetry: Bool { !unconfirmed.isEmpty }
    func retry() { unconfirmed.removeAll(); drain() }
    func macPairingChanged() {
        for (slot, value) in prefs.dictionaryRepresentation() where slot.hasPrefix("voice.out.") {
            guard var row = value as? [String: Any], ["mac", "page"].contains(row["target"] as? String ?? "") else { continue }
            row["target"] = "saved"
            row.removeValue(forKey: "field")
            prefs.set(row, forKey: slot)
        }
        waitingComments.removeAll()
        hasPendingPageComment = false
        unconfirmed.removeAll()
        lastMacReceipt = nil
        status = ""
    }
    func drain() {
        let keys = prefs.dictionaryRepresentation().keys.filter { $0.hasPrefix("voice.out.") }
        let rows = keys.compactMap { k -> (String, Utterance, String)? in
            guard let d = prefs.dictionary(forKey: k), let id = d["id"] as? String, let text = d["text"] as? String,
                  let time = d["time"] as? Double, let dest = d["target"] as? String else { return nil }
            return (k, Utterance(id: id, text: text, time: time), dest)
        }.sorted { $0.1.time < $1.1.time }
        hasPendingPageComment = rows.contains { $0.2 == "page" }
        // A notebook storage failure must not interrupt typing into a focused editor.
        var toArchive = rows.compactMap { row -> (Utterance, String?)? in
            let record = prefs.dictionary(forKey: row.0)
            let target = record?["agent"] as? String
            guard record?["archived"] as? Bool != true, target?.hasPrefix("ask:") != true else { return nil }
            return (row.1, record?["scope"] as? String)
        }
        for (key, value) in prefs.dictionaryRepresentation() where key.hasPrefix("voice.notebookPending.") {
            if let data = value as? Data, let note = try? JSONDecoder().decode(Utterance.self, from: data) {
                toArchive.append((note, prefs.string(forKey: "voice.pendingScope." + note.id)))
            }
        }
        for (note, scope) in toArchive {
            let key = "voice.notebookPending." + note.id
            do {
                try Notebook.shared.notebook(for: scope, recording: note.id).capture(note)
                let slot = "voice.out." + note.id
                if var record = prefs.dictionary(forKey: slot), record["archived"] as? Bool != true {
                    record["archived"] = true
                    prefs.set(record, forKey: slot)
                }
                if prefs.object(forKey: key) != nil { prefs.removeObject(forKey: key); prefs.removeObject(forKey: "voice.pendingScope." + note.id) }
            } catch {
                if let data = try? JSONEncoder().encode(note) { prefs.set(data, forKey: key); prefs.set(scope, forKey: "voice.pendingScope." + note.id) }
                Notebook.shared.issue = "Transcript pending. Reopen Cue to save it."
            }
        }
        for (slot, _, route) in rows where route == "saved" {
            let record = prefs.dictionary(forKey: slot)
            guard record?["archived"] as? Bool == true else { continue }
            if record?["notebookCapture"] as? Bool == true, record?["analyzeCapture"] as? Bool == true, let scope = record?["scope"] as? String,
               CloudSession.read()?.scope == scope, let text = record?["text"] as? String,
               let id = record?["id"] as? String, let time = record?["time"] as? Double {
                do { try Notebook.shared.notebook(for: scope).queueCapture(Utterance(id: id, text: text, time: time), scope: scope) }
                catch { continue }
            }
            prefs.removeObject(forKey: slot)
        }
        for (slot, note, route) in rows where route == "agent" {
            guard sendingToAgent.insert(slot).inserted else { continue }
            let generation = prefs.dictionary(forKey: slot)?["agent"] as? String
            Task { @MainActor in
                if let uuid = self.prefs.dictionary(forKey: slot)?["namedAgent"] as? String {
                    let scope = self.prefs.dictionary(forKey: slot)?["scope"] as? String
                    if CloudSession.read()?.scope == scope {
                        var task = UIBackgroundTaskIdentifier.invalid
                        func finish() {
                            if task != .invalid { UIApplication.shared.endBackgroundTask(task); task = .invalid }
                        }
                        task = UIApplication.shared.beginBackgroundTask(withName: "Ring agent reply") { finish() }
                        defer { finish() }
                        let result = (try? await IndexAgent().deliverAddressed(id: note.id, uuid: uuid, text: note.text, pressed: Int64(note.time * 1000), scope: scope ?? "")) ?? "Delivery unconfirmed. Check your agent."
                        if CloudSession.read()?.scope == scope {
                            self.status = result
                            let content = UNMutableNotificationContent()
                            content.title = "Ring agent"
                            content.body = result
                            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "jotring.agent." + note.id, content: content, trigger: nil))
                            if let scope { HeadphoneReply.shared.speak(result, scope: scope) }
                        }
                    }
                } else if let generation, generation.hasPrefix("ask:") {
                    let cloud = JotringAccount.shared
                    if let session = cloud.session, generation == "ask:" + session.generation {
                        let id = "ring-" + SHA256.hash(data: Data(note.id.utf8)).map { String(format: "%02x", $0) }.joined()
                        var background = UIBackgroundTaskIdentifier.invalid
                        func endBackground() {
                            if background != .invalid { UIApplication.shared.endBackgroundTask(background); background = .invalid }
                        }
                        background = UIApplication.shared.beginBackgroundTask(withName: "Jotring ring chat") { endBackground() }
                        defer { endBackground() }
                        do {
                            let context = await PairedMac.shared.recallContext(at: note.time, session: session)
                            guard cloud.session?.generation == session.generation else { throw CancellationError() }
                            let answer = try await cloud.ask(note.text, id: id, capture: context)
                            guard cloud.session?.generation == session.generation else { throw CancellationError() }
                            cloud.presentRingAnswer(answer, showChat: false)
                            let shown = await self.previewRecall(answer, for: note, generation: session.generation)
                            if !shown, cloud.session?.generation == session.generation { cloud.showRingAnswer(answer) }
                            self.status = shown ? "Recall preview on Mac" : "Recall answer on iPhone"
                        } catch is CancellationError {} catch {
                            if cloud.session?.generation == session.generation { cloud.reportRingIssue(error.localizedDescription, prompt: note.text, id: id) }
                        }
                    } else { self.status = "The Recall shortcut changed. Choose it again on the ring page." }
                } else if let generation {
                    self.status = (try? await IndexAgent().send(id: note.id, text: note.text, target: generation)) ?? "Delivery unconfirmed. Review this note and retry."
                } else {
                    self.status = "Webhook changed. Review the note before sending."
                }
                self.prefs.removeObject(forKey: slot)
                self.sendingToAgent.remove(slot)
                self.drain()
            }
        }
        for (slot, note, route) in rows where route == "page" { deliverComment(slot: slot, note: note) }
        guard !inFlight, let (slot, original, route) = rows.first(where: { $0.2 != "page" && $0.2 != "saved" && $0.2 != "agent" && !unconfirmed.contains($0.0) }) else { return }
        let store = keyboardStore
        let history = store?.data(forKey: "voice.keyboardFocus.v1").flatMap { try? JSONDecoder().decode(FocusHistory.self, from: $0) }
        let phone = history?.atPress(original.time, now: Date().timeIntervalSince1970, activeKeyboard: true)
        var note = original
        func saveForPhone(_ field: UUID?, checkKeyboard: Bool = false, notebookConfirmed: Bool = false) {
            var queuedForAnalysis = false
            if notebookConfirmed, route == "auto", field == nil, prefs.dictionary(forKey: slot)?["analyzeCapture"] as? Bool == true,
               let scope = prefs.dictionary(forKey: slot)?["scope"] as? String, CloudSession.read()?.scope == scope {
                do {
                    let notebook = try Notebook.shared.notebook(for: scope)
                    try notebook.capture(note)
                    try notebook.queueCapture(note, scope: scope)
                    queuedForAnalysis = true
                } catch {
                    Notebook.shared.issue = "Recording pending. Reopen Cue to sync it."
                    return
                }
            }
            note.matchKeyboardFocus = checkKeyboard && field == nil && !queuedForAnalysis
            note.field = field
            if let store, let data = try? JSONEncoder().encode(note) {
                store.set(data, forKey: slot); prefs.removeObject(forKey: slot)
            } else {
                var row = prefs.dictionary(forKey: slot) ?? [:]; row["target"] = "saved"; prefs.set(row, forKey: slot)
            }
            status = field == nil ? "Saved for review" : "Sent to iPhone keyboard"
            DispatchQueue.main.async { self.drain() }
        }
        if route == "phone" { saveForPhone((prefs.dictionary(forKey: slot)?["field"] as? String).flatMap(UUID.init(uuidString:))); return }
        let age = Date().timeIntervalSince1970 - note.time
        if age < 0 || age > FocusHistory.maxAge { saveForPhone(nil, notebookConfirmed: age >= 0); return }
        guard let credential = PairedMac.shared.credential else {
            if route == "mac" { saveForPhone(nil) }
            else { saveForPhone(phone?.token, checkKeyboard: true, notebookConfirmed: true) }
            return
        }
        func exchange(_ data: Data, completion: @escaping (Data?) -> Void) {
            inFlight = true
            PairedMac.shared.send(data, credential: credential) { reply in
                self.inFlight = false
                guard PairedMac.shared.credential == credential else { saveForPhone(nil); return }
                completion(reply)
            }
        }
        func deliver(_ field: UUID?) {
            note.requestInsertionReceipt = true
            note.field = field
            guard let data = try? JSONEncoder().encode(note) else { saveForPhone(nil); return }
            let sendMs = Int64(Date().timeIntervalSince1970 * 1000)
            exchange(data) { reply in
                let inserted = reply == Data(("inserted:" + note.id).utf8)
                let saved = reply == Data(("saved:" + note.id).utf8)
                let annotated = reply == Data(("annotated:" + note.id).utf8)
                let received = reply == Data(("received:" + note.id).utf8)
                let outcome = annotated ? "annotated" : inserted ? "inserted" : saved ? "saved" : received ? "received" : "unconfirmed"
                NSLog("DictationTiming pressMs=%lld sendMs=%lld receiptMs=%lld outcome=%@", Int64((note.time * 1000).rounded()), sendMs, Int64(Date().timeIntervalSince1970 * 1000), outcome)
                if annotated || inserted || saved || received {
                    self.prefs.removeObject(forKey: slot)
                    self.lastMacReceipt = MacReceipt(text: note.text, time: note.time, inserted: inserted ? true : (saved ? false : nil))
                    self.status = annotated ? "Added to saved page" : inserted ? "Inserted on Mac" : (saved ? "Saved in Recent dictations on Mac" : "Received by Mac")
                    self.drain()
                } else if reply == Data(("deferred:" + note.id).utf8) { saveForPhone(nil) }
                else { self.unconfirmed.insert(slot); self.status = "Mac delivery unconfirmed. Retry when connected."; self.drain() }
            }
        }
        if route == "mac" {
            if let peer = prefs.dictionary(forKey: slot)?["peer"] as? String, peer != MacService.name(for: credential) { saveForPhone(nil); return }
            deliver((prefs.dictionary(forKey: slot)?["field"] as? String).flatMap(UUID.init(uuidString:)))
            return
        }
        let probe = FocusProbe(annotationIntent: "claim", nonce: UUID(), pressedAt: note.time)
        guard let data = try? JSONEncoder().encode(probe) else { saveForPhone(phone?.token, checkKeyboard: true); return }
        exchange(data) { data in
            let reply = data.flatMap { try? JSONDecoder().decode(FocusReply.self, from: $0) }
            guard reply?.nonce == probe.nonce, let mac = reply?.focus, reply?.pageAnnotation == true || macWins(phone: phone, mac: mac) else {
                saveForPhone(phone?.token, checkKeyboard: true, notebookConfirmed: data == nil || (reply?.nonce == probe.nonce && reply?.focus == nil)); return
            }
            var row = self.prefs.dictionary(forKey: slot) ?? [:]
            if reply?.durableAnnotation == true {
                row["target"] = "page"
                row["field"] = mac.token.uuidString
                row["peer"] = MacService.name(for: credential)
                self.prefs.set(row, forKey: slot)
                self.drain()
                return
            }
            row["target"] = "mac"; row["field"] = mac.token.uuidString
            self.prefs.set(row, forKey: slot)
            deliver(mac.token)
        }
    }
    // Resolve against the button-press timestamp once, before recognition or retries can age out focus.
    @MainActor func recordingRoute(at time: Double) async -> [String: String] {
        let now = Date().timeIntervalSince1970
        let pairing = PairedMac.shared
        let offlinePage: [String: String]? = pairing.credential.flatMap { key in
            pairing.savedPageGesture(at: time).map { ["target": "page", "gesture": String($0), "peer": MacService.name(for: key)] }
        }
        guard time > 0, (0...FocusHistory.maxAge).contains(now - time) else { return offlinePage ?? ["target": "saved"] }
        let phone = keyboardStore?.data(forKey: "voice.keyboardFocus.v1")
            .flatMap { try? JSONDecoder().decode(FocusHistory.self, from: $0) }?
            .atPress(time, now: now, activeKeyboard: true)
        let local = phone.map { ["target": "phone", "field": $0.token.uuidString] } ?? ["target": "saved"]
        guard let credential = PairedMac.shared.credential else { return local }
        let probe = FocusProbe(annotationIntent: "claim", nonce: UUID(), pressedAt: time)
        guard let bytes = try? JSONEncoder().encode(probe) else { return local }
        let data: Data? = await withCheckedContinuation { continuation in
            PairedMac.shared.send(bytes, credential: credential) { continuation.resume(returning: $0) }
        }
        guard PairedMac.shared.credential == credential else { return local }
        guard let data else { return offlinePage ?? local }
        guard let reply = try? JSONDecoder().decode(FocusReply.self, from: data), reply.nonce == probe.nonce,
              let mac = reply.focus, reply.pageAnnotation == true || macWins(phone: phone, mac: mac) else { return local }
        return ["target": reply.durableAnnotation == true ? "page" : "mac", "field": mac.token.uuidString, "peer": MacService.name(for: credential)]
    }

    @MainActor private func previewRecall(_ display: RecallDisplay, for note: Utterance, generation: String) async -> Bool {
        let now = Date().timeIntervalSince1970
        guard (0...FocusHistory.maxAge).contains(now - note.time), let credential = PairedMac.shared.credential else { return false }
        let phone = keyboardStore?.data(forKey: "voice.keyboardFocus.v1")
            .flatMap { try? JSONDecoder().decode(FocusHistory.self, from: $0) }?
            .atPress(note.time, now: now, activeKeyboard: true)
        func exchange<T: Encodable>(_ packet: T) async -> Data? {
            guard let data = try? JSONEncoder().encode(packet), PairedMac.shared.credential == credential,
                  JotringAccount.shared.session?.generation == generation else { return nil }
            return await withCheckedContinuation { continuation in
                PairedMac.shared.send(data, credential: credential) { continuation.resume(returning: $0) }
            }
        }
        let probe = FocusProbe(nonce: UUID(), pressedAt: note.time)
        guard let data = await exchange(probe), let reply = try? JSONDecoder().decode(FocusReply.self, from: data),
              reply.nonce == probe.nonce, let mac = reply.focus, macWins(phone: phone, mac: mac) else { return false }
        struct Preview: Encodable {
            var type = "recall.preview"
            var canConfirm = true
            let id: String
            let query: String
            let answer: String
            let sources: [RecallSource]
            let field: UUID
            let pressedAt: TimeInterval
        }
        let id = display.id.uuidString
        let packet = Preview(id: id, query: display.question, answer: display.result.answer,
                             sources: display.result.sources, field: mac.token, pressedAt: note.time)
        guard let ack = await exchange(packet), let receipt = String(data: ack, encoding: .utf8) else { return false }
        let prefix = "previewed:" + id
        if receipt == prefix { return true }
        guard receipt.hasPrefix(prefix + ":"), let ticket = UUID(uuidString: String(receipt.dropFirst(prefix.count + 1))) else { return false }
        struct Confirm: Encodable { var type = "recall.insert"; let ticket: UUID }
        IndexAgent().armRecallInsert { complete in
            Task { @MainActor in
                guard PairedMac.shared.credential == credential, JotringAccount.shared.session?.generation == generation else {
                    complete(KotlinBoolean(bool: false)); return
                }
                let reply = await exchange(Confirm(ticket: ticket))
                complete(KotlinBoolean(bool: reply != Data("inactive".utf8)))
            }
        }
        return true
    }

}

private extension TranscriptionProvider {
    var configured: Bool {
        switch self {
        case .hosted: return CloudSession.read() != nil
        case .appleSpeech: return AppleSpeech.access == .ready
        case .onDevice: return true
        }
    }

    @MainActor func transcribeLocally(_ wav: URL, vocabulary: [Spelling]) async throws -> String {
        let hints = vocabulary.sorted { $0.updated > $1.updated }.map(\.spelling).filter { !$0.isEmpty }.prefix(20)
        switch self {
        case .appleSpeech: return try await AppleSpeech.transcribe(wav, hints: Array(hints))
        case .onDevice: return try await LocalWhistle.shared.transcribe(wav, keywords: hints.joined(separator: "\n"))
        default: throw URLError(.unsupportedURL)
        }
    }
}

// Bluetooth transfers persist the WAV first. Keep failed or interrupted uploads
// available for retry using the original recording ID and focus timestamp.
final class RingSpeech: ObservableObject {
    static let shared = RingSpeech()
    private let prefs = UserDefaults.standard
    private var resolvingRoutes = Set<String>()
    private(set) var transcribingID: String?
    @Published private(set) var isTranscribing = false
    private var uploadTime: UIBackgroundTaskIdentifier = .invalid
    private let keyboardStore = UserDefaults(suiteName: "group." + (Bundle.main.bundleIdentifier ?? "") + ".dictation")

    func needsNotebookRetry(_ item: Capture) -> Bool {
        item.fromRing && item.text.isEmpty && transcribingID != item.id &&
            (schedule.contains(item.id) || prefs.string(forKey: "voice.audioOutcome." + item.id) == "noSpeech")
    }

    func retryNotebook(_ item: Capture) {
        guard needsNotebookRetry(item), Notebook.shared.entries.contains(where: { $0.id == item.id && $0.text.isEmpty }) else { return }
        let id = item.id
        let scope = Notebook.shared.cloudScope ?? ""
        if let owner = prefs.string(forKey: "voice.recordingScope." + id), owner != scope { return }
        prefs.set(scope, forKey: "voice.recordingScope." + id)
        prefs.removeObject(forKey: "voice.audioOutcome." + id)
        prefs.set(["target": "saved"], forKey: "voice.captureRoute." + id)
        prefs.set(item.created.timeIntervalSince1970, forKey: "voice.audio." + id)
        schedule.remove(id)
        persistSchedule()
        drain()
    }

    private func keyboardIssue(_ message: String) {
        keyboardStore?.set(["message": message, "time": Date().timeIntervalSince1970], forKey: "voice.keyboardIssue")
    }

    private func endUploadTime() {
        guard uploadTime != .invalid else { return }
        UIApplication.shared.endBackgroundTask(uploadTime)
        uploadTime = .invalid
    }
    private var observer: NSObjectProtocol?
    private var retryWork: DispatchWorkItem?
    private var schedule = UserDefaults.standard.data(forKey: "voice.retrySchedule")
        .flatMap { try? JSONDecoder().decode(RecordingRetrySchedule.self, from: $0) } ?? RecordingRetrySchedule()
    private func persistSchedule() {
        if let data = try? JSONEncoder().encode(schedule) { prefs.set(data, forKey: "voice.retrySchedule") }
    }
    @Published private(set) var issue: String?
    @Published private(set) var isConfigured = TranscriptionProvider.selected.configured
    @Published var provider = TranscriptionProvider.selected {
        didSet {
            guard oldValue != provider else { return }
            prefs.set(provider.rawValue, forKey: "voice.provider")
            isConfigured = provider.configured
            issue = nil
            retryWork?.cancel()
            retryWork = nil
            schedule = RecordingRetrySchedule()
            persistSchedule()
            drain()
        }
    }

    init() {
        observer = NotificationCenter.default.addObserver(forName: Notification.Name("IndexVoiceAudioReady"),
                                                          object: nil, queue: .main) { [weak self] _ in self?.drain() }
    }

    @MainActor private func hosted(_ wav: URL, scope: String?, notebook: Bool = false, id: String = "", time: Double = 0) async throws -> String {
        guard let account = CloudSession.read(), account.scope == scope else { throw CloudIssue.noAccount }
        var request = URLRequest(url: account.origin.appendingPathComponent("v1/audio"), timeoutInterval: 120)
        request.httpMethod = "POST"
        request.setValue("Bearer " + account.token, forHTTPHeaderField: "Authorization")
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        request.setValue(notebook ? "notebook" : "text", forHTTPHeaderField: "X-Jotring-Destination")
        if notebook {
            request.setValue("respond-async", forHTTPHeaderField: "Prefer")
            request.setValue(id, forHTTPHeaderField: "X-Jotring-Recording")
            request.setValue(String(Int64(time * 1000)), forHTTPHeaderField: "X-Jotring-Recorded-At")
            request.setValue(CaptureCalendar.device, forHTTPHeaderField: "X-Cue-Calendar-Device")
            request.setValue(TimeZone.current.identifier, forHTTPHeaderField: "X-Jotring-Timezone")
        }
        let (data, response) = try await CloudTransport.shared.session.upload(for: request, fromFile: wav)
        guard CloudSession.read()?.generation == account.generation else { throw CancellationError() }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            struct Failure: Decodable { let error: String }
            let detail = try? JSONDecoder().decode(Failure.self, from: data)
            throw CloudIssue.http(status, detail?.error ?? "Hosted transcription returned HTTP \(status).")
        }
        struct Reply: Decodable { let text: String; let receipt: CaptureReceipt?; let analysis_queued: Bool? }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        let words = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { throw TranscriptionFailure.noSpeech }
        if reply.analysis_queued == true {
            JotringAccount.shared.trackCapture(id, account: account)
        } else if let receipt = reply.receipt {
            let cloud = JotringAccount.shared
            cloud.deliverCapture(receipt, account: account)
            try? await cloud.reloadChat()
        }
        return words
    }

    @MainActor func transcriptForReview(id: String) async throws -> String {
        let service = provider
        guard let path = try await IndexNoteAudio().recordingPath(id: id) else {
            throw CocoaError(.fileReadUnknown)
        }
        let wav = URL(fileURLWithPath: path)
        let rules = Vocabulary.rules(Notebook.shared.cloudScope)
        if service == .hosted { return try await hosted(wav, scope: Notebook.shared.cloudScope) }
        return Spelling.apply(rules, to: try await service.transcribeLocally(wav, vocabulary: rules))
    }

    func drain() {
        let pending = prefs.dictionaryRepresentation().keys.filter { $0.hasPrefix("voice.audio.") }
        var available: [String: TimeInterval] = [:]
        let now = Date().timeIntervalSince1970
        for slot in pending {
            let id = String(slot.dropFirst("voice.audio.".count))
            let ownerKey = "voice.recordingScope." + id
            if prefs.object(forKey: ownerKey) == nil { prefs.set(Notebook.shared.cloudScope ?? "", forKey: ownerKey) }
            let scope = prefs.string(forKey: ownerKey).flatMap { $0.isEmpty ? nil : $0 }
            let agent = prefs.string(forKey: "voice.agent." + id)
            let routeKey = "voice.captureRoute." + id
            let pressed = prefs.double(forKey: slot)
            if prefs.dictionary(forKey: routeKey) == nil {
                guard resolvingRoutes.insert(id).inserted else { continue }
                Task { @MainActor in
                    let route: [String: String]
                    if agent != nil { route = ["target": "agent"] }
                    else if prefs.object(forKey: "voice.hostedNotebook." + id) as? Bool == true { route = ["target": "saved"] }
                    else { route = await VoiceDispatch.shared.recordingRoute(at: pressed) }
                    if prefs.object(forKey: slot) != nil { prefs.set(route, forKey: routeKey) }
                    resolvingRoutes.remove(id)
                    drain()
                }
                continue
            }
            if agent?.hasPrefix("ask:") == true {
                available[id] = pressed
                continue
            }
            let route = prefs.dictionary(forKey: routeKey)?["target"] as? String
            let target: DictationTarget? = (route == "mac" || route == "page") ? .mac : (route == "phone" ? .iphone : nil)
            do {
                try Notebook.shared.notebook(for: scope, recording: id).saveRecording(id: id, pressedAt: pressed, target: target)
            } catch {
                Notebook.shared.issue = "Couldn’t save this recording. Reopen Cue to retry."
                // Keep this WAV for retry without stopping unrelated recordings.
                if schedule.ready(in: [id: pressed], now: now) != nil {
                    schedule.deferRecording(id, now: now)
                    persistSchedule()
                }
            }
            available[id] = pressed
        }
        guard !isTranscribing else { return }
        retryWork?.cancel()
        retryWork = nil
        let service = provider
        isConfigured = service.configured
        guard isConfigured else { return }
        guard let id = schedule.ready(in: available, now: now) else {
            if let next = schedule.nextRetry(for: available.keys) {
                let work = DispatchWorkItem { [weak self] in self?.drain() }
                retryWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + max(0, next - now), execute: work)
            }
            return
        }
        let slot = "voice.audio." + id
        let outcome = "voice.audioOutcome." + id
        let ownerKey = "voice.recordingScope." + id
        let scope = prefs.string(forKey: ownerKey).flatMap { $0.isEmpty ? nil : $0 }
        if prefs.object(forKey: outcome) != nil || prefs.object(forKey: "voice.out." + id) != nil || (try? Notebook.shared.notebook(for: scope, recording: id).finishedRecording(id)) == true {
            prefs.removeObject(forKey: ownerKey)
            prefs.removeObject(forKey: "voice.captureRoute." + id)
            prefs.removeObject(forKey: slot)
            schedule.remove(id)
            persistSchedule()
            DispatchQueue.main.async { self.drain() }
            return
        }
        transcribingID = id
        IndexAgent().reportRingStatus(stage: "transcribing", clip: id)
        isTranscribing = true
        keyboardStore?.removeObject(forKey: "voice.keyboardIssue")
        uploadTime = UIApplication.shared.beginBackgroundTask(withName: "Index ring dictation") { [weak self] in
            self?.endUploadTime()
        }
        Task { @MainActor in
            do {
                guard let path = try await IndexNoteAudio().recordingPath(id: id) else {
                    prefs.removeObject(forKey: "voice.captureRoute." + id)
                    prefs.set("missingFile", forKey: outcome)
                    prefs.removeObject(forKey: slot)
                    finishPreparation("transcription_failed")
                    return
                }
                guard provider == service else { finishPreparation(); return }
                let wav = URL(fileURLWithPath: path)
                do {
                    var notebook = false
                    let text: String
                    if service == .hosted {
                        notebook = prefs.dictionary(forKey: "voice.captureRoute." + id)?["target"] as? String == "saved" &&
                            !IndexAgent().addressedAt(pressed: Int64(prefs.double(forKey: slot) * 1000), scope: scope ?? "")
                        text = try await hosted(wav, scope: scope, notebook: notebook, id: id, time: prefs.double(forKey: slot))
                    } else { text = try await service.transcribeLocally(wav, vocabulary: Vocabulary.rules(scope)) }
                    guard provider == service else { finishPreparation(); return }
                    saveTranscript(text, id: id, slot: slot, hosted: service == .hosted, notebook: notebook)
                    finishPreparation("transcribed")
                } catch TranscriptionFailure.noSpeech {
                    guard provider == service else { finishPreparation(); return }
                    let wasPhoneDictation = prefs.dictionary(forKey: "voice.captureRoute." + id)?["target"] as? String == "phone"
                    prefs.removeObject(forKey: "voice.captureRoute." + id)
                    prefs.set("noSpeech", forKey: outcome)
                    prefs.removeObject(forKey: slot)
                    if wasPhoneDictation { keyboardIssue(TranscriptionFailure.noSpeech.message) }
                    finishPreparation("no_speech")
                }
            } catch {
                guard provider == service else { finishPreparation(); return }
                let failure = error as NSError
                let detail = failure.userInfo["WKJavaScriptExceptionMessage"] as? String ?? failure.localizedDescription
                NSLog("Ring transcription failed (%@, clip %@): %@", service.rawValue, String(id.suffix(8)), detail)
                issue = service == .hosted ? error.localizedDescription : "Recording saved. Transcription will retry automatically."
                schedule.deferRecording(id, now: Date().timeIntervalSince1970)
                persistSchedule()
                finishPreparation("transcription_failed")
            }
        }
    }

    private func saveTranscript(_ text: String, id: String, slot: String, hosted: Bool = false, notebook: Bool = false) {
        let time = prefs.double(forKey: slot)
        let agent = prefs.string(forKey: "voice.agent." + id)
        var row: [String: Any] = ["id": id, "text": text, "time": time, "target": agent == nil ? "auto" : "agent"]
        if let route = prefs.dictionary(forKey: "voice.captureRoute." + id) { row.merge(route) { _, new in new } }
        row["notebookCapture"] = row["target"] as? String == "saved"
        row["analyzeCapture"] = !hosted && prefs.bool(forKey: "voice.analyzeLocalCaptures")
        row["hosted"] = hosted
        row["agent"] = agent
        let key = "voice.recordingScope." + id
        let scope = prefs.string(forKey: key).flatMap { $0.isEmpty ? nil : $0 }
        row["text"] = hosted ? text : Spelling.apply(Vocabulary.rules(scope), to: text)
        if let words = row["text"] as? String,
           (row["target"] as? String == "saved" || agent?.hasPrefix("ask:") == true),
           let uuid = IndexAgent().addressedTarget(text: words, pressed: Int64(time * 1000), scope: scope ?? "") {
            row["target"] = "agent"
            row["namedAgent"] = uuid
            row.removeValue(forKey: "agent")
        } else if hosted && !notebook && row["notebookCapture"] as? Bool == true {
            row["analyzeCapture"] = true
        }
        row["scope"] = scope
        prefs.set(row, forKey: "voice.out." + id)
        prefs.removeObject(forKey: "voice.captureRoute." + id)
        prefs.removeObject(forKey: "voice.hostedNotebook." + id)
        prefs.removeObject(forKey: "voice.agent." + id)
        prefs.removeObject(forKey: key)
        prefs.removeObject(forKey: slot)
        prefs.removeObject(forKey: "voice.speechError." + id)
        issue = nil
        VoiceDispatch.shared.drain()
    }

    private func finishPreparation(_ outcome: String = "cancelled") {
        if let id = transcribingID { IndexAgent().reportRingStatus(stage: outcome, clip: id) }
        if let id = transcribingID, prefs.object(forKey: "voice.audio." + id) == nil {
            schedule.remove(id)
            persistSchedule()
        }
        transcribingID = nil
        isTranscribing = false
        endUploadTime()
        drain()
    }


}

struct VoicePanel: View {
    @State private var pendingDelivery = !DeliveryQueueSettings.rows.isEmpty
    @State private var queueOpen = false
    let reopenSetup: () -> Void
    @State private var showingDictationGuide = false
    @ObservedObject private var speech = RingSpeech.shared
    @ObservedObject private var mac = PairedMac.shared
    @ObservedObject private var dispatch = VoiceDispatch.shared
    var body: some View {
        Form {
            Section {
                NavigationLink(destination: JotringAccountView()) { row("person.crop.circle", "Account") }
                NavigationLink(destination: AlertSettings(includeReplies: true)) {
                    row("bell", "Replies & notifications")
                }
            }.listRowBackground(IndexStyle.surface)
            Section {
                NavigationLink(destination: TranscriptionSettings()) {
                    row("waveform", "Transcription", speech.isConfigured ? speech.provider.name : "Set up")
                }
                NavigationLink(destination: DictationHistoryView()) { row("clock.arrow.circlepath", "Recent dictations") }
                NavigationLink(destination: KeyboardSettings()) {
                    row("keyboard", "iPhone keyboard")
                }
            } header: { Text("Dictation").textCase(nil).font(.subheadline.weight(.medium)) }
            .listRowBackground(IndexStyle.surface)
            Section {
                NavigationLink(destination: PersonalAgentsView().navigationTitle("Agent accounts").navigationBarTitleDisplayMode(.inline)) { row("bubble.left.and.bubble.right", "Agent accounts") }
                CalendarPermissionControl()
                NavigationLink(destination: AgentSettings()) { row("paperplane", "Webhook") }
                NavigationLink(destination: MacConnectionView()) {
                    row("laptopcomputer", "Mac connection", mac.statusLabel)
                }
            } header: { Text("Connections").textCase(nil).font(.subheadline.weight(.medium)) }
            .listRowBackground(IndexStyle.surface)
            if pendingDelivery || dispatch.canRetry || queueOpen {
                Section {
                    NavigationLink(destination: DeliveryQueueSettings(), isActive: $queueOpen) {
                        row("tray", "Delivery queue", dispatch.canRetry ? "Needs attention" : nil)
                    }
                }.listRowBackground(IndexStyle.surface)
            }
            Section {
                Button("Universal dictation") { showingDictationGuide = true }
                Button("Ring setup guide", action: reopenSetup)
            }.listRowBackground(IndexStyle.surface)
        }.indexFormSurface().tint(IndexStyle.accent)
        .onAppear { pendingDelivery = !DeliveryQueueSettings.rows.isEmpty }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            let pending = !DeliveryQueueSettings.rows.isEmpty
            if pendingDelivery != pending { pendingDelivery = pending }
        }
        .sheet(isPresented: $showingDictationGuide) {
            DictationSetupGuide { showingDictationGuide = false }
        }
    }

    private func row(_ icon: String, _ title: String, _ detail: String? = nil) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).frame(width: 26).foregroundStyle(.secondary)
            Text(title)
            Spacer()
            if let detail { Text(detail).foregroundStyle(.secondary).font(.subheadline) }
        }.padding(.vertical, 6)
    }
}

struct TranscriptionSettings: View {
    @ObservedObject var speech = RingSpeech.shared
    @AppStorage("voice.analyzeLocalCaptures") private var analyzeLocalCaptures = false
    @ObservedObject private var cloud = JotringAccount.shared

    private func choice(_ provider: TranscriptionProvider) -> some View {
        let selected = speech.provider == provider
        return Button {
            if !selected { speech.provider = provider }
        } label: {
            HStack {
                Text(provider.name).foregroundStyle(IndexStyle.ink)
                Spacer()
                if selected {
                    Image(systemName: "checkmark").font(.body.weight(.semibold))
                        .foregroundStyle(IndexStyle.accent).accessibilityHidden(true)
                }
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    var body: some View {
        Form {
            Section {
                choice(.appleSpeech)
                choice(.onDevice)
                if speech.provider.isLocal && cloud.session != nil {
                    Toggle("Check notes on my server", isOn: $analyzeLocalCaptures)
                        .tint(IndexStyle.toggleOn)
                }
            } header: {
                Text("On this iPhone").textCase(nil).font(.subheadline.weight(.medium))
            } footer: {
                Text(speech.provider.isLocal && cloud.session != nil ? "Check synced text for reminders and list items. Audio stays on this iPhone." : "Audio stays on this iPhone.")
            }.listRowBackground(IndexStyle.surface)
            Section {
                choice(.hosted)
            } footer: {
                Text(cloud.session == nil ? "Sign in under Account to use cloud transcription." : "Your server receives audio and checks notes for reminders and list items.")
            }.listRowBackground(IndexStyle.surface)
            Section {
                NavigationLink("Personal vocabulary") { VocabularySettings() }
            }.listRowBackground(IndexStyle.surface)
            if speech.provider == .appleSpeech && !speech.isConfigured {
                let access = AppleSpeech.access
                Section {
                    Text(access.explanation)
                    if access == .needsPermission {
                        Button("Allow Speech Recognition") { AppleSpeech.requestPermission { speech.drain() } }
                    } else if access == .denied, let url = URL(string: UIApplication.openSettingsURLString) {
                        Link("Open iPhone Settings", destination: url)
                    }
                }
            }
            if let issue = speech.issue { Text(issue).font(.footnote) }
        }
        .indexFormSurface().navigationTitle("Transcription")
        .onChange(of: speech.provider) { provider in
            if provider == .appleSpeech { AppleSpeech.requestPermission { speech.drain() } }
        }
    }
}

struct KeyboardSettings: View {
    @State private var practicing = false
    @AppStorage("voice.keyPreviews", store: UserDefaults(suiteName: "group." + (Bundle.main.bundleIdentifier ?? "") + ".dictation"))
    private var previews = true

    var body: some View {
        Form {
            Section {
                Toggle("Preview keys as I type", isOn: $previews)
                    .tint(IndexStyle.toggleOn)
            }
            Section {
                NavigationLink(isActive: $practicing) {
                    PhoneDictationPractice { practicing = false }
                } label: { Label("Set up and try dictation", systemImage: "keyboard") }
            }
        }.indexFormSurface().navigationTitle("iPhone keyboard")
    }
}

private struct DictationHistoryView: View {
    @ObservedObject private var notebook = Notebook.shared
    @State private var selected: Capture?

    var body: some View {
        List {
            if notebook.dictations.isEmpty {
                Text("No recent dictations")
                    .foregroundStyle(.secondary)
            }
            ForEach(notebook.dictations) { item in
                Button { selected = item } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.text.isEmpty ? "Audio recording" : item.text).lineLimit(3)
                        Text("\(item.dictationTarget == .mac ? "Mac" : "iPhone") · \(item.created.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
                .contextMenu {
                    if !item.text.isEmpty {
                        Button { UIPasteboard.general.string = item.text } label: { Label("Copy text", systemImage: "doc.on.doc") }
                    }
                }
            }
        }.indexFormSurface().navigationTitle("Recent dictations")
        .sheet(item: $selected) { NotebookEditor($0, notebook: notebook, isNew: false) }
    }
}

private struct DeliveryQueueSettings: View {
    @ObservedObject private var dispatch = VoiceDispatch.shared
    @State private var discarded: String?
    @State private var pending: [(id: String, text: String)] = []

    fileprivate static var rows: [(id: String, text: String)] {
        UserDefaults.standard.dictionaryRepresentation().compactMap { key, value in
            guard key.hasPrefix("voice.out."), let row = value as? [String: Any], let text = row["text"] as? String else { return nil }
            return (key, text)
        }.sorted { $0.id < $1.id }
    }

    var body: some View {
        Form {
            Section("Pending dictations") {
                if pending.isEmpty {
                    Label("No dictations waiting", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                }
                ForEach(pending, id: \.id) { item in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(item.text).textSelection(.enabled)
                        Button("Discard", role: .destructive) { discarded = item.id }
                    }.padding(.vertical, 4)
                }
            }
            if !dispatch.status.isEmpty {
                Section("Last delivery") {
                    Text(dispatch.status)
                    if dispatch.canRetry { Button("Retry delivery") { dispatch.retry() } }
                }
            }
        }.indexFormSurface().navigationTitle("Delivery queue")
        .onAppear { pending = Self.rows }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            let updated = Self.rows
            if !pending.elementsEqual(updated, by: { $0.id == $1.id && $0.text == $1.text }) { pending = updated }
        }
        .confirmationDialog("Discard this pending delivery?", isPresented: Binding(
            get: { discarded != nil }, set: { if !$0 { discarded = nil } })) {
            Button("Discard", role: .destructive) {
                if let discarded { UserDefaults.standard.removeObject(forKey: discarded); pending = Self.rows; dispatch.drain() }
            }
        }
    }
}

private struct PersonalAgentsView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController { IndexAgent().accountsController(scope: CloudSession.read()?.scope ?? "") }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}

struct AgentSettings: View {
    @State private var address = ""
    @State private var savedAddress = ""
    @State private var token = ""
    @State private var editing = true
    @State private var busy = false
    @State private var loaded = false
    @State private var confirmingRemoval = false
    @State private var liveStatus = false
    @State private var issue: String?
    @FocusState private var field: Field?
    private enum Field { case url, token }

    var body: some View {
        Form {
            if loaded {
                Section {
                    if editing {
                        TextField("https://example.com/hook", text: $address)
                            .keyboardType(.URL).textInputAutocapitalization(.never).disableAutocorrection(true)
                            .accessibilityLabel("Webhook URL").focused($field, equals: .url)
                            .submitLabel(.next).onSubmit { field = .token }
                    } else {
                        Label(URLComponents(string: savedAddress)?.host ?? "Saved webhook", systemImage: "link")
                    }
                } header: { Text("Destination") } footer: {
                    Text("Your endpoint receives the transcript in the JSON field “text”.")
                }.listRowBackground(IndexStyle.surface)
                if editing {
                    Section {
                        SecureField("Bearer token (optional)", text: $token)
                            .textInputAutocapitalization(.never).disableAutocorrection(true)
                            .focused($field, equals: .token).submitLabel(.done).onSubmit { field = nil }
                    } header: { Text("Authentication") } footer: {
                        if !savedAddress.isEmpty && savedAddress == address {
                            Text("Leave blank to keep the saved token.")
                        }
                    }.listRowBackground(IndexStyle.surface)
                }
                if !editing && IndexAgent().supportsLiveStatus(endpoint: savedAddress) {
                    Section {
                        Toggle("Live ring status", isOn: Binding(get: { liveStatus }, set: setLiveStatus))
                            .tint(.green)
                    } footer: {
                        Text("Send clicks and recording stages for all ring activity. Each update is a separate request and can trigger an automation.")
                    }.listRowBackground(IndexStyle.surface)
                }
                if !savedAddress.isEmpty {
                    Section {
                        Button("Remove webhook", role: .destructive) { confirmingRemoval = true }
                    }.listRowBackground(IndexStyle.surface)
                }
            }
            if let issue {
                Section {
                    Text(issue).foregroundStyle(.red)
                    if !loaded { Button("Retry") { Task { await load() } } }
                }
            }
        }
        .overlay {
            if !loaded && issue == nil { ProgressView("Loading webhook…") }
        }
        .disabled(busy).indexFormSurface().tint(IndexStyle.accent)
        .navigationTitle("Webhook").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if loaded {
                    Button(editing ? "Save" : "Edit") {
                        if editing { update() } else { editing = true }
                    }.disabled(busy || (editing && address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
        }
        .confirmationDialog("Remove this webhook?", isPresented: $confirmingRemoval) {
            Button("Remove webhook", role: .destructive) { update(remove: true) }
        }
        .task { if !loaded { await load() } }
    }

    @MainActor private func load() async {
        busy = true
        defer { busy = false }
        do {
            let service = IndexAgent()
            savedAddress = try await service.storedEndpoint()
            liveStatus = (try await service.liveStatusEnabled()).boolValue
            address = savedAddress
            editing = (try await service.title()).isEmpty
            loaded = true
            issue = nil
        } catch { issue = "Couldn’t load the webhook." }
    }

    private func setLiveStatus(_ enabled: Bool) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await IndexAgent().setLiveStatus(enabled: enabled)
                liveStatus = enabled
                issue = nil
            } catch { issue = "Couldn’t update live ring status." }
        }
    }

    private func update(remove: Bool = false) {
        guard !busy else { return }
        field = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                if remove {
                    try await IndexAgent().removeWebhook()
                    address = ""
                } else {
                    try await IndexAgent().saveWebhook(endpoint: address, token: token)
                    address = address.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                savedAddress = address
                liveStatus = (try await IndexAgent().liveStatusEnabled()).boolValue
                editing = remove
                token = ""
                issue = nil
            } catch {
                issue = remove ? "Couldn’t remove the webhook." : "Couldn’t save. Check the HTTPS URL and bearer token."
            }
        }
    }
}

private struct VocabularySettings: View {
    @ObservedObject private var notebook = Notebook.shared
    @State private var rules: [Spelling] = []
    private func reload() {
        rules = Vocabulary.rules(notebook.cloudScope).filter { !$0.spelling.isEmpty }.sorted { $0.heard < $1.heard }
    }
    var body: some View {
        List {
            if rules.isEmpty {
                Text("Correct a word in a note and select Remember.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(rules, id: \.heard) { item in
                    VStack(alignment: .leading) { Text(item.spelling); Text(item.heard).foregroundStyle(.secondary) }
                }.onDelete { offsets in
                    for index in offsets {
                        Vocabulary.remember(Spelling(heard: rules[index].heard, spelling: "", updated: 0), scope: notebook.cloudScope)
                    }
                    reload()
                    Task { await JotringAccount.shared.refresh() }
                }
            }
        }.navigationTitle("Personal vocabulary").onAppear(perform: reload)
        .onChange(of: notebook.cloudScope) { _ in reload() }
    }
}


struct CalendarPermissionControl: View {
    var actionTitle = "Add to Calendar"
    var continueSetup: (() -> Void)? = nil
    var addEvent: (() -> Void)? = nil
    @Environment(\.scenePhase) private var phase
    @State private var access = CaptureCalendar.access
    @State private var requesting = false
    @State private var error: String?

    private var status: String {
        switch access {
        case .enabled: return "Connected"
        case .restricted: return "Restricted"
        default: return "Off"
        }
    }

    @ViewBuilder var body: some View {
        Group {
            if let addEvent {
                switch access {
                case .enabled: Button(actionTitle, action: addEvent)
                case .restricted: Text("Calendar access is restricted on this iPhone.").font(.footnote)
                default: Button("Enable Calendar", action: manage).disabled(requesting)
                }
            } else if let next = continueSetup {
                if access == .available {
                    Button("Connect Calendar", action: manage).buttonStyle(CuePrimaryActionStyle())
                        .frame(maxWidth: 330).disabled(requesting)
                    Button("Not now", action: next).frame(minHeight: 44)
                } else {
                    Text(access == .enabled ? "Calendar connected" : "Calendar access is off")
                        .foregroundStyle(.secondary)
                    Button("Continue", action: next).buttonStyle(CuePrimaryActionStyle()).frame(maxWidth: 330)
                }
            } else {
                Button(action: manage) {
                    HStack {
                        Label("Calendar", systemImage: "calendar")
                        Spacer()
                        Text(status).font(.subheadline).foregroundStyle(.secondary)
                    }.padding(.vertical, 6).contentShape(Rectangle())
                }.disabled(requesting || access == .restricted)
            }
            if let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
        }
        .onAppear { access = CaptureCalendar.access }
        .onChange(of: phase) { if $0 == .active { access = CaptureCalendar.access } }
    }

    private func manage() {
        if CaptureCalendar.access == .available {
            requesting = true
            Task { @MainActor in
                defer { requesting = false }
                do { try await CaptureCalendar.requestAccess(); error = nil }
                catch { self.error = error.localizedDescription }
                access = CaptureCalendar.access
                if access == .enabled { continueSetup?() }
            }
        } else if CaptureCalendar.access != .restricted, let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }
}
