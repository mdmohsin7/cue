import SwiftUI
import Network
import CryptoKit
import ComposeApp

// The containing app owns the ring connection. Only phone-targeted text crosses into the keyboard.
final class VoiceDispatch: ObservableObject {
    static let shared = VoiceDispatch()
    private let prefs = UserDefaults.standard
    private var inFlight = false
    private var unconfirmed = Set<String>()
    private var sendingToAgent = Set<String>()
    private var observer: NSObjectProtocol?
    @Published var status = ""
    @Published private(set) var lastMacReceipt: Utterance?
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
            guard var row = value as? [String: Any], row["target"] as? String == "mac" else { continue }
            row["target"] = "saved"
            row.removeValue(forKey: "field")
            prefs.set(row, forKey: slot)
        }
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
                Notebook.shared.issue = "A transcript is waiting to be saved. Reopen Jotring to retry."
            }
        }
        for (slot, _, route) in rows where route == "saved" {
            let record = prefs.dictionary(forKey: slot)
            if record?["hosted"] as? Bool == true && record?["archived"] as? Bool == true { prefs.removeObject(forKey: slot) }
        }
        for (slot, note, route) in rows where route == "agent" {
            guard sendingToAgent.insert(slot).inserted else { continue }
            let generation = prefs.dictionary(forKey: slot)?["agent"] as? String
            Task { @MainActor in
                if let generation, generation.hasPrefix("ask:") {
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
                            if note.text.localizedCaseInsensitiveContains("remind"), UIApplication.shared.applicationState == .active { _ = await ChatAlerts.shared.requestPermission() }
                            let answer = try await cloud.ask(note.text, id: id)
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
                    self.status = "Webhook settings changed. Review this note before sending."
                }
                self.prefs.removeObject(forKey: slot)
                self.sendingToAgent.remove(slot)
                self.drain()
            }
        }
        guard !inFlight, let (slot, original, route) = rows.first(where: { $0.2 != "saved" && $0.2 != "agent" && !unconfirmed.contains($0.0) }) else { return }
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
                    Notebook.shared.issue = "Your recording is waiting to sync. Reopen Jotring to retry."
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
        if route == "phone" { saveForPhone(nil); return }
        let age = Date().timeIntervalSince1970 - note.time
        if age < 0 || age > FocusHistory.maxAge { saveForPhone(nil, notebookConfirmed: age >= 0); return }
        guard let credential = PairedMac.shared.credential else { saveForPhone(phone?.token, checkKeyboard: true, notebookConfirmed: true); return }
        func exchange(_ data: Data, completion: @escaping (Data?) -> Void) {
            inFlight = true
            PairedMac.shared.send(data, credential: credential) { reply in
                self.inFlight = false
                guard PairedMac.shared.credential == credential else { saveForPhone(nil); return }
                completion(reply)
            }
        }
        func deliver(_ field: UUID?) {
            note.field = field
            guard let data = try? JSONEncoder().encode(note) else { saveForPhone(nil); return }
            exchange(data) { reply in
                if reply == Data(("received:" + note.id).utf8) {
                    self.prefs.removeObject(forKey: slot); self.lastMacReceipt = note; self.status = "Received by Mac"; self.drain()
                } else if reply == Data(("deferred:" + note.id).utf8) { saveForPhone(nil) }
                else { self.unconfirmed.insert(slot); self.status = "Mac delivery unconfirmed. Retry when connected."; self.drain() }
            }
        }
        if route == "mac" {
            deliver((prefs.dictionary(forKey: slot)?["field"] as? String).flatMap(UUID.init(uuidString:)))
            return
        }
        let probe = FocusProbe(nonce: UUID(), pressedAt: note.time)
        guard let data = try? JSONEncoder().encode(probe) else { saveForPhone(phone?.token, checkKeyboard: true); return }
        exchange(data) { data in
            let reply = data.flatMap { try? JSONDecoder().decode(FocusReply.self, from: $0) }
            guard reply?.nonce == probe.nonce, let mac = reply?.focus, macWins(phone: phone, mac: mac) else {
                saveForPhone(phone?.token, checkKeyboard: true, notebookConfirmed: data == nil || (reply?.nonce == probe.nonce && reply?.focus == nil)); return
            }
            var row = self.prefs.dictionary(forKey: slot) ?? [:]
            row["target"] = "mac"; row["field"] = mac.token.uuidString
            self.prefs.set(row, forKey: slot)
            deliver(mac.token)
        }
    }
    @MainActor func hostedNotebook(at time: Double) async -> Bool {
        let now = Date().timeIntervalSince1970
        if time <= 0 || time > now { return false }
        if now - time > FocusHistory.maxAge { return true }
        let phone = keyboardStore?.data(forKey: "voice.keyboardFocus.v1")
            .flatMap { try? JSONDecoder().decode(FocusHistory.self, from: $0) }?
            .atPress(time, now: now, activeKeyboard: true)
        if phone != nil { return false }
        guard let credential = PairedMac.shared.credential else { return true }
        let probe = FocusProbe(nonce: UUID(), pressedAt: time)
        guard let bytes = try? JSONEncoder().encode(probe) else { return false }
        let data: Data? = await withCheckedContinuation { continuation in
            PairedMac.shared.send(bytes, credential: credential) { continuation.resume(returning: $0) }
        }
        guard let data else { return true }
        guard let reply = try? JSONDecoder().decode(FocusReply.self, from: data), reply.nonce == probe.nonce else { return false }
        return reply.focus == nil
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

    @MainActor func transcribeLocally(_ wav: URL) async throws -> String {
        switch self {
        case .appleSpeech: return try await AppleSpeech.transcribe(wav)
        case .onDevice: return try await LocalWhistle.shared.transcribe(wav)
        default: throw URLError(.unsupportedURL)
        }
    }
}

