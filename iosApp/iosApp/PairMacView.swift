import CryptoKit
import SwiftUI
import Network
import Combine
import AVFoundation
import Darwin

// DeviceModels.json contains the product identifiers and names from Xcode's device traits database.
private func localModelName() -> String {
    #if targetEnvironment(simulator)
    let identifier = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]
    #else
    var hardware = utsname()
    guard uname(&hardware) == 0 else { return UIDevice.current.model }
    let identifier: String? = withUnsafeBytes(of: &hardware.machine) {
        String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
    }
    #endif
    guard let identifier, !identifier.isEmpty else { return UIDevice.current.model }
    if let url = Bundle.main.url(forResource: "DeviceModels", withExtension: "json"),
       let data = try? Data(contentsOf: url),
       let names = try? JSONDecoder().decode([String: String].self, from: data),
       let name = names[identifier] { return name }
    return "\(UIDevice.current.model) (\(identifier))"
}

final class PairedMac: ObservableObject {
    static let shared = PairedMac()
    @Published private(set) var credential: String?
    @Published private(set) var message = ""
    @Published private(set) var connecting = false
    @Published private(set) var checkingManually = false
    @Published private(set) var checkedAt: Date?
    @Published private(set) var syncIssue = ""
    private var snapshot: (data: Data, digest: String)?
    private var syncID: UUID?
    private let prefs = UserDefaults.standard
    @Published private(set) var reachable: Bool?
    @Published private(set) var computerName = UserDefaults.standard.string(forKey: "voice.macName") ?? "Mac"
    var statusLabel: String {
        guard credential != nil else { return "Not paired" }
        switch reachable { case true: return "Connected"; case false: return "Unavailable"; default: return "Checking…" }
    }
    private lazy var phone: PhoneIdentity = {
        let id = prefs.string(forKey: "voice.phoneID").flatMap(UUID.init(uuidString:)) ?? UUID()
        prefs.set(id.uuidString, forKey: "voice.phoneID")
        return PhoneIdentity(id: id, name: localModelName(), platform: "ios")
    }()
    private func identified(_ data: Data) -> Data {
        guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return data }
        object["phone"] = ["id": phone.id.uuidString, "platform": phone.platform, "name": phone.name]
        return (try? JSONSerialization.data(withJSONObject: object)) ?? data
    }

    private let gestureKey = "voice.savedPageGestures"
    private func rememberGesture(released: Double, saving: Bool) {
        var gestures = (prefs.array(forKey: gestureKey) as? [Double] ?? []).filter { Date().timeIntervalSince1970 - $0 < 30 * 86400 }
        gestures.removeAll { $0 == released }
        if saving { gestures.append(released) }
        prefs.set(Array(gestures.sorted().suffix(256)), forKey: gestureKey)
    }

    func savedPageGesture(at press: Double, within window: Double = 40) -> Double? {
        // Capture may have awaited browser permission. The receiver enforces the
        // actual twelve-second window starting when that particular page was saved.
        (prefs.array(forKey: gestureKey) as? [Double])?.last { (0...window).contains(press - $0) }
    }

    func recallContext(at press: Double, session: CloudSession) async -> SavedCaptureContext {
        var context = SavedCaptureContext(at: Int64(press * 1000))
        guard let key = credential, let gesture = savedPageGesture(at: press, within: 120) else { return context }
        context.after = Int64(gesture * 1000)
        let origin = session.origin.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let scope = SHA256.hash(data: Data((origin + "|" + session.user.id).utf8)).map { String(format: "%02x", $0) }.joined()
        let probe = FocusProbe(savedGesture: gesture, notebookScope: scope, nonce: UUID(), pressedAt: press)
        guard let bytes = try? JSONEncoder().encode(probe) else { return context }
        let data: Data? = await withCheckedContinuation { continuation in
            send(bytes, credential: key) { continuation.resume(returning: $0) }
        }
        if credential == key, let data, let reply = try? JSONDecoder().decode(FocusReply.self, from: data), probe.nonce == reply.nonce {
            context.id = reply.savedCaptureID
        }
        return context
    }

    private var requestID = UUID()

    private var notebookSubscription: AnyCancellable?

    @Published private(set) var clickStatus = ""
    private var previewSubscription: AnyCancellable?
    private var clickSubscription: AnyCancellable?
    init() {
        loadPairing()
        previewSubscription = NotificationCenter.default.publisher(for: Notification.Name("JotringMacClickPreview"))
            .receive(on: DispatchQueue.main).sink { [weak self] note in
                guard let self, self.prefs.bool(forKey: "mac.ringControls"), let key = self.credential,
                      let observed = note.object as? NSNumber, let type = note.userInfo?["type"] as? String,
                      let data = try? JSONSerialization.data(withJSONObject: [
                        "type": type, "observed": observed.doubleValue / 1000, "wantsPageReceipt": type == "ring.twoPresses"
                      ]) else { return }
                self.send(data, credential: key) { reply in
                    if self.credential == key, type == "ring.twoPresses", let reply,
                       (try? JSONDecoder().decode(PageGestureReply.self, from: reply))?.savingPage == true {
                        self.rememberGesture(released: observed.doubleValue / 1000, saving: true)
                    }
                }
            }
        clickSubscription = NotificationCenter.default.publisher(for: Notification.Name("JotringMacClicks"))
            .receive(on: DispatchQueue.main).sink { [weak self] note in
                guard let self, self.prefs.bool(forKey: "mac.ringControls"), let key = self.credential,
                      let count = note.userInfo?["count"] as? NSNumber, let released = note.object as? NSNumber,
                      let data = try? JSONSerialization.data(withJSONObject: [
                        "type": "ring.clicks", "count": count, "released": released.doubleValue / 1000, "wantsPageReceipt": count.intValue == 2
                      ]) else { return }
                if count.intValue == 2, self.prefs.bool(forKey: "voice.pageRecovery") {
                    self.rememberGesture(released: released.doubleValue / 1000, saving: true)
                }
                self.clickStatus = "Sending ring clicks to " + self.computerName + "…"
                self.send(data, credential: key) { reply in
                    guard self.credential == key else { return }
                    if let reply, let result = try? JSONDecoder().decode(PageGestureReply.self, from: reply) {
                        self.rememberGesture(released: released.doubleValue / 1000, saving: result.savingPage)
                    }
                    if let reply, let accepted = (try? JSONDecoder().decode(PageGestureReply.self, from: reply))?.accepted ?? (try? JSONDecoder().decode(Bool.self, from: reply)) {
                        self.clickStatus = accepted ? "Mac received the gesture." : "Mac received the gesture. Check Ring controls on the Mac."
                    } else {
                        self.clickStatus = "Mac didn’t answer. Open Jotring on your Mac and check the Wi-Fi connection."
                    }
                }
            }
        notebookSubscription = Notebook.shared.$entries.dropFirst()
            .debounce(for: .milliseconds(250), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.snapshot = nil
                if Notebook.shared.cloudScope != nil { self.syncID = nil; return }
                if self.reachable == true && self.syncID == nil { self.check() }
            }
    }

    private func loadPairing() {
        do { credential = try MacCredential.migrate(defaults: prefs, oldKey: "voice.key", create: false) }
        catch { message = "Unlock your iPhone to access the saved Mac pairing." }
    }

    func suspendChecks() {
        requestID = UUID()
        connecting = false
        reachable = nil
        checkingManually = false
        syncID = nil
        syncIssue = ""
    }

    func check(manual: Bool = false) {
        if manual && credential != nil { checkingManually = true }
        guard !connecting else { return }
        if credential == nil { loadPairing() }
        guard let credential, let key = Envelope.key(credential) else { return }
        let hello = MacHello(challenge: UUID(), phone: phone, sentAt: Date(), ringControlsEnabled: prefs.bool(forKey: "mac.ringControls"))
        guard let data = try? JSONEncoder().encode(hello) else { return }
        let id = UUID()
        requestID = id
        connecting = true
        if reachable == nil { message = "Looking for your paired Mac…" }
        MacExchange.send(data, to: MacService.endpoint(MacService.name(for: credential)), key: key, timeout: 6) { response in
            guard self.requestID == id else { return }
            self.connecting = false
            let wasManual = self.checkingManually
            self.checkingManually = false
            guard let response, let reply = try? JSONDecoder().decode(MacHelloReply.self, from: response),
                  reply.challenge == hello.challenge else {
                self.reachable = false
                self.checkedAt = nil
                self.syncIssue = ""
                self.message = "Mac unavailable. Open Jotring on the same local network and allow Local Network access."
                return
            }
            self.prefs.removeObject(forKey: "voice.host")
            self.prefs.set(Date().timeIntervalSince1970, forKey: "voice.lastBonjourContact")
            self.prefs.set(reply.savedPageRecovery == true, forKey: "voice.pageRecovery")
            self.reachable = true
            VoiceDispatch.shared.resumePageComments()
            self.computerName = reply.computerName
            self.prefs.set(reply.computerName, forKey: "voice.macName")
            if wasManual { self.checkedAt = Date() }
            self.message = ""
            if reply.notebookVersion == 1 {
                self.syncNotebook(remoteDigest: reply.notebookDigest, credential: credential)
            } else {
                self.syncIssue = "Update Jotring on your Mac to sync your notebook."
            }
        }
    }

    private func syncNotebook(remoteDigest: String?, credential: String) {
        guard Notebook.shared.cloudScope == nil else {
            snapshot = nil; syncID = nil; syncIssue = ""
            return
        }
        guard syncID == nil, Notebook.shared.loaded, let key = Envelope.key(credential) else { return }
        if snapshot == nil {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let entries = Notebook.shared.notes
            guard let data = try? encoder.encode(entries), data.count <= NotebookChunk.maximumSize else {
                syncIssue = "Couldn’t prepare the notebook for sync."
                return
            }
            snapshot = (data, NotebookChunk.digest(of: data))
        }
        guard let local = snapshot else { return }
        syncIssue = ""
        guard local.digest != remoteDigest else { return }
        let transfer = UUID()
        syncID = transfer
        let endpoint = MacService.endpoint(MacService.name(for: credential))
        func sendChunk(at offset: Int) {
            guard Notebook.shared.cloudScope == nil else { snapshot = nil; syncID = nil; return }
            let end = min(offset + NotebookChunk.chunkSize, local.data.count)
            let chunk = NotebookChunk(phone: phone, digest: local.digest, offset: offset, total: local.data.count,
                                      bytes: local.data.subdata(in: offset..<end))
            guard let packet = try? JSONEncoder().encode(chunk) else {
                syncID = nil
                syncIssue = "Couldn’t prepare the notebook for sync."
                return
            }
            MacExchange.send(packet, to: endpoint, key: key, timeout: 6) { reply in
                guard self.syncID == transfer, self.credential == credential else { return }
                guard let reply, let receipt = try? JSONDecoder().decode(NotebookReceipt.self, from: reply),
                      receipt.digest == local.digest, receipt.nextOffset == end else {
                    self.syncID = nil
                    self.syncIssue = "Notebook sync interrupted. Will retry when connected."
                    return
                }
                if end < local.data.count { sendChunk(at: end); return }
                self.syncID = nil
                if self.snapshot == nil { self.check() }
            }
        }
        sendChunk(at: 0)
    }

    func reportCapture(_ update: CaptureUpdate) {
        guard let credential, let key = Envelope.key(credential), let data = try? JSONEncoder().encode(update) else { return }
        MacExchange.send(identified(data), to: MacService.endpoint(MacService.name(for: credential)), key: key) { _ in }
    }

    func forget() {
        do {
            // A legacy key must not restore a forgotten pairing on the next check.
            prefs.removeObject(forKey: "voice.key")
            try MacCredential.remove()
        } catch {
            message = "Couldn’t remove the pairing. Unlock your iPhone and try again."
            return
        }
        resetPeer()
        credential = nil
    }

    private func resetPeer() {
        clickStatus = ""
        prefs.removeObject(forKey: gestureKey)
        prefs.removeObject(forKey: "voice.pageRecovery")
        prefs.removeObject(forKey: "mac.ringControls")
        if let credential, let key = Envelope.key(credential),
           let packet = try? JSONEncoder().encode(MacDisconnect(phone: phone, disconnectedAt: Date())) {
            MacExchange.send(packet, to: MacService.endpoint(MacService.name(for: credential)), key: key) { _ in }
        }
        suspendChecks()
        checkedAt = nil
        snapshot = nil
        computerName = "Mac"
        message = ""
        for name in ["voice.host", "voice.macName", "voice.lastBonjourContact"] {
            prefs.removeObject(forKey: name)
        }
        VoiceDispatch.shared.macPairingChanged()
    }

    func pair(code: String) {
        guard let invite = PairingInvite.scan(code), let key = Envelope.key(invite.secret) else {
            message = "Scan the pairing code shown in Jotring."
            return
        }
        let request = PairRequest(claim: UUID())
        guard let data = try? JSONEncoder().encode(request) else { return }
        let id = UUID()
        requestID = id
        connecting = true
        checkingManually = false
        message = "Pairing with Jotring…"
        MacExchange.send(data, to: MacService.endpoint(invite.service), key: key, timeout: 12) { response in
            guard self.requestID == id else { return }
            self.connecting = false
            guard let response, let reply = try? JSONDecoder().decode(PairResponse.self, from: response),
                  reply.claim == request.claim, Envelope.key(reply.credential) != nil,
                  MacService.name(for: reply.credential) == invite.service else {
                self.message = "Pairing failed. Check Local Network access, then scan a fresh code on the same network."
                return
            }
            do {
                try MacCredential.save(reply.credential)
                if self.credential != reply.credential { self.resetPeer() }
                self.prefs.removeObject(forKey: "voice.host")
                self.prefs.removeObject(forKey: "voice.key")
                self.syncID = nil
                self.checkedAt = nil
                self.credential = reply.credential
                self.check()
            } catch { self.message = "Could not save the pairing in Keychain. Unlock your phone and scan a new code." }
        }
    }

    // Preserve delivery to a pre-Bonjour receiver until the updated Mac answers its first challenge.
    func send(_ data: Data, credential: String, completion: @escaping (Data?) -> Void) {
        guard let key = Envelope.key(credential) else { completion(nil); return }
        let data = identified(data)
        let endpoint = MacService.endpoint(MacService.name(for: credential))
        MacExchange.send(data, to: endpoint, key: key) { reply in
            guard reply == nil, self.credential == credential, let host = self.prefs.string(forKey: "voice.host"),
                  !host.isEmpty else { completion(reply); return }
            MacExchange.send(data, to: .hostPort(host: NWEndpoint.Host(host), port: 47391), key: key, completion: completion)
        }
    }
}

