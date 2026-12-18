import SwiftUI
import ComposeApp
import Combine
import CoreBluetooth

final class RingPanelModel: ObservableObject {
    @Published private(set) var reading = RingReadout()
    @Published private(set) var searched = false
    @Published private(set) var pairing = false
    @Published private(set) var repairing = false
    @Published private(set) var measuring = false
    @Published private(set) var signal: String?
    @Published private(set) var checkedAt: Date?
    @Published private(set) var message: String?
    @Published private(set) var update: RingFirmwareReading?
    private var panel: IndexRingPanel?

    init() {
        let prefs = UserDefaults.standard
        reading = RingReadout(id: prefs.string(forKey: "ring_paired"), name: prefs.string(forKey: "ring_paired_name"))
    }

    func start() {
        guard panel == nil else { return }
        IOSDelegate.shared.startRingServices()
        let bridge = IndexRingPanel()
        panel = bridge
        bridge.observeFirmware { [weak self] in self?.update = $0 }
        bridge.observe { [weak self] state in
            guard let self else { return }
            let prefs = UserDefaults.standard
            let id = state.pairedId
            let cacheKey = "voice.deviceDetails." + (id ?? "")
            var cached = id == nil ? [:] : prefs.dictionary(forKey: cacheKey) as? [String: String] ?? [:]
            if let firmware = state.firmware, !firmware.isEmpty { cached["firmware"] = firmware }
            if let serial = state.serial, !serial.isEmpty { cached["serial"] = serial }
            if id != nil && !cached.isEmpty && prefs.dictionary(forKey: cacheKey) as? [String: String] != cached {
                prefs.set(cached, forKey: cacheKey)
            }
            if id != self.reading.id { self.signal = nil; self.checkedAt = nil }
            self.reading = RingReadout(id: id, name: state.name ?? prefs.string(forKey: "ring_paired_name"),
                                       firmware: cached["firmware"], serial: cached["serial"], battery: state.battery,
                                       scanning: state.scanning, nearby: state.nearby.map { NearbyRingRow(id: $0.id, name: $0.name) })
        }
    }

    @MainActor func firmwareAction(install: Bool) {
        guard let id = reading.id else { return }
        start()
        let server = CloudSession.read()?.origin.absoluteString ?? JotringAccount.hostedOrigin
        if install { panel?.installFirmware(id: id, server: server) }
        else { panel?.checkFirmware(id: id, server: server) }
    }

    func close() { panel?.close(); panel = nil; measuring = false }

    func scan() {
        if CBManager.authorization == .denied || CBManager.authorization == .restricted {
            message = "Allow Bluetooth in iPhone Settings to find your ring."
            return
        }
        start()
        searched = true
        message = nil
        panel?.scan()
    }

    func pair(_ id: String) {
        guard !pairing, let panel else { return }
        pairing = true
        message = nil
        panel.pair(id: id) { [weak self] error in self?.pairing = false; self?.message = error }
    }

    func forget() {
        guard let id = reading.id, let panel, !repairing else { return }
        panel.forget(id: id)
        searched = false
        signal = nil
        checkedAt = nil
        message = "If the ring is still listed in Settings → Bluetooth, tap ⓘ and choose Forget This Device. Then wake the ring and scan here."
    }

    func repair() {
        guard let id = reading.id, let panel, !repairing else { return }
        repairing = true
        message = nil
        panel.repairSync(id: id) { [weak self] error in
            self?.repairing = false
            self?.message = error ?? "Recording sync restarted."
        }
    }

    func check() {
        guard let id = reading.id, !measuring, let panel else { return }
        measuring = true
        panel.checkSignal(id: id) { [weak self] result in
            guard let self else { return }
            self.measuring = false
            guard self.reading.id == id else { return }
            self.signal = result
            self.checkedAt = Date()
        }
    }
}

struct RingDetailsScreen: View {
    @StateObject private var model = RingPanelModel()
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationView {
            RingConsole(reading: model.reading, searching: model.searched, pairing: model.pairing,
                        measuring: model.measuring, signal: model.signal, checkedAt: model.checkedAt,
                        message: model.message, scan: model.scan, pair: model.pair, check: model.check,
                        repairing: model.repairing, repair: model.repair, forget: model.forget,
                        update: model.update?.ringId == model.reading.id ? model.update : nil,
                        firmwareAction: { model.firmwareAction(install: $0) })
                .navigationTitle("Your ring").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(model.pairing || model.repairing) } }
        }.navigationViewStyle(.stack).interactiveDismissDisabled(model.pairing || model.repairing)
            .onAppear { if let id = model.reading.id, !id.isEmpty { model.start() } }.onDisappear { model.close() }
    }
}