// Bluetooth transfers persist the WAV first. Keep failed or interrupted uploads
// available for retry using the original recording ID and focus timestamp.
final class RingSpeech: ObservableObject {
    static let shared = RingSpeech()
    private let prefs = UserDefaults.standard
    private(set) var transcribingID: String?
    @Published private(set) var isTranscribing = false
    private var uploadTime: UIBackgroundTaskIdentifier = .invalid
    private let keyboardStore = UserDefaults(suiteName: "group." + (Bundle.main.bundleIdentifier ?? "") + ".dictation")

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
    private var retryDelay: TimeInterval = 5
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
            retryDelay = 5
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
            request.setValue(id, forHTTPHeaderField: "X-Jotring-Recording")
            request.setValue(String(Int64(time * 1000)), forHTTPHeaderField: "X-Jotring-Recorded-At")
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
        struct Reply: Decodable { let text: String; let receipt: CaptureReceipt? }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        if let receipt = reply.receipt {
            let cloud = JotringAccount.shared
            cloud.presentRingAnswer(RecallDisplay(turnID: receipt.id, question: receipt.question,
                result: RecallAnswer(answer: receipt.answer, sources: [], mode: "model")), showChat: false)
            try? await cloud.reloadChat()
        }
        guard !reply.text.isEmpty else { throw TranscriptionFailure.noSpeech }
        return reply.text
    }

    @MainActor func transcriptForReview(id: String) async throws -> String {
        let service = provider
        guard let path = try await IndexNoteAudio().recordingPath(id: id) else {
            throw CocoaError(.fileReadUnknown)
        }
        let wav = URL(fileURLWithPath: path)
        let rules = Vocabulary.rules(Notebook.shared.cloudScope)
        if service == .hosted { return try await hosted(wav, scope: Notebook.shared.cloudScope) }
        return Spelling.apply(rules, to: try await service.transcribeLocally(wav))
    }

    private func retryLater() {
        guard retryWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.retryWork = nil
            self?.drain()
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay, execute: work)
        retryDelay = min(300, retryDelay * 2)
    }

    func drain() {
        let pending = prefs.dictionaryRepresentation().keys.filter { $0.hasPrefix("voice.audio.") }
        for slot in pending {
            let id = String(slot.dropFirst("voice.audio.".count))
            let ownerKey = "voice.recordingScope." + id
            if prefs.object(forKey: ownerKey) == nil { prefs.set(Notebook.shared.cloudScope ?? "", forKey: ownerKey) }
            let scope = prefs.string(forKey: ownerKey).flatMap { $0.isEmpty ? nil : $0 }
            if prefs.string(forKey: "voice.agent." + id)?.hasPrefix("ask:") == true { continue }
            do { try Notebook.shared.notebook(for: scope, recording: id).saveRecording(id: id, pressedAt: prefs.double(forKey: slot)) }
            catch {
                Notebook.shared.issue = "Couldn’t save the recording to Notebook. Reopen Jotring to retry."
                return
            }
        }
        guard !isTranscribing, retryWork == nil else { return }
        let service = provider
        isConfigured = service.configured
        guard isConfigured else { return }
        guard let slot = pending.min(by: { prefs.double(forKey: $0) < prefs.double(forKey: $1) }) else { return }
        let id = String(slot.dropFirst("voice.audio.".count))
        let outcome = "voice.audioOutcome." + id
        let ownerKey = "voice.recordingScope." + id
        let scope = prefs.string(forKey: ownerKey).flatMap { $0.isEmpty ? nil : $0 }
        if prefs.object(forKey: outcome) != nil || prefs.object(forKey: "voice.out." + id) != nil || (try? Notebook.shared.notebook(for: scope, recording: id).finishedRecording(id)) == true {
            prefs.removeObject(forKey: ownerKey)
            prefs.removeObject(forKey: slot)
            DispatchQueue.main.async { self.drain() }
            return
        }
        transcribingID = id
        isTranscribing = true
        keyboardStore?.removeObject(forKey: "voice.keyboardIssue")
        uploadTime = UIApplication.shared.beginBackgroundTask(withName: "Index ring dictation") { [weak self] in
            self?.endUploadTime()
        }
        Task { @MainActor in
            do {
                guard let path = try await IndexNoteAudio().recordingPath(id: id) else {
                    prefs.set("missingFile", forKey: outcome)
                    prefs.removeObject(forKey: slot)
                    finishPreparation()
                    return
                }
                guard provider == service else { finishPreparation(); return }
                let wav = URL(fileURLWithPath: path)
                do {
                    var notebook = false
                    let text: String
                    if service == .hosted {
                        let routeKey = "voice.hostedNotebook." + id
                        if let pinned = prefs.object(forKey: routeKey) as? Bool { notebook = pinned }
                        else {
                            if prefs.string(forKey: "voice.agent." + id) == nil {
                                notebook = await VoiceDispatch.shared.hostedNotebook(at: prefs.double(forKey: slot))
                            }
                            prefs.set(notebook, forKey: routeKey)
                        }
                        text = try await hosted(wav, scope: scope, notebook: notebook, id: id, time: prefs.double(forKey: slot))
                    } else { text = try await service.transcribeLocally(wav) }
                    guard provider == service else { finishPreparation(); return }
                    saveTranscript(text, id: id, slot: slot, hosted: service == .hosted, notebook: notebook)
                } catch TranscriptionFailure.noSpeech {
                    guard provider == service else { finishPreparation(); return }
                    prefs.set("noSpeech", forKey: outcome)
                    prefs.removeObject(forKey: slot)
                    keyboardIssue(TranscriptionFailure.noSpeech.message)
                }
                finishPreparation()
            } catch {
                guard provider == service else { finishPreparation(); return }
                NSLog("Ring transcription failed (%@): %@", service.rawValue, error.localizedDescription)
                issue = service == .hosted ? error.localizedDescription : "Recording saved. Transcription will retry automatically."
                retryLater()
                finishPreparation()
            }
        }
    }

    private func saveTranscript(_ text: String, id: String, slot: String, hosted: Bool = false, notebook: Bool = false) {
        let time = prefs.double(forKey: slot)
        let agent = prefs.string(forKey: "voice.agent." + id)
        var row: [String: Any] = ["id": id, "text": text, "time": time, "target": agent == nil ? "auto" : "agent"]
        if notebook { row["target"] = "saved" }
        row["analyzeCapture"] = !hosted && prefs.bool(forKey: "voice.analyzeLocalCaptures")
        row["hosted"] = hosted
        row["agent"] = agent
        let key = "voice.recordingScope." + id
        let scope = prefs.string(forKey: key).flatMap { $0.isEmpty ? nil : $0 }
        row["text"] = hosted ? text : Spelling.apply(Vocabulary.rules(scope), to: text)
        row["scope"] = scope
        prefs.set(row, forKey: "voice.out." + id)
        prefs.removeObject(forKey: "voice.hostedNotebook." + id)
        prefs.removeObject(forKey: "voice.agent." + id)
        prefs.removeObject(forKey: key)
        prefs.removeObject(forKey: slot)
        prefs.removeObject(forKey: "voice.speechError." + id)
        issue = nil
        retryDelay = 5
        VoiceDispatch.shared.drain()
    }

    private func finishPreparation() {
        transcribingID = nil
        isTranscribing = false
        endUploadTime()
        drain()
    }


}

