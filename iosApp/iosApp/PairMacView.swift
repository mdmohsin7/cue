import ComposeApp
import MediaPlayer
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

    #if DEBUG
    private var clickReceipts: [Int: (count: Int, time: TimeInterval)] = [:]
    #endif

    private var ringReport: (key: String, state: RingMacState, at: TimeInterval)?
    private var pickerReceiptAt: TimeInterval = 0
    private var watchID: UUID?

    private var mediaEnabled: Bool { prefs.bool(forKey: "ring.appleMusic") }

    func watchRingState() {
        guard mediaEnabled, prefs.bool(forKey: "mac.ringControls"),
              let credential, let key = Envelope.key(credential) else {
            ringReport = nil
            watchID = nil
            return
        }
        guard watchID == nil else { return }
        let id = UUID()
        let previous = ringReport.flatMap { $0.key == credential ? $0.state : nil }
        let watch = RingStateWatch(watchRingState: id, phone: phone, previous: previous)
        guard let data = try? JSONEncoder().encode(watch) else { return }
        watchID = id
        MacExchange.send(data, to: MacService.endpoint(MacService.name(for: credential)), key: key, timeout: 30) { data in
            guard self.watchID == id else { return }
            self.watchID = nil
            guard self.credential == credential, let data,
                  let reply = try? JSONDecoder().decode(RingStateReport.self, from: data),
                  reply.watchRingState == id else {
                self.ringReport = nil
                return // The regular pairing heartbeat starts the next attempt.
            }
            self.ringReport = (credential, reply.state, ProcessInfo.processInfo.systemUptime)
            self.watchRingState()
        }
    }

    private struct MediaClick {
        let end: Int?
        let count: Int
        let at: Double
        let route: String
        var transferred: Bool
    }
    private var mediaClicks: [MediaClick] = []

    // Latch a single destination across the fast advertisement and the bonded
    // transfer. Playback waits for the authenticated event; Mac previews can run early.
    private func routeMediaClick(count: Int, end: Int?, at: Double, radio: Bool) -> Bool {
        let now = Date().timeIntervalSince1970
        mediaClicks.removeAll { now - $0.at > 12 }
        let index = end.map { $0 & 255 }
        let match = mediaClicks.lastIndex {
            $0.count == count && $0.end == index && (index != nil || $0.at == at) && abs($0.at - at) <= 6
        }
        let route: String
        if let match {
            route = mediaClicks[match].route
            if radio || mediaClicks[match].transferred { return true }
            mediaClicks[match].transferred = true
        } else {
            guard mediaEnabled, (1...2).contains(count) else { return false }
            let music = MPMediaLibrary.authorizationStatus() == .authorized ? MPMusicPlayerController.systemMusicPlayer : nil
            let hasMusic = music?.nowPlayingItem != nil &&
                (music?.playbackState == .playing || (music?.playbackState == .paused && !AVAudioSession.sharedInstance().isOtherAudioPlaying))
            let report = ringReport.flatMap { report in
                report.key == credential && ProcessInfo.processInfo.systemUptime - report.at < 32 ? report : nil
            }
            let useReceipt = report == nil || pickerReceiptAt > (report?.at ?? 0)
            let receiptOpen = at * 1000 >= prefs.double(forKey: "mac.pickerGesture") &&
                at * 1000 <= prefs.double(forKey: "mac.pickerUntil")
            let picker = useReceipt ? receiptOpen : report?.state == .picker
            let state = useReceipt && report?.state == .picker ? nil : report?.state.rawValue
            route = IndexMediaRouting.shared.destination(count: Int32(count), picker: picker, state: state,
                paired: credential != nil && prefs.bool(forKey: "mac.ringControls"),
                macFirst: prefs.bool(forKey: "ring.macFirst"), mediaAvailable: hasMusic)
            mediaClicks.append(MediaClick(end: index, count: count, at: at, route: route, transferred: !radio))
        }
        guard route != "mac" else { return false }
        if route == "media", !radio, prefs.bool(forKey: "ring.appleMusic"), MPMediaLibrary.authorizationStatus() == .authorized {
            let player = MPMusicPlayerController.systemMusicPlayer
            if count == 2 { player.skipToNextItem() }
            else if player.playbackState == .playing { player.pause() }
            else if player.playbackState == .paused { player.play() }
        }
        return true
    }

    private var preparedClick: NWConnection?

    func prepareClickConnection() {
        guard preparedClick == nil, prefs.bool(forKey: "mac.ringControls"), let credential,
              ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { return }
        let connection = NWConnection(to: MacService.endpoint(MacService.name(for: credential)), using: .tcp)
        preparedClick = connection
        connection.start(queue: .main)
        // The Mac closes an unused exchange after eight seconds. Keep one ready
        // while a confirmed picker is open, renewing before the server timeout.
        let remaining = prefs.double(forKey: "mac.pickerUntil") / 1000 - Date().timeIntervalSince1970
        let lifetime = remaining > 0 ? min(6, remaining) : 1.5
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime) { [weak self] in
            guard self?.preparedClick === connection else { return }
            self?.preparedClick = nil
            connection.cancel()
            if let self, UIApplication.shared.applicationState == .active,
               self.prefs.double(forKey: "mac.pickerUntil") / 1000 > Date().timeIntervalSince1970 {
                self.prepareClickConnection()
            }
        }
    }

    func receivedRingBroadcast(count: Int, index: Int) {
        guard prefs.bool(forKey: "mac.ringControls"), let key = credential else { return }
        let observed = Date().timeIntervalSince1970
        if mediaEnabled {
            let previous = commandTail
            commandTail = Task { @MainActor in
                await previous?.value
                guard self.credential == key, self.prefs.bool(forKey: "mac.ringControls"),
                      Date().timeIntervalSince1970 - observed <= 6,
                      !self.routeMediaClick(count: count, end: index, at: observed, radio: true) else { return }
                await withCheckedContinuation { continuation in
                    self.sendRadioClick(count: count, index: index, observed: observed, key: key) { continuation.resume() }
                }
            }
        } else {
            sendRadioClick(count: count, index: index, observed: observed, key: key) {}
        }
    }

    private func sendRadioClick(count: Int, index: Int, observed: Double, key: String, done: @escaping () -> Void) {
        let start = ProcessInfo.processInfo.systemUptime
        let packet: [String: Any] = ["type": "ring.firmwareClicks", "wantsPageReceipt": true, "collectionCount": count,
                                     "collectionStart": index, "observed": observed]
        guard let data = try? JSONSerialization.data(withJSONObject: packet) else { done(); return }
        #if DEBUG
        clickReceipts[index] = (count, start)
        NSLog("JotringPicker radio clicks=%d end=%d", count, index)
        #endif
        let connection = preparedClick
        preparedClick = nil
        send(data, credential: key, startedConnection: connection) { reply in
            defer { done() }
            guard self.credential == key else { return }
            let receipt = reply.flatMap { try? JSONDecoder().decode(PageGestureReply.self, from: $0) }
            if let receipt, receipt.accepted { self.updatePicker(receipt, at: observed) }
            #if DEBUG
            let accepted = receipt?.accepted ?? reply.flatMap { try? JSONDecoder().decode(Bool.self, from: $0) }
            NSLog("JotringPicker radioAck clicks=%d end=%d ms=%d result=%@", count, index,
                  Int((ProcessInfo.processInfo.systemUptime - start) * 1000), String(describing: accepted))
            #endif
        }
    }

    private func updatePicker(_ receipt: PageGestureReply, at seconds: Double) {
        let milliseconds = seconds * 1000
        guard milliseconds >= prefs.double(forKey: "mac.pickerGesture") else { return }
        pickerReceiptAt = ProcessInfo.processInfo.systemUptime
        prefs.set(milliseconds, forKey: "mac.pickerGesture")
        prefs.set((receipt.pickerUntil ?? 0) * 1000, forKey: "mac.pickerUntil")
        if let until = receipt.pickerUntil, until > Date().timeIntervalSince1970,
           UIApplication.shared.applicationState == .active {
            prepareClickConnection()
        } else {
            preparedClick?.cancel()
            preparedClick = nil
        }
    }

    private var requestID = UUID()

    private var notebookSubscription: AnyCancellable?

    @Published private(set) var clickStatus = ""
    private var previewSubscription: AnyCancellable?
    private var commandTail: Task<Void, Never>?
    private var clickSubscription: AnyCancellable?
    init() {
        loadPairing()
        previewSubscription = NotificationCenter.default.publisher(for: Notification.Name("JotringMacClickPreview"))
            .receive(on: DispatchQueue.main).sink { [weak self] note in
                guard let self, self.prefs.bool(forKey: "mac.ringControls"), let key = self.credential,
                      let observed = note.object as? NSNumber, let type = note.userInfo?["type"] as? String else { return }
                if type == "ring.pickerStep" || type == "ring.broadcastStep",
                   Bundle.main.object(forInfoDictionaryKey: "JotringClickBroadcastFirmware") as? String == "YES" { return }
                var packet: [String: Any] = ["type": type, "observed": observed.doubleValue / 1000]
                packet["collectionStart"] = note.userInfo?["collectionStart"]
                guard let data = try? JSONSerialization.data(withJSONObject: packet) else { return }
                self.send(data, credential: key) { _ in }
            }
        clickSubscription = NotificationCenter.default.publisher(for: Notification.Name("JotringMacClicks"))
            .receive(on: DispatchQueue.main).sink { [weak self] note in
                guard let self,
                      let command = note.userInfo?["command"] as? String, let released = note.object as? NSNumber else { return }
                let originalPeer = self.credential
                let collection = note.userInfo?["collectionStart"] as? NSNumber
                let previous = self.commandTail
                self.commandTail = Task { @MainActor in
                    await previous?.value
                    let at = released.doubleValue / 1000
                    guard (-0.25...6).contains(Date().timeIntervalSince1970 - at) else { return }
                    if let count = ["cycle": 1, "activate": 2, "favorite": 3][command],
                       self.routeMediaClick(count: count, end: collection?.intValue, at: at, radio: false) { return }
                    guard let key = originalPeer, key == self.credential, self.prefs.bool(forKey: "mac.ringControls") else { return }
                    var packet: [String: Any] = ["type": "ring.command", "command": command,
                                                 "released": released.doubleValue / 1000, "sentAt": Date().timeIntervalSince1970, "wantsPageReceipt": true]
                    packet["collectionStart"] = collection
                    guard let data = try? JSONSerialization.data(withJSONObject: packet) else { return }
                    if command == "activate", self.prefs.bool(forKey: "voice.pageRecovery") {
                        self.rememberGesture(released: released.doubleValue / 1000, saving: true)
                    }
                    self.clickStatus = "Sending ring clicks to " + self.computerName + "…"
                    let reply: Data? = await withCheckedContinuation { continuation in
                        self.send(data, credential: key) { continuation.resume(returning: $0) }
                    }
                    guard self.credential == key else { return }
                    if let reply, let result = try? JSONDecoder().decode(PageGestureReply.self, from: reply) {
                        #if DEBUG
                        if let collection, let sample = self.clickReceipts[collection.intValue & 255],
                           ["cycle": 1, "activate": 2, "favorite": 3][command] == sample.count {
                            let elapsed = Int((ProcessInfo.processInfo.systemUptime - sample.time) * 1000)
                            if (0..<6000).contains(elapsed) {
                                NSLog("JotringPicker commandAck %@ collection=%d radioToAckMs=%d accepted=%d",
                                      command, collection.intValue, elapsed, result.accepted ? 1 : 0)
                            }
                        }
                        #endif
                        if command != "cycle" {
                            self.rememberGesture(released: released.doubleValue / 1000, saving: result.savingPage)
                        }
                        self.updatePicker(result, at: released.doubleValue / 1000)
                    }
                    if let reply, let accepted = (try? JSONDecoder().decode(PageGestureReply.self, from: reply))?.accepted ?? (try? JSONDecoder().decode(Bool.self, from: reply)) {
                        self.clickStatus = accepted ? "Mac received the gesture." : "Mac received the gesture. Check Ring controls on the Mac."
                    } else {
                        self.clickStatus = "Mac didn’t answer. Open Cue on your Mac and check the Wi-Fi connection."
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
                self.message = "Mac unavailable. Open Cue on the same local network and allow Local Network access."
                return
            }
            self.prefs.removeObject(forKey: "voice.host")
            self.prefs.set(Date().timeIntervalSince1970, forKey: "voice.lastBonjourContact")
            self.prefs.set(reply.savedPageRecovery == true, forKey: "voice.pageRecovery")
            self.reachable = true
            self.watchRingState()
            VoiceDispatch.shared.resumePageComments()
            self.computerName = reply.computerName
            self.prefs.set(reply.computerName, forKey: "voice.macName")
            if wasManual { self.checkedAt = Date() }
            self.message = ""
            if reply.notebookVersion == 1 {
                self.syncNotebook(remoteDigest: reply.notebookDigest, credential: credential)
            } else {
                self.syncIssue = "Update Cue on your Mac to sync your notebook."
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
        watchID = nil
        ringReport = nil
        mediaClicks.removeAll()
        preparedClick?.cancel()
        preparedClick = nil
        clickStatus = ""
        prefs.removeObject(forKey: gestureKey)
        prefs.removeObject(forKey: "mac.pickerGesture")
        prefs.removeObject(forKey: "mac.pickerUntil")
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
            message = "Scan the pairing code shown in Cue."
            return
        }
        let request = PairRequest(claim: UUID())
        guard let data = try? JSONEncoder().encode(request) else { return }
        let id = UUID()
        requestID = id
        connecting = true
        checkingManually = false
        message = "Pairing with Cue…"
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
            } catch { self.message = "Couldn’t save pairing. Unlock your iPhone and scan a new code." }
        }
    }

    // Preserve delivery to a pre-Bonjour receiver until the updated Mac answers its first challenge.
    func send(_ data: Data, credential: String, startedConnection: NWConnection? = nil, completion: @escaping (Data?) -> Void) {
        guard let key = Envelope.key(credential) else { completion(nil); return }
        let data = identified(data)
        let endpoint = MacService.endpoint(MacService.name(for: credential))
        MacExchange.send(data, to: endpoint, key: key, startedConnection: startedConnection) { reply in
            guard reply == nil, self.credential == credential, let host = self.prefs.string(forKey: "voice.host"),
                  !host.isEmpty else { completion(reply); return }
            MacExchange.send(data, to: .hostPort(host: NWEndpoint.Host(host), port: 47391), key: key, completion: completion)
        }
    }
}