/// Observe completed groups for the paired ring independently of GATT transfers.
private final class RingClickRadio: NSObject, CBCentralManagerDelegate {
    let ring: UUID
    private var central: CBCentralManager!
    private var startupDeadline: DispatchWorkItem?
    private var lastCounter: UInt8?
    private var lastHeld = false
    private let startupPacket: (Bool, Int, Double) -> Bool
    private var settingsObserver: NSObjectProtocol?
    private var thermalObserver: NSObjectProtocol?
    private var scanningInForeground: Bool?
    private var controlsEnabled = UserDefaults.standard.bool(forKey: "mac.ringControls")
    private var sampled = false
    private var lastEpoch: UInt8?

    private var foreground: Bool
    private let published: (Int, Double) -> Void

    init(ring: UUID, foreground: Bool, startupPacket: @escaping (Bool, Int, Double) -> Bool, published: @escaping (Int, Double) -> Void) {
        self.foreground = foreground
        self.published = published
        self.startupPacket = startupPacket
        self.ring = ring
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
        settingsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard, queue: nil) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    let enabled = UserDefaults.standard.bool(forKey: "mac.ringControls")
                    guard enabled != self.controlsEnabled else { return }
                    self.controlsEnabled = enabled
                    self.scan()
                }
            }
        thermalObserver = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in self?.scan() }
    }

    func stop() {
        central.stopScan()
        central.delegate = nil
        if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) }
        allowTransfer("scanner stopped")
        if let settingsObserver { NotificationCenter.default.removeObserver(settingsObserver) }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if [.unauthorized, .unsupported, .poweredOff].contains(central.state) { allowTransfer("Bluetooth unavailable") }
        scanningInForeground = nil
        sampled = false
        lastEpoch = nil
        scan()
    }

    func setForeground(_ active: Bool) {
        if !active { allowTransfer("left foreground") }
        guard active != foreground else { return }
        foreground = active
        scan()
    }

    private func allowTransfer(_ reason: String) {
        startupDeadline?.cancel()
        startupDeadline = nil
        if IndexRadioStartup.shared.isWaiting { IndexRadioStartup.shared.setWaiting(waiting: false, reason: reason) }
    }

    private func scan() {
        guard central.state == .poweredOn else { return }
        guard controlsEnabled, ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else {
            if central.isScanning { central.stopScan() }
            scanningInForeground = nil
            sampled = false
            lastEpoch = nil
            allowTransfer("click scanner paused")
            return
        }
        guard scanningInForeground != foreground || !central.isScanning else { return }
        scanningInForeground = foreground
        if central.isScanning { central.stopScan() }
        let services = foreground ? nil : [CBUUID(string: "607B5C9B-3700-4E94-F44A-2DF900BCB0C3")]
        central.scanForPeripherals(withServices: services,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard peripheral.identifier == ring,
              let bytes = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              bytes.count == 8, bytes[0] == 0xea, bytes[1] == 0x0e else { return }
        let count = Int(bytes[7] & 3)
        let epoch = bytes[7] & 4
        let wasListening = sampled
        sampled = true
        let observed = Date().timeIntervalSince1970
        let held = bytes[7] & 0x20 != 0
        let changed = lastCounter != bytes[6] || lastHeld != held
        if foreground && count == 0 && changed && (held || lastCounter != nil) {
            PairedMac.shared.prepareClickConnection()
        }
        lastCounter = bytes[6]
        lastHeld = held
        if IndexRadioStartup.shared.isWaiting {
            let pending = startupPacket(held, Int(bytes[6]), observed)
            if changed {
                startupDeadline?.cancel()
                if held || pending {
                    let fallback = DispatchWorkItem { [weak self] in self?.allowTransfer("transfer fallback") }
                    startupDeadline = fallback
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.60, execute: fallback)
                }
            }
        }
        if count == 0 { lastEpoch = nil; return }
        guard epoch != lastEpoch else { return }
        lastEpoch = epoch
        defer { allowTransfer("final click broadcast") }
        guard wasListening else { return }
        published(Int(bytes[6]), observed)
        PairedMac.shared.receivedRingBroadcast(count: count, index: (Int(bytes[6]) + 255) & 255)
    }
}

final class RingHold: ObservableObject {
    static let shared = RingHold()
    private var transcribing = false
    private var activitySubscription: AnyCancellable?
    private var foregroundSubscription: AnyCancellable?

    private let captureChannel = KeyboardCaptureChannel(appID: Bundle.main.bundleIdentifier ?? "")
    private var activityRefresh: DispatchWorkItem?
    private let keyboardStore = UserDefaults(suiteName: "group." + (Bundle.main.bundleIdentifier ?? "") + ".dictation")