struct VoicePanel: View {
    let reopenSetup: () -> Void
    @State private var showingRing = false
    @State private var showingDictationGuide = false
    @ObservedObject private var speech = RingSpeech.shared
    @ObservedObject private var mac = PairedMac.shared
    @ObservedObject private var dispatch = VoiceDispatch.shared
    var body: some View {
        Form {
            Section {
                NavigationLink(destination: TranscriptionSettings()) {
                    row("waveform", "Transcription", speech.isConfigured ? speech.provider.name : "Set up")
                }
                NavigationLink(destination: KeyboardSettings()) {
                    row("keyboard", "iPhone keyboard")
                }
            } header: { Text("Dictation").textCase(nil).font(.subheadline.weight(.medium)) }
            .listRowBackground(IndexStyle.surface)
            Section {
                Button { showingRing = true } label: {
                    row("circle.circle", "Your ring", "Index 01")
                        .foregroundStyle(IndexStyle.ink)
                }
                NavigationLink(destination: JotringAccountView()) { row("person.crop.circle", "Account") }
                NavigationLink(destination: AgentSettings()) { row("paperplane", "Webhook") }
                NavigationLink(destination: Form { PairMacSection() }.indexFormSurface().navigationTitle("Mac connection")) {
                    row("laptopcomputer", "Mac connection", mac.statusLabel)
                }
            } header: { Text("Connections").textCase(nil).font(.subheadline.weight(.medium)) }
            .listRowBackground(IndexStyle.surface)
            Section {
                NavigationLink(destination: SpokenRepliesSettings()) { row("headphones", "Spoken replies") }
                NavigationLink(destination: AlertSettings()) { row("bell", "Notifications") }
                NavigationLink(destination: DeliveryQueueSettings()) {
                    row("tray", "Delivery queue", dispatch.canRetry ? "Needs attention" : nil)
                }
            } header: { Text("Delivery").textCase(nil).font(.subheadline.weight(.medium)) }
            .listRowBackground(IndexStyle.surface)
            Section {
                Button("Universal dictation") { showingDictationGuide = true }
                Button("Ring setup guide", action: reopenSetup)
            }.listRowBackground(IndexStyle.surface)
        }.indexFormSurface().tint(IndexStyle.accent)
        .sheet(isPresented: $showingRing) { RingDetailsScreen() }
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
                    Toggle("Find reminders on my server", isOn: $analyzeLocalCaptures)
                }
            } header: {
                Text("On this iPhone").textCase(nil).font(.subheadline.weight(.medium))
            } footer: {
                Text(analyzeLocalCaptures && speech.provider.isLocal && cloud.session != nil ? "Audio stays on this iPhone. Your server checks synced ring notes for reminders and list items." : "Audio stays on this iPhone.")
            }.listRowBackground(IndexStyle.surface)
            Section {
                choice(.hosted)
            } footer: {
                Text(cloud.session == nil ? "Sign in under Account to use your server for transcription and reminders." : "Your server transcribes the audio and finds reminders in notebook recordings.")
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
    @AppStorage("voice.keyPreviews", store: UserDefaults(suiteName: "group." + (Bundle.main.bundleIdentifier ?? "") + ".dictation"))
    private var previews = true

    var body: some View {
        Form {
            Section { Toggle("Character previews", isOn: $previews) } footer: {
                Text("Show the letter above your finger as you type.")
            }
            Section("Keyboard setup") {
                Text("In iPhone Settings, open General → Keyboard → Keyboards and add Jotring.")
                Text("Enable Allow Full Access so the keyboard can receive transcripts from the ring.")
                Text("In a text field, hold the globe and choose Jotring.")
            }
        }.indexFormSurface().navigationTitle("iPhone keyboard")
    }
}