struct MacConnectionView: View {
    @ObservedObject private var mac = PairedMac.shared
    @ObservedObject private var delivery = VoiceDispatch.shared
    @State private var scanning = false
    @State private var confirmingForget = false

    private var paired: Bool { mac.credential != nil }

    var body: some View {
        GeometryReader { viewport in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 26)
                    MacPairingArtwork(paired: paired)
                        .frame(height: min(178, viewport.size.height * 0.26))
                    VStack(spacing: 10) {
                        Text(paired ? mac.computerName : "Pair your Mac")
                            .font(.largeTitle.weight(.bold)).tracking(-1)
                            .accessibilityAddTraits(.isHeader)
                        if paired {
                            HStack(spacing: 7) {
                                if mac.checkingManually || mac.reachable == nil {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Circle().fill(mac.reachable == true ? IndexStyle.connected : IndexStyle.muted)
                                        .frame(width: 7, height: 7)
                                }
                                Text(mac.checkingManually ? "Checking…" : mac.statusLabel)
                            }.font(.subheadline.weight(.medium))
                        } else {
                            Text("Open Cue on your Mac and choose **Pair phone**. Keep both devices on the same Wi-Fi.")
                                .foregroundStyle(IndexStyle.muted)
                                .frame(maxWidth: 324)
                        }
                    }
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 25)
                    if paired {
                        feedback.padding(.top, 12)
                        pairedControls.padding(.top, 8)
                    }
                    Spacer(minLength: 30)
                    if paired {
                        Button { scanning = true } label: {
                            Label("Pair a different Mac", systemImage: "plus")
                                .font(.body.weight(.medium)).frame(maxWidth: .infinity, minHeight: 48)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    } else {
                        feedback
                        Button { scanning = true } label: { Label("Scan Mac code", systemImage: "qrcode.viewfinder") }
                            .buttonStyle(CuePrimaryActionStyle()).disabled(mac.connecting)
                        Link(destination: URL(string: "https://github.com/mdmohsin7/cue#macos")!) {
                            HStack(spacing: 5) {
                                Text("Install Cue on your Mac")
                                Image(systemName: "arrow.up.right").font(.caption).accessibilityHidden(true)
                            }
                            .font(.subheadline.weight(.medium)).foregroundStyle(IndexStyle.muted)
                            .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                        }.padding(.top, 5)
                    }
                }
                .padding(.horizontal, 25).padding(.bottom, 16)
                .frame(maxWidth: 460, minHeight: viewport.size.height)
                .frame(maxWidth: .infinity)
            }
        }
        .background(IndexStyle.paper.ignoresSafeArea())
        .foregroundStyle(IndexStyle.ink).tint(IndexStyle.accent)
        .navigationTitle("Mac connection").navigationBarTitleDisplayMode(.inline)
        .onAppear { if paired { mac.check() } }
        .sheet(isPresented: $scanning) {
            NavigationView {
                PairingCamera { code in scanning = false; mac.pair(code: code) }
                    .navigationTitle("Scan Mac code").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { scanning = false } } }
            }.navigationViewStyle(.stack)
        }
    }

    private var pairedControls: some View {
        HStack(spacing: 18) {
            Button { mac.check(manual: true) } label: {
                Label("Check connection", systemImage: "arrow.clockwise")
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
            .disabled(mac.checkingManually)
            Button(role: .destructive) { confirmingForget = true } label: {
                Text("Forget Mac").foregroundStyle(.red)
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
            .confirmationDialog("Forget " + mac.computerName + "?", isPresented: $confirmingForget, titleVisibility: .visible) {
                Button("Forget Mac", role: .destructive) { mac.forget() }
                Button("Cancel", role: .cancel) {}
            } message: { Text("This iPhone will stop sending dictation and notes to this Mac.") }
        }
        .font(.subheadline.weight(.medium)).multilineTextAlignment(.center)
    }

    @ViewBuilder private var feedback: some View {
        if !mac.message.isEmpty && (!paired || mac.reachable != nil) {
            feedbackText(mac.message)
        } else if !mac.syncIssue.isEmpty {
            feedbackText(mac.syncIssue)
        } else if paired, let time = mac.checkedAt, mac.reachable == true, !mac.checkingManually {
            feedbackText("Last checked " + time.formatted(date: .omitted, time: .shortened))
        }
        if paired && delivery.hasPendingPageComment { feedbackText("Saved page comment · Waiting for Mac") }
    }

    private func feedbackText(_ message: String) -> some View {
        Text(message).font(.footnote).foregroundStyle(IndexStyle.muted)
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).padding(.bottom, 12)
    }
}