    private func reportCapture(_ activity: IndexCaptureActivity) {
        activityRefresh?.cancel()
        activityRefresh = nil
        let now = Date().timeIntervalSince1970
        let update = CaptureUpdate(activity: activity, sentAt: now,
                                   validUntil: activity == .recording || activity == .receiving ? evidence.validUntil : nil,
                                   holdStartedAt: evidence.holdStartedAt, dictationTarget: activity == .recording ? dictationTarget : nil)
        lastPublishedHold = update.holdStartedAt
        lastPublishedDeadline = update.validUntil
        if let data = try? JSONEncoder().encode(update) {
            captureChannel.publish(data)
            keyboardStore?.set(data, forKey: CaptureUpdate.keyboardKey)
        }
        PairedMac.shared.reportCapture(update)
        guard activity != .idle else { return }
        let refresh = DispatchWorkItem { [weak self] in self?.reportCapture(activity) }
        activityRefresh = refresh
        DispatchQueue.main.asyncAfter(deadline: .now() + CaptureUpdate.refreshInterval, execute: refresh)
    }

    func start() {
        guard activitySubscription == nil else { return }
        let speech = RingSpeech.shared
        activitySubscription = speech.$isTranscribing.sink { [weak self] active in
            guard let self else { return }
            self.transcribing = active
            if active, let id = speech.transcribingID {
                self.evidence.speechStarted(pressedAt: UserDefaults.standard.double(forKey: "voice.audio." + id))
            }
            self.refresh()
        }
        foregroundSubscription = NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .map { _ in true }
            .merge(with: NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification).map { _ in false })
            .sink { [weak self] active in
                self?.updateClickRadio(active: active)
                self?.monitor?.setForeground(active: active)
                self?.refresh()
            }
        observe(UserDefaults.standard.string(forKey: "ring_paired"))
    }

    @Published private(set) var dictationTarget: DictationTarget?
    private func previewTarget(at press: TimeInterval) {
        dictationTarget = nil
        // The keyboard samples focus every 0.4 s. Give it one sample past the
        // button press so a currently open field has a span covering that press.
        let delay = max(0, 0.45 - (Date().timeIntervalSince1970 - press))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.capture == .recording, self.evidence.holdStartedAt == press else { return }
            self.resolveTarget(at: press)
        }
    }
    private func resolveTarget(at press: TimeInterval) {
        let phone = keyboardStore?.data(forKey: "voice.keyboardFocus.v1")
            .flatMap { try? JSONDecoder().decode(FocusHistory.self, from: $0) }?
            .atPress(press, now: Date().timeIntervalSince1970, activeKeyboard: true)
        let local: DictationTarget = phone == nil ? .notebook : .iphone
        guard let key = PairedMac.shared.credential else {
            dictationTarget = local
            reportCapture(.recording)
            return
        }
        let probe = FocusProbe(annotationIntent: "preview", nonce: UUID(), pressedAt: press)
        guard let bytes = try? JSONEncoder().encode(probe) else { return }
        PairedMac.shared.send(bytes, credential: key) { [weak self] data in
            guard let self, self.capture == .recording, self.evidence.holdStartedAt == press,
                  PairedMac.shared.credential == key, let data,
                  let reply = try? JSONDecoder().decode(FocusReply.self, from: data), reply.nonce == probe.nonce else { return }
            self.dictationTarget = reply.pageAnnotation == true || reply.focus.map { macWins(phone: phone, mac: $0) } == true ? .mac : local
            self.reportCapture(.recording)
        }
    }
    private var lastPublishedHold: TimeInterval?
    private var lastPublishedDeadline: TimeInterval?
    @Published private(set) var capture = IndexCaptureActivity.idle
    private var clickRadio: RingClickRadio?
    private func updateClickRadio(active: Bool) {
        guard Bundle.main.object(forInfoDictionaryKey: "JotringClickBroadcastFirmware") as? String == "YES",
              let ring = observedID.flatMap(UUID.init(uuidString:)) else {
            clickRadio?.stop()
            clickRadio = nil
            return
        }
        if clickRadio?.ring != ring {
            clickRadio?.stop()
            clickRadio = RingClickRadio(ring: ring, foreground: active, startupPacket: { [weak self] held, counter, observed in
                self?.monitor?.startupPacket(held: held, nextCounter: Int32(counter), observed: observed) ?? true
            }) { [weak self] counter, observed in
                self?.monitor?.receivedRadioResult(nextCounter: Int32(counter), observed: observed)
            }
        } else {
            clickRadio?.setForeground(active)
        }
    }
    private var monitor: IndexCaptureMonitor?
    private var observedID: String?
    private var expiry: DispatchWorkItem?
    private var evidence = RingButtonEvidence()

    func observe(_ id: String?) {
        keyboardStore?.set(id, forKey: "voice.pairedRing")
        guard id != observedID else { return }
        monitor?.close()
        monitor = nil
        observedID = id
        updateClickRadio(active: UIApplication.shared.applicationState == .active)
        evidence = RingButtonEvidence()
        refresh()
        guard let id, !id.isEmpty else { return }
        let observer = IndexCaptureMonitor()
        monitor = observer
        observer.observe(id: id, keyboardActive: { [keyboardStore] in
            guard let data = keyboardStore?.data(forKey: "voice.keyboardFocus.v1"),
                  let end = (try? JSONDecoder().decode(FocusHistory.self, from: data))?.spans.last?.end else { return KotlinBoolean(bool: false) }
            return KotlinBoolean(bool: (0..<2).contains(Date().timeIntervalSince1970 - end))
        }, changed: { [weak self] flag, time, count in
            guard let self, self.observedID == id else { return }
            let now = Date().timeIntervalSince1970
            if self.evidence.receive(held: flag.boolValue, count: count.intValue, at: time.doubleValue, now: now) {
                self.refresh()
            }
        }, released: { [weak self] time, first, last, isClick in
            guard let self, self.observedID == id else { return }
            self.evidence.finish(at: time.doubleValue, first: first?.intValue, last: last?.intValue,
                                 now: Date().timeIntervalSince1970,
                                 expectsSpeech: !isClick.boolValue && RingSpeech.shared.isConfigured && !self.transcribing)
            self.refresh()
        }, audioProgress: { [weak self] time in
            guard let self, self.observedID == id else { return }
            if self.evidence.receiveAudioChunk(at: time.doubleValue, now: Date().timeIntervalSince1970) {
                self.refresh()
            }
        })
        observer.setForeground(active: UIApplication.shared.applicationState == .active)
    }

    private func refresh() {
        expiry?.cancel()
        expiry = nil
        let now = Date().timeIntervalSince1970
        let radio = evidence.activity(at: now)
        let next: IndexCaptureActivity = transcribing && radio != .recording ? .transcribing : radio
        let deadline = evidence.validUntil
        if next == .recording, let press = evidence.holdStartedAt,
           capture != next || press != lastPublishedHold { previewTarget(at: press) }
        if next != .recording { dictationTarget = nil }
        if capture != next {
            capture = next
            if next != .transcribing { IndexAgent().reportRingStatus(stage: next.rawValue, clip: nil) }
            reportCapture(next)
        } else if next == .recording && lastPublishedHold != evidence.holdStartedAt {
            IndexAgent().reportRingStatus(stage: next.rawValue, clip: nil)
            reportCapture(next)
        } else if let sent = lastPublishedDeadline, sent - now < 1, deadline > sent {
            reportCapture(next)
        }
        guard deadline > now else { return }
        let timeout = DispatchWorkItem { [weak self] in self?.refresh() }
        expiry = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + (deadline - now), execute: timeout)
    }
}

