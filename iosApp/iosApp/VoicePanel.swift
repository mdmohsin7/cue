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
                try Notebook.shared.notebook(for: scope).capture(note)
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
        for (slot, note, route) in rows where route == "agent" {
            guard sendingToAgent.insert(slot).inserted else { continue }
            let generation = prefs.dictionary(forKey: slot)?["agent"] as? String
            Task { @MainActor in
                if let generation, generation.hasPrefix("ask:") {
                    let cloud = JotringAccount.shared
                    if let session = cloud.session, session.syncing, generation == "ask:" + session.generation {
                        do {
                            let answer = try await cloud.ask(note.text)
                            guard cloud.session?.generation == session.generation else { throw CancellationError() }
                            let shown = await self.previewRecall(answer, for: note, generation: session.generation)
                            if !shown, cloud.session?.generation == session.generation { cloud.presentRingAnswer(answer) }
                            self.status = shown ? "Recall preview on Mac" : "Recall answer on iPhone"
                        } catch is CancellationError {} catch {
                            if cloud.session?.generation == session.generation { cloud.reportRingIssue(error.localizedDescription) }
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
        func saveForPhone(_ field: UUID?, checkKeyboard: Bool = false) {
            note.matchKeyboardFocus = checkKeyboard && field == nil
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
        if age < 0 || age > FocusHistory.maxAge { saveForPhone(nil); return }
        guard let credential = PairedMac.shared.credential else { saveForPhone(phone?.token, checkKeyboard: true); return }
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
                saveForPhone(phone?.token, checkKeyboard: true); return
            }
            var row = self.prefs.dictionary(forKey: slot) ?? [:]
            row["target"] = "mac"; row["field"] = mac.token.uuidString
            self.prefs.set(row, forKey: slot)
            deliver(mac.token)
        }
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
        case .appleSpeech: return AppleSpeech.access == .ready
        case .onDevice: return true
        case .deepgram, .assemblyai: return DeepgramKey.read(self) != nil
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
    private let session = URLSession(configuration: .ephemeral)
    private(set) var transcribingID: String?
    @Published private(set) var isTranscribing = false
    private var task: URLSessionUploadTask?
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
            task?.cancel()
            drain()
        }
    }

    init() {
        observer = NotificationCenter.default.addObserver(forName: Notification.Name("IndexVoiceAudioReady"),
                                                          object: nil, queue: .main) { [weak self] _ in self?.drain() }
    }

    @MainActor func transcriptForReview(id: String) async throws -> String {
        let service = provider
        guard let path = try await IndexNoteAudio().recordingPath(id: id) else {
            throw CocoaError(.fileReadUnknown)
        }
        let wav = URL(fileURLWithPath: path)
        if service.isLocal { return try await service.transcribeLocally(wav) }
        guard let key = DeepgramKey.read(service) else { throw CocoaError(.fileReadNoPermission) }
        let (request, body) = try service.upload(key: key, wav: wav)
        defer { if body != wav { try? FileManager.default.removeItem(at: body) } }
        let (data, response) = try await session.upload(for: request, fromFile: body)
        return try service.transcript(data: data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    func useCloudProvider(_ service: TranscriptionProvider, newKey: String?) throws {
        guard !service.isLocal else { throw CocoaError(.featureUnsupported) }
        if let newKey {
            let key = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !key.contains(where: { $0.isWhitespace }),
                  DeepgramKey.save(key, provider: service) else { throw CocoaError(.fileWriteUnknown) }
        } else if DeepgramKey.read(service) == nil {
            throw CocoaError(.fileReadNoPermission)
        }
        if provider != service {
            provider = service
        } else {
            isConfigured = true
            issue = nil
            retryWork?.cancel()
            retryWork = nil
            retryDelay = 5
            drain()
        }
    }

    func removeKey(for service: TranscriptionProvider) throws {
        guard !service.isLocal, DeepgramKey.remove(service) else { throw CocoaError(.fileWriteUnknown) }
        guard service == provider else { return }
        isConfigured = false
        retryWork?.cancel()
        retryWork = nil
        task?.cancel()
        issue = nil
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
            do { try Notebook.shared.notebook(for: scope).saveRecording(id: id, pressedAt: prefs.double(forKey: slot)) }
            catch {
                Notebook.shared.issue = "Couldn’t save the recording to Notebook. Reopen Jotring to retry."
                return
            }
        }
        guard !isTranscribing, task == nil, retryWork == nil else { return }
        let service = provider
        let key = service.isLocal ? nil : DeepgramKey.read(service)
        isConfigured = service.isLocal ? service.configured : key != nil
        guard isConfigured else { return }
        guard let slot = pending.min(by: { prefs.double(forKey: $0) < prefs.double(forKey: $1) }) else { return }
        let id = String(slot.dropFirst("voice.audio.".count))
        let outcome = "voice.audioOutcome." + id
        let ownerKey = "voice.recordingScope." + id
        let scope = prefs.string(forKey: ownerKey).flatMap { $0.isEmpty ? nil : $0 }
        if prefs.object(forKey: outcome) != nil || prefs.object(forKey: "voice.out." + id) != nil || (try? Notebook.shared.notebook(for: scope).finishedRecording(id)) == true {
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
                guard provider == service, service.isLocal || DeepgramKey.read(service) == key else { finishPreparation(); return }
                let wav = URL(fileURLWithPath: path)
                if service.isLocal {
                    do {
                        let text = try await service.transcribeLocally(wav)
                        guard provider == service else { finishPreparation(); return }
                        saveTranscript(text, id: id, slot: slot)
                    } catch Deepgram.Failure.noSpeech {
                        guard provider == service else { finishPreparation(); return }
                        prefs.set("noSpeech", forKey: outcome)
                        prefs.removeObject(forKey: slot)
                        keyboardIssue(Deepgram.Failure.noSpeech.message)
                    }
                    finishPreparation()
                } else if let key {
                    try upload(wav, key: key, id: id, slot: slot, outcome: outcome)
                }
            } catch {
                guard provider == service else { finishPreparation(); return }
                NSLog("Ring transcription failed (%@): %@", service.rawValue, error.localizedDescription)
                issue = "Recording saved. Transcription will retry automatically."
                retryLater()
                finishPreparation()
            }
        }
    }

    private func saveTranscript(_ text: String, id: String, slot: String) {
        let time = prefs.double(forKey: slot)
        let agent = prefs.string(forKey: "voice.agent." + id)
        var row: [String: Any] = ["id": id, "text": text, "time": time, "target": agent == nil ? "auto" : "agent"]
        row["agent"] = agent
        let key = "voice.recordingScope." + id
        row["scope"] = prefs.string(forKey: key).flatMap { $0.isEmpty ? nil : $0 }
        prefs.set(row, forKey: "voice.out." + id)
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

    private func upload(_ url: URL, key: String, id: String, slot: String, outcome: String) throws {
        let service = provider
        let (request, body) = try service.upload(key: key, wav: url)
        let upload = session.uploadTask(with: request, fromFile: body) { data, response, error in
            if body != url { try? FileManager.default.removeItem(at: body) }
            DispatchQueue.main.async {
                self.task = nil
                self.transcribingID = nil
                self.isTranscribing = false
                defer { self.endUploadTime(); self.drain() }
                guard self.provider == service else { return }
                if let error = error as NSError? {
                    if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled { return }
                    // The upload reads a regenerable cache file. A retry prepares another
                    // copy and checks whether the underlying recording is still available.
                    self.keyboardIssue("Recording saved. Will retry automatically.")
                    self.retryLater()
                } else {
                    do {
                        let text = try service.transcript(data: data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
                        self.saveTranscript(text, id: id, slot: slot)
                    } catch {
                        let failure = error as? Deepgram.Failure ?? .unreadable
                        self.keyboardIssue(failure.message)
                        if let reason = failure.terminalOutcome {
                            // Keep the original WAV. A finished attempt with no usable speech is not a waiting job.
                            self.prefs.set(reason, forKey: outcome)
                            self.prefs.removeObject(forKey: slot)
                            self.prefs.removeObject(forKey: "voice.speechError." + id)
                        } else {
                            if case let .http(code) = failure, [401, 402, 403].contains(code) {
                                self.issue = failure.message
                                self.retryDelay = 300
                            }
                            self.retryLater()
                        }
                    }
                }
            }
        }
        task = upload
        upload.resume()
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
                NavigationLink(destination: JotringAccountView()) { row("person.crop.circle", "Jotring account") }
                NavigationLink(destination: AgentSettings()) { row("paperplane", "Webhook") }
                NavigationLink(destination: Form { PairMacSection() }.indexFormSurface().navigationTitle("Mac connection")) {
                    row("laptopcomputer", "Mac connection", mac.statusLabel)
                }
            } header: { Text("Connections").textCase(nil).font(.subheadline.weight(.medium)) }
            .listRowBackground(IndexStyle.surface)
            Section {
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
    @State private var cloudSetup: TranscriptionProvider?

    private func choice(_ provider: TranscriptionProvider) -> some View {
        let selected = speech.provider == provider
        return Button {
            if !provider.isLocal { cloudSetup = provider }
            else if !selected { speech.provider = provider }
        } label: {
            HStack {
                Text(provider.name).foregroundStyle(IndexStyle.ink)
                Spacer()
                if selected && !provider.isLocal && !speech.isConfigured {
                    Text("Set up").font(.subheadline).foregroundStyle(.secondary)
                } else if selected {
                    Image(systemName: "checkmark").font(.body.weight(.semibold))
                        .foregroundStyle(IndexStyle.accent).accessibilityHidden(true)
                }
                if !provider.isLocal {
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary).accessibilityHidden(true)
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
            } header: {
                Text("On this iPhone").textCase(nil).font(.subheadline.weight(.medium))
            } footer: {
                Text("Audio stays on this iPhone.")
            }.listRowBackground(IndexStyle.surface)
            Section {
                ForEach(TranscriptionProvider.allCases.filter { !$0.isLocal }) { provider in
                    choice(provider)
                }
            } header: {
                Text("Cloud services").textCase(nil).font(.subheadline.weight(.medium))
            } footer: {
                Text("Cloud providers use your API key. All providers currently transcribe in English.")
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
        .sheet(item: $cloudSetup) { provider in
            CloudTranscriptionSetup(provider: provider, speech: speech)
        }
    }
}

private struct CloudTranscriptionSetup: View {
    let provider: TranscriptionProvider
    @ObservedObject var speech: RingSpeech
    @Environment(\.dismiss) private var dismiss
    @State private var hasKey: Bool
    @State private var replacing = false
    @State private var draft = ""
    @State private var error: String?
    @State private var confirmRemoval = false
    @FocusState private var focused: Bool

    init(provider: TranscriptionProvider, speech: RingSpeech) {
        self.provider = provider
        self.speech = speech
        _hasKey = State(initialValue: DeepgramKey.read(provider) != nil)
    }

    private var needsInput: Bool { !hasKey || replacing }
    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canUse: Bool { !needsInput || (!trimmed.isEmpty && !trimmed.contains(where: { $0.isWhitespace })) }

    private func useProvider() {
        guard canUse else { return }
        do {
            try speech.useCloudProvider(provider, newKey: needsInput ? trimmed : nil)
            dismiss()
        } catch { self.error = "Couldn’t access the key in Keychain. Unlock your iPhone and try again." }
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    if needsInput {
                        SecureField(replacing ? "New API key" : "API key", text: $draft)
                            .focused($focused).textInputAutocapitalization(.never).disableAutocorrection(true)
                            .submitLabel(.done).onSubmit { focused = false }
                    } else {
                        HStack {
                            Label("API key saved", systemImage: "key")
                            Spacer()
                            Menu {
                                Button("Replace key") { replacing = true; focused = true }
                                Button("Remove key", role: .destructive) { confirmRemoval = true }
                            } label: {
                                Image(systemName: "ellipsis.circle").frame(minWidth: 36, minHeight: 32)
                            }.accessibilityLabel("Manage API key")
                        }
                    }
                } footer: {
                    Text("When selected, " + provider.name + " receives your ring audio for transcription.")
                }
                if let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
                if needsInput || speech.provider != provider {
                    Button(speech.provider == provider && replacing ? "Save changes" : "Use " + provider.name) {
                        useProvider()
                    }.disabled(!canUse)
                }
            }
            .indexFormSurface().navigationTitle(provider.name).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(needsInput || speech.provider != provider ? "Cancel" : "Done") { dismiss() }
                }
            }
            .confirmationDialog("Remove the " + provider.name + " API key from this iPhone?", isPresented: $confirmRemoval, titleVisibility: .visible) {
                Button("Remove key", role: .destructive) {
                    do {
                        try speech.removeKey(for: provider)
                        hasKey = false
                        replacing = false
                        draft = ""
                        error = nil
                    } catch { self.error = "Couldn’t remove the saved key. Try again." }
                }
            }
        }.navigationViewStyle(.stack).tint(IndexStyle.accent)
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