struct PairMacSection: View {
    @ObservedObject private var delivery = VoiceDispatch.shared
    @ObservedObject var mac = PairedMac.shared
    @State private var confirmingForget = false

    var body: some View {
        if mac.credential == nil {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Image(systemName: "laptopcomputer").font(.largeTitle).accessibilityHidden(true)
                    Text("Connect a Mac").font(.title2.weight(.semibold))
                    Text("Open Jotring on your Mac and choose Pair phone. Scan its code with this iPhone on the same Wi-Fi.")
                        .font(.body).foregroundStyle(.secondary)
                    MacScannerButton(title: "Scan Mac code", primary: true)
                    Link("Install Jotring on your Mac", destination: URL(string: "https://github.com/mdmohsin7/jotring#macos")!)
                        .font(.subheadline).frame(minHeight: 44)
                    if !mac.message.isEmpty { Text(mac.message).font(.footnote).foregroundStyle(.secondary) }
                }.padding(.vertical, 12)
            }.listRowBackground(IndexStyle.surface)
        } else {
            Section {
                HStack(spacing: 14) {
                    Image(systemName: "laptopcomputer").font(.title2).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(mac.computerName).font(.headline)
                        HStack(spacing: 6) {
                            Circle().fill(mac.reachable == true ? IndexStyle.connected : Color.secondary)
                                .frame(width: 7, height: 7).accessibilityHidden(true)
                            Text(mac.checkingManually ? "Checking…" : mac.statusLabel)
                            if let time = mac.checkedAt, mac.reachable == true && !mac.checkingManually {
                                Text("· " + time.formatted(date: .omitted, time: .shortened))
                            }
                        }.font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button { mac.check(manual: true) } label: {
                        Group {
                            if mac.checkingManually { ProgressView() }
                            else { Image(systemName: "arrow.clockwise") }
                        }.frame(width: 44, height: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("Check connection").disabled(mac.checkingManually)
                }.padding(.vertical, 6)
                if !mac.message.isEmpty && mac.reachable != nil {
                    Text(mac.message).font(.footnote).foregroundStyle(.secondary)
                } else if !mac.syncIssue.isEmpty {
                    Text(mac.syncIssue).font(.footnote).foregroundStyle(.secondary)
                }
                if delivery.hasPendingPageComment {
                    Label("Saved page comment · Waiting for Mac", systemImage: "clock").font(.footnote).foregroundStyle(.secondary)
                }
                Button("Forget Mac", role: .destructive) { confirmingForget = true }
                    .confirmationDialog("Forget " + mac.computerName + "?", isPresented: $confirmingForget, titleVisibility: .visible) {
                        Button("Forget Mac", role: .destructive) { mac.forget() }
                        Button("Cancel", role: .cancel) { }
                    } message: {
                        Text("This iPhone will stop sending dictation and notes to this Mac.")
                    }
            }.listRowBackground(IndexStyle.surface)
            Section {
                MacScannerButton(title: "Pair a different Mac", primary: false)
            }.listRowBackground(IndexStyle.surface)
        }
    }
}