struct ContentView: View {
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var hold = RingHold.shared
    @AppStorage("ring_paired") private var ringID = ""
    @AppStorage("ring_paired_name") private var ringName = ""
    @ObservedObject private var speech = RingSpeech.shared

    @AppStorage("jotring.setup.step") private var setupStep: RingSetupStep = .initial

    private func resumeDictation() {
        VoiceDispatch.shared.drain()
        RingSpeech.shared.drain()
    }

    var body: some View {
        Group {
            switch setupStep {
            case .initial:
                Color.clear.onAppear {
                    if (!ringID.isEmpty && speech.isConfigured) || !Notebook.shared.entries.isEmpty {
                        setupStep = .finished
                    } else {
                        setupStep = JotringAccount.shared.session == nil ? .account : .calendar
                    }
                }
            case .account:
                JotringAccountView(continueSetup: { setupStep = .calendar })
            case .finished:
                NotebookView(notebook: .shared, ringName: ringName, paired: !ringID.isEmpty,
                             needsTranscriptionSetup: !speech.isConfigured,
                             settings: { VoicePanel(reopenSetup: { setupStep = JotringAccount.shared.session == nil ? .account : .calendar }) },
                             ring: { RingDetailsScreen() })
            case .calendar, .pair, .speech, .record:
                RingSetupView(step: $setupStep, paired: !ringID.isEmpty)
            }
        }
        .environment(\.indexCaptureActivity, hold.capture)
        .onAppear { hold.observe(ringID); resumeDictation() }
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                PairedMac.shared.check()
                await JotringAccount.shared.refresh()
                do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .jotringCloudChanged).debounce(for: .milliseconds(500), scheduler: RunLoop.main)) { _ in
            Task { await JotringAccount.shared.refresh() }
        }
        .onChange(of: phase) { if $0 == .background { PairedMac.shared.suspendChecks() } }
        .onChange(of: ringID) { id in hold.observe(id) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in resumeDictation() }
    }
}