// A small illustration of the same pairing code the user will see on the Mac.
private struct MacPairingArtwork: View {
    let paired: Bool

    var body: some View {
        GeometryReader { area in
            let scale = min(area.size.width / 272, area.size.height / 172)
            ZStack {
                ZStack {
                    RoundedRectangle(cornerRadius: 11).fill(Color(white: 0.12))
                    RoundedRectangle(cornerRadius: 11).strokeBorder(Color(white: 0.52), lineWidth: 1.4)
                    RoundedRectangle(cornerRadius: 7)
                        .fill(LinearGradient(colors: [Color(red: 0.97, green: 0.94, blue: 0.88),
                                                       Color(red: 0.82, green: 0.79, blue: 0.72)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .padding(6)
                    if paired {
                        Image("CueIcon").resizable().frame(width: 46, height: 46)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    } else {
                        Image(systemName: "qrcode").font(.system(size: 37))
                            .foregroundStyle(Color(white: 0.13)).padding(9)
                            .background(.white, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .frame(width: 196, height: 125).position(x: 124, y: 76)
                Capsule().fill(LinearGradient(colors: [.gray, Color(white: 0.73), .gray], startPoint: .top, endPoint: .bottom))
                    .frame(width: 234, height: 7).position(x: 124, y: 141)
                ZStack {
                    RoundedRectangle(cornerRadius: 11).fill(Color(white: 0.13))
                    RoundedRectangle(cornerRadius: 11).strokeBorder(Color(white: 0.57), lineWidth: 1.5)
                    Capsule().fill(Color(white: 0.38)).frame(width: 13, height: 3).offset(y: -35)
                    Image(systemName: paired ? "link" : "viewfinder").font(.system(size: 24, weight: .medium))
                        .foregroundStyle(Color(white: 0.94))
                }
                .frame(width: 46, height: 88).rotationEffect(.degrees(6)).position(x: 230, y: 119)
            }
            .frame(width: 272, height: 172)
            .scaleEffect(scale).position(x: area.size.width / 2, y: area.size.height / 2)
        }.accessibilityHidden(true)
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
        label.text = "Scan the code on your Mac."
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
                else { self.label.text = "Allow camera access for Cue in Settings to scan a Mac code." }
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
                label.text = "Choose Pair phone on your Mac for a new code."
                continue
            }
            delivered = true
            receive(text)
            return
        }
    }
}