private struct MacScannerButton: View {
    let title: String
    let primary: Bool
    @State private var showingScanner = false

    var body: some View {
        Button { showingScanner = true } label: {
            Label(title, systemImage: "qrcode.viewfinder")
                .padding(.horizontal, primary ? 16 : 0)
                .frame(minHeight: 44)
                .foregroundStyle(primary ? IndexStyle.surface : IndexStyle.ink)
                .background(primary ? IndexStyle.ink : .clear, in: Capsule())
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showingScanner) {
            NavigationView {
                PairingCamera { code in
                    showingScanner = false
                    PairedMac.shared.pair(code: code)
                }
                .navigationTitle("Scan Jotring code").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Cancel") { showingScanner = false } }
            }.navigationViewStyle(.stack)
        }
    }
}

private struct PairingCamera: UIViewControllerRepresentable {
    let receive: (String) -> Void
    func makeUIViewController(context: Context) -> Scanner { Scanner(receive: receive) }
    func updateUIViewController(_ controller: Scanner, context: Context) {}
}

private final class Scanner: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    private let receive: (String) -> Void
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "jotring.pairing.camera")
    private let label = UILabel()
    private lazy var preview = AVCaptureVideoPreviewLayer(session: session)
    private var active = false
    private var delivered = false

    init(receive: @escaping (String) -> Void) { self.receive = receive; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("Programmatic scanner") }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        preview.videoGravity = .resizeAspectFill
        view.layer.addSublayer(preview)
        label.textColor = .white
        label.backgroundColor = UIColor.black.withAlphaComponent(0.7)
        label.numberOfLines = 0
        label.textAlignment = .center
        label.text = "Point the camera at the code on your Mac."
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
                                     label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
                                     label.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -20)])
    }
    override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); preview.frame = view.bounds }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        active = true
        AVCaptureDevice.requestAccess(for: .video) { allowed in
            DispatchQueue.main.async {
                guard self.active else { return }
                if allowed { self.startCamera() }
                else { self.label.text = "Allow camera access for Jotring in Settings to scan a Mac code." }
            }
        }
    }
    private func startCamera() {
        queue.async {
            if self.session.inputs.isEmpty {
                guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device),
                      self.session.canAddInput(input) else { self.cameraUnavailable(); return }
                let output = AVCaptureMetadataOutput()
                self.session.beginConfiguration()
                self.session.addInput(input)
                guard self.session.canAddOutput(output) else {
                    self.session.removeInput(input); self.session.commitConfiguration(); self.cameraUnavailable(); return
                }
                self.session.addOutput(output)
                output.setMetadataObjectsDelegate(self, queue: .main)
                output.metadataObjectTypes = [.qr]
                self.session.commitConfiguration()
            }
            self.session.startRunning()
        }
    }
    private func cameraUnavailable() { DispatchQueue.main.async { self.label.text = "Camera unavailable. Close the scanner and try again." } }
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        active = false
        queue.async { self.session.stopRunning() }
    }
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard active, !delivered else { return }
        for case let object as AVMetadataMachineReadableCodeObject in objects {
            guard let text = object.stringValue, PairingInvite.scan(text) != nil else {
                label.text = "Use the code displayed by Pair phone in Jotring."
                continue
            }
            delivered = true
            receive(text)
            return
        }
    }
}