private struct DeliveryQueueSettings: View {
    @ObservedObject private var dispatch = VoiceDispatch.shared
    @State private var discarded: String?
    @State private var pending: [(id: String, text: String)] = []

    private var rows: [(id: String, text: String)] {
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
        .onAppear { pending = rows }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            let updated = rows
            if !pending.elementsEqual(updated, by: { $0.id == $1.id && $0.text == $1.text }) { pending = updated }
        }
        .confirmationDialog("Discard this pending delivery?", isPresented: Binding(
            get: { discarded != nil }, set: { if !$0 { discarded = nil } })) {
            Button("Discard", role: .destructive) {
                if let discarded { UserDefaults.standard.removeObject(forKey: discarded); pending = rows; dispatch.drain() }
            }
        }
    }
}

struct AgentSettings: View {
    @State private var address = ""
    @State private var savedAddress = ""
    @State private var token = ""
    @State private var editing = true
    @State private var busy = false
    @State private var loaded = false
    @State private var confirmingRemoval = false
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
                    Text("Send a note or use the ring’s click-then-hold shortcut. Your endpoint receives the transcript in the JSON field “text”.")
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
                if !savedAddress.isEmpty {
                    Section {
                        Button("Remove webhook", role: .destructive) { confirmingRemoval = true }
                    }.listRowBackground(IndexStyle.surface)
                }
            } else if issue == nil { ProgressView() }
            if let issue {
                Section {
                    Text(issue).foregroundStyle(.red)
                    if !loaded { Button("Retry") { Task { await load() } } }
                }
            }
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
            address = savedAddress
            editing = (try await service.title()).isEmpty
            loaded = true
            issue = nil
        } catch { issue = "Couldn’t load the webhook." }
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
                Text("Edit a transcribed note and turn on Remember before saving a spelling.")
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
