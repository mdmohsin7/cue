import UIKit
import CoreBluetooth
import notify

private final class KeyboardInputView: UIInputView, UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}

/// The ring reports capture state during a hold. These marks indicate that state;
/// their heights don't represent audio levels.
private final class RingCaptureStrip: UIView {
    private let title = UILabel()
    private static let heights: [CGFloat] = [7, 12, 17, 20, 15, 10, 6]
    private let marks = heights.map { _ in UIView() }
    private var activity = IndexCaptureActivity.idle

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        layer.cornerRadius = 14
        layer.cornerCurve = .continuous
        clipsToBounds = true
        title.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .semibold))
        title.textColor = .label
        title.adjustsFontForContentSizeCategory = true
        title.lineBreakMode = .byTruncatingTail
        title.translatesAutoresizingMaskIntoConstraints = false
        addSubview(title)
        let motif = UIStackView(arrangedSubviews: marks)
        motif.alignment = .center
        motif.spacing = 3
        motif.translatesAutoresizingMaskIntoConstraints = false
        addSubview(motif)
        for (i, mark) in marks.enumerated() {
            mark.layer.cornerRadius = 1.5
            mark.widthAnchor.constraint(equalToConstant: 3).isActive = true
            mark.heightAnchor.constraint(equalToConstant: Self.heights[i]).isActive = true
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: motif.leadingAnchor, constant: -8),
            motif.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -13),
            motif.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(updateMarks),
            name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("Programmatic keyboard") }

    func show(_ next: IndexCaptureActivity, target: DictationTarget? = nil) {
        let label = next == .recording ? target?.label ?? next.label : next.label
        guard next != activity || title.text != label else { return }
        activity = next
        isHidden = next == .idle
        title.text = label
        accessibilityLabel = label
        let recording = next == .recording
        backgroundColor = recording ? UIColor.systemRed.withAlphaComponent(0.12) : .tertiarySystemFill
        for mark in marks { mark.backgroundColor = recording ? .systemRed : .secondaryLabel }
        updateMarks()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateMarks()
    }

    @objc private func updateMarks() {
        for (i, mark) in marks.enumerated() {
            mark.layer.removeAnimation(forKey: "capture")
            let waveform = activity == .recording
            let restingHeight = Self.heights[i]
            mark.transform = waveform ? .identity : CGAffineTransform(scaleX: 1, y: 3 / restingHeight)
            guard activity != .idle, window != nil, !UIAccessibility.isReduceMotionEnabled else { continue }
            let motion = CABasicAnimation(keyPath: waveform ? "transform.scale.y" : "opacity")
            motion.fromValue = waveform ? 0.52 : 0.35
            motion.toValue = 1
            motion.duration = waveform ? 0.46 : 0.6
            motion.timeOffset = Double(i) * (waveform ? 0.14 : 0.10)
            motion.autoreverses = true
            motion.repeatCount = .infinity
            motion.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            mark.layer.add(motion, forKey: "capture")
        }
    }
}

final class Keyboard: UIInputViewController, CBCentralManagerDelegate {
    private var scanner: CBCentralManager?
    private var pairedRing: UUID?
    private var directCandidate = RingHoldCandidate()
    private var directDown = false
    private var directUntil = 0.0
    private var directRelease = 0.0
    private var sawDirectIdle = true
    private var hostReceiving = false

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        #if DEBUG
        NSLog("JotringCaptureTiming keyboard Bluetooth state %ld", central.state.rawValue)
        #endif
        guard central === scanner, central.state == .poweredOn else { return }
        let service = CBUUID(string: "607B5C9B-3700-4E94-F44A-2DF900BCB0C3")
        central.scanForPeripherals(withServices: [service], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === scanner, peripheral.identifier == pairedRing,
              let bytes = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              bytes.count >= 8 else { return }
        let now = Date().timeIntervalSince1970
        let held = bytes[7] & 0x20 != 0
        if held {
            if hostReceiving {
                directCandidate = RingHoldCandidate()
                sawDirectIdle = false
                return
            }
            guard sawDirectIdle || directDown else { return }
            guard directDown || directCandidate.observe(count: Int(bytes[6]), at: now) != nil else { return }
            sawDirectIdle = false
            directUntil = now + 6
            guard !directDown else { return }
            directDown = true
            directRelease = 0
        } else {
            directCandidate = RingHoldCandidate()
            sawDirectIdle = true
            guard directDown else { return }
            directDown = false
            directUntil = 0
            directRelease = now
        }
        #if DEBUG
        NSLog("JotringCaptureTiming direct keyboard button %@ %.3f", held ? "down" : "up", now)
        #endif
        refresh(force: false)
    }

    private let stack = UIStackView()
    private let captureChannel = KeyboardCaptureChannel(appID: String((Bundle.main.bundleIdentifier ?? "").dropLast(".keyboard".count)))
    private var captureToken: Int32 = -1
    private var recordingTarget: DictationTarget?
    private var pushedCapture: CaptureUpdate?
    private var timer: Timer?
    private var keys: [String] = []
    private enum ToolbarState: Equatable {
        case idle, recording, receiving, transcribing, pendingList, needsAccess
        case issue(String)
        case offer(slot: String, preview: String)
    }
    private var displayedState: ToolbarState?
    private let captureStrip = RingCaptureStrip()
    private let insertButton = UIButton(type: .system)
    private var pressedOffer: String?
    private var token = UUID()
    private var history = FocusHistory()
    private let historyKey = "voice.keyboardFocus.v1"
    private var after: String?
    private var selection: String?
    private var changed = 0.0
    private var document: UUID?
    private var baseline: String?
    private lazy var store = UserDefaults(suiteName: "group." + String((Bundle.main.bundleIdentifier ?? "").dropLast(".keyboard".count)) + ".dictation")
    private let typing = TypingKeys(frame: .zero)
    private let toolbar = UIStackView()
    private let historyButton = UIButton(type: .system)
    private let statusLabel = UILabel()
    private let waveform = UIImageView(image: UIImage(systemName: "waveform"))
    private let spacer = UIView()
    private let completions = UIStackView()
    private let checker = UITextChecker()
    private var completionPrefix: String?
    private var completionDocument: UUID?
    private var completionBefore: String?
    private var completionAfter: String?
    private var candidateAtTouchDown: String?
    private var hasCandidates = false
    private let list = UIStackView()
    private let historyPane = UIView()
    private let emptyHistory = UILabel()
    private let scroll = UIScrollView()
    private var showingHistory = false
    override func loadView() {
        inputView = KeyboardInputView(frame: .zero, inputViewStyle: .keyboard)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGray5
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        toolbar.alignment = .center
        toolbar.spacing = 8
        historyButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.setHistoryVisible(!self.showingHistory)
        }, for: .touchUpInside)
        historyButton.tintColor = .secondaryLabel
        toolbar.isLayoutMarginsRelativeArrangement = true
        toolbar.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 9, bottom: 0, trailing: 1)
        historyButton.widthAnchor.constraint(equalToConstant: 44).isActive = true
        waveform.contentMode = .scaleAspectFit
        waveform.tintColor = .secondaryLabel
        waveform.preferredSymbolConfiguration = .init(pointSize: 15, weight: .medium)
        waveform.widthAnchor.constraint(equalToConstant: 20).isActive = true
        toolbar.addArrangedSubview(waveform)
        toolbar.addArrangedSubview(captureStrip)
        captureStrip.heightAnchor.constraint(equalTo: toolbar.heightAnchor, constant: -4).isActive = true
        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.textColor = .secondaryLabel
        statusLabel.lineBreakMode = .byTruncatingTail
        toolbar.addArrangedSubview(statusLabel)
        var config = UIButton.Configuration.tinted()
        config.cornerStyle = .capsule
        config.baseForegroundColor = .label
        config.image = UIImage(systemName: "text.insert")
        config.imagePadding = 5
        config.titleLineBreakMode = .byTruncatingTail
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
        insertButton.configuration = config
        insertButton.contentHorizontalAlignment = .leading
        insertButton.accessibilityHint = "Insert at the current cursor"
        insertButton.isHidden = true
        insertButton.addAction(UIAction { [weak self] _ in self?.pressedOffer = self?.offeredSlot }, for: .touchDown)
        insertButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            defer { self.pressedOffer = nil }
            guard let slot = self.offeredSlot, self.pressedOffer == nil || self.pressedOffer == slot else { return }
            self.insertPending(slot)
        }, for: .touchUpInside)
        toolbar.addArrangedSubview(insertButton)
        completions.distribution = .fillEqually
        completions.spacing = 2
        completions.isHidden = true
        for _ in 0..<3 {
            let candidate = UIButton(type: .system)
            candidate.tintColor = .label
            candidate.titleLabel?.font = .systemFont(ofSize: 16)
            candidate.titleLabel?.lineBreakMode = .byTruncatingTail
            candidate.accessibilityHint = "Complete the word at the cursor"
            candidate.addAction(UIAction { [weak self, weak candidate] _ in
                self?.candidateAtTouchDown = candidate?.currentTitle
            }, for: .touchDown)
            candidate.addAction(UIAction { [weak self, weak candidate] _ in
                guard let self, let word = candidate?.currentTitle else { return }
                defer { self.candidateAtTouchDown = nil }
                if self.candidateAtTouchDown == nil || self.candidateAtTouchDown == word { self.complete(word) }
            }, for: .touchUpInside)
            candidate.addAction(UIAction { [weak self] _ in self?.candidateAtTouchDown = nil },
                                for: [.touchCancel, .touchUpOutside])
            completions.addArrangedSubview(candidate)
        }
        toolbar.addArrangedSubview(completions)
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        toolbar.addArrangedSubview(spacer)
        toolbar.addArrangedSubview(historyButton)
        if needsInputModeSwitchKey {
            let globe = UIButton(type: .system)
            globe.setImage(UIImage(systemName: "globe"), for: .normal)
            globe.tintColor = .label
            globe.accessibilityLabel = "Next keyboard"
            globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
            toolbar.addArrangedSubview(globe)
            globe.widthAnchor.constraint(equalToConstant: 44).isActive = true
        }
        stack.addArrangedSubview(toolbar)
        toolbar.heightAnchor.constraint(equalToConstant: 38).isActive = true
        // The keys always size this row. The history pane overlays the same rectangle.
        let body = UIView()
        stack.addArrangedSubview(body)
        for pane in [typing, historyPane] {
            pane.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(pane)
            NSLayoutConstraint.activate([
                pane.topAnchor.constraint(equalTo: body.topAnchor),
                pane.bottomAnchor.constraint(equalTo: body.bottomAnchor),
                pane.leadingAnchor.constraint(equalTo: body.leadingAnchor),
                pane.trailingAnchor.constraint(equalTo: body.trailingAnchor)
            ])
        }
        scroll.translatesAutoresizingMaskIntoConstraints = false
        historyPane.addSubview(scroll)
        emptyHistory.text = "No pending dictations"
        emptyHistory.font = .preferredFont(forTextStyle: .body)
        emptyHistory.adjustsFontForContentSizeCategory = true
        emptyHistory.textColor = .secondaryLabel
        emptyHistory.textAlignment = .center
        emptyHistory.numberOfLines = 0
        emptyHistory.translatesAutoresizingMaskIntoConstraints = false
        historyPane.addSubview(emptyHistory)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: historyPane.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: historyPane.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: historyPane.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: historyPane.trailingAnchor),
            emptyHistory.centerYAnchor.constraint(equalTo: historyPane.centerYAnchor),
            emptyHistory.leadingAnchor.constraint(equalTo: historyPane.leadingAnchor, constant: 12),
            emptyHistory.trailingAnchor.constraint(equalTo: historyPane.trailingAnchor, constant: -12)
        ])
        list.axis = .vertical
        list.spacing = 5
        list.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(list)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -4),
            stack.topAnchor.constraint(equalTo: safe.topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -4),
            list.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            list.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            list.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            list.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor)
        ])
        typing.insert = { [weak self] text in
            guard let self else { return }
            self.typing.applyCase(before: (self.baseline ?? "") + text,
                                  capitalization: self.textDocumentProxy.autocapitalizationType)
            self.textDocumentProxy.insertText(text)
            self.updateFocus()
        }
        typing.moveCursor = { [weak self] offset in
            guard let self else { return }
            self.textDocumentProxy.adjustTextPosition(byCharacterOffset: offset)
            self.updateFocus()
        }
        typing.backspace = { [weak self] in
            guard let self else { return }
            self.textDocumentProxy.deleteBackward()
            self.updateFocus()
            self.typing.followContext(self.textDocumentProxy)
        }
        historyPane.isHidden = true
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        typing.showsCharacterPreviews = store?.object(forKey: "voice.keyPreviews") as? Bool ?? true
        completionPrefix = nil
        hasCandidates = false
        typing.reset(for: textDocumentProxy)
        showingHistory = false
        render(hasFullAccess ? .idle : .needsAccess)
        typing.isHidden = false
        historyPane.isHidden = true
        updateHistoryButton()
        updateToolbarVisibility()
    }

    private func updateHistoryButton() {
        historyButton.setImage(UIImage(systemName: showingHistory ? "keyboard" : "clock.arrow.circlepath"), for: .normal)
        historyButton.accessibilityLabel = showingHistory ? "Back to keyboard" : "Pending dictations"
    }

    private func setHistoryVisible(_ visible: Bool) {
        showingHistory = visible
        typing.isHidden = visible
        historyPane.isHidden = !visible
        updateHistoryButton()
        refresh(force: true)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let data = store?.data(forKey: historyKey), let saved = try? JSONDecoder().decode(FocusHistory.self, from: data) { history = saved }
        if hasFullAccess {
            if captureToken == -1 {
                var token: Int32 = -1
                if notify_register_dispatch(captureChannel.notification, &token, .main, { [weak self] eventToken in
                    guard let self, eventToken == self.captureToken else { return }
                    self.receiveCapture()
                }) == NOTIFY_STATUS_OK { captureToken = token }
            }
            pushedCapture = captureChannel.latest()
            #if DEBUG
            NSLog("JotringCaptureTiming keyboard Bluetooth allowed %d ring configured %d", CBManager.authorization == .allowedAlways, store?.string(forKey: "voice.pairedRing") != nil)
            #endif
            if let id = store?.string(forKey: "voice.pairedRing").flatMap(UUID.init(uuidString:)),
               CBManager.authorization == .allowedAlways {
                pairedRing = id
                scanner = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
            }
        }
        refresh(force: true, resetFocus: true)
        timer?.invalidate()
        let heartbeat = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in self?.refresh(force: false) }
        RunLoop.main.add(heartbeat, forMode: .common)
        timer = heartbeat
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if captureToken != -1 { notify_cancel(captureToken); captureToken = -1 }
        if scanner?.isScanning == true { scanner?.stopScan() }
        scanner?.delegate = nil
        scanner = nil
        pairedRing = nil
        directUntil = 0
        directDown = false
        directRelease = 0
        directCandidate = RingHoldCandidate()
        sawDirectIdle = true
        hostReceiving = false
        pushedCapture = nil
        typing.stopDeleting()
        render(.idle)
        timer?.invalidate()
        timer = nil
    }
    // UIKit can return nil for this Objective-C getter as the host detaches.
    // Reading its nonoptional Swift UUID directly would trap before we could check it.
    private func identifier(of proxy: UITextDocumentProxy) -> UUID? {
        (proxy as? NSObject)?.value(forKey: #keyPath(UITextDocumentProxy.documentIdentifier)) as? UUID
    }

    @discardableResult
    private func updateFocus(reset: Bool = false) -> Bool {
        let proxy = textDocumentProxy
        guard let id = identifier(of: proxy) else {
            document = nil
            updateCompletions(prefix: nil)
            return false
        }
        let now = Date().timeIntervalSince1970
        let before = proxy.documentContextBeforeInput
        let next = proxy.documentContextAfterInput
        let selected = proxy.selectedText
        if reset || document != id || baseline != before || after != next || selection != selected {
            typing.followContext(proxy)
            token = UUID(); changed = now
            document = id; baseline = before; after = next; selection = selected
        }
        completionDocument = id
        completionBefore = before
        completionAfter = next
        updateCompletions(prefix: wordPrefix(in: proxy, before: before, after: next))
        history.observe(token: token, at: now, activity: changed)
        if let data = try? JSONEncoder().encode(history) { store?.set(data, forKey: historyKey) }
        return true
    }
    private func wordPrefix(in proxy: UITextDocumentProxy, before: String?, after: String?) -> String? {
        guard !showingHistory, proxy.autocorrectionType != .no,
              proxy.isSecureTextEntry != true, proxy.selectedText?.isEmpty != false,
              [.default, .asciiCapable].contains(proxy.keyboardType ?? .default),
              let before, after?.first?.isLetter != true else { return nil }
        // This layout is English. Complete only a whole alphabetic prefix at a word boundary.
        let suffix = before.suffix(25).reversed().prefix { $0.isASCII && $0.isLetter }
        guard (2...24).contains(suffix.count) else { return nil }
        let prefix = String(suffix.reversed())
        if let previous = before.dropLast(prefix.count).last, !previous.isWhitespace && !"([{“\"".contains(previous) { return nil }
        return prefix
    }

    private func updateCompletions(prefix: String?) {
        guard prefix != completionPrefix else { return }
        completionPrefix = prefix
        var words: [String] = []
        if let prefix {
            let range = NSRange(location: 0, length: prefix.utf16.count)
            words = (checker.completions(forPartialWordRange: range, in: prefix, language: "en_US") ?? [])
                .filter { $0.count > prefix.count && $0.lowercased().hasPrefix(prefix.lowercased()) }
        }
        hasCandidates = !words.isEmpty
        for (i, view) in completions.arrangedSubviews.enumerated() {
            guard let button = view as? UIButton else { continue }
            button.setTitle(i < words.count ? words[i] : nil, for: .normal)
            button.isHidden = i >= words.count
        }
        updateToolbarVisibility()
    }

    private func complete(_ word: String) {
        let proxy = textDocumentProxy
        guard let prefix = completionPrefix, let id = completionDocument, id == identifier(of: proxy),
              completionBefore == proxy.documentContextBeforeInput, completionAfter == proxy.documentContextAfterInput,
              wordPrefix(in: proxy, before: completionBefore, after: completionAfter) == prefix,
              word.lowercased().hasPrefix(prefix.lowercased()), word.count > prefix.count else { return }
        let tail = String(word.dropFirst(prefix.count))
        proxy.insertText((prefix == prefix.uppercased() ? tail.uppercased() : tail) + ((completionAfter ?? "").isEmpty ? " " : ""))
        updateFocus()
    }

    private func updateToolbarVisibility() {
        let suggesting = displayedState == .idle && hasCandidates && !showingHistory
        completions.isHidden = !suggesting
        let capturing = displayedState == .recording || displayedState == .receiving || displayedState == .transcribing
        spacer.isHidden = suggesting || capturing
        waveform.isHidden = displayedState != .idle || suggesting
        statusLabel.isHidden = capturing || suggesting || offeredSlot != nil
    }

    private var offeredSlot: String? {
        if case let .offer(slot, _) = displayedState { return slot }
        return nil
    }

    private func insertPending(_ slot: String) {
        guard hasFullAccess, identifier(of: textDocumentProxy) != nil,
              let data = store?.data(forKey: slot), let note = try? JSONDecoder().decode(Utterance.self, from: data) else { return }
        textDocumentProxy.insertText(note.text)
        store?.removeObject(forKey: slot)
        typing.followContext(textDocumentProxy)
        setHistoryVisible(false)
    }

    private func render(_ state: ToolbarState) {
        if state == .recording { captureStrip.show(.recording, target: recordingTarget) }
        guard state != displayedState else { return }
        #if DEBUG
        if displayedState == .recording {
            NSLog("JotringCaptureTiming keyboard left recording %.3f", Date().timeIntervalSince1970)
        }
        #endif
        #if DEBUG
        if state == .recording || state == .receiving || state == .transcribing || state == .idle {
            NSLog("JotringCaptureTiming keyboard stage %@ %.3f", String(describing: state), Date().timeIntervalSince1970)
        }
        #endif
        displayedState = state
        switch state {
        case .recording: break
        case .receiving: captureStrip.show(.receiving)
        case .transcribing: captureStrip.show(.transcribing)
        default: captureStrip.show(.idle)
        }
        insertButton.isHidden = offeredSlot == nil
        updateToolbarVisibility()
        switch state {
        case .idle: statusLabel.text = "Hold ring to dictate"
        case .recording, .receiving, .transcribing: break
        case .pendingList: statusLabel.text = "Pending dictations"
        case .needsAccess: statusLabel.text = "Allow Full Access to receive dictation"
        case .issue(let text): statusLabel.text = text
        case .offer(_, let preview):
            insertButton.configuration?.title = "Insert “" + preview + "”"
        }
    }

    private func receiveCapture() {
        guard hasFullAccess, let update = captureChannel.latest() else { return }
        pushedCapture = update
        refresh(force: false)
    }

    private func refresh(force: Bool, resetFocus: Bool = false) {
        guard updateFocus(reset: resetFocus) else {
            render(hasFullAccess ? .idle : .needsAccess)
            return
        }
        let rows = (store?.dictionaryRepresentation() ?? [:]).compactMap { k,v -> (String,Utterance)? in
            guard k.hasPrefix("voice.out."), let d = v as? Data, let note = try? JSONDecoder().decode(Utterance.self,from:d) else {return nil}
            return (k,note)
        }.sorted { $0.1.time < $1.1.time }
        let now = Date().timeIntervalSince1970
        if let (k,n) = rows.first(where: { $0.1.matchesKeyboard(token, history: history, now: now) }),
           document == identifier(of: textDocumentProxy), baseline == textDocumentProxy.documentContextBeforeInput {
            textDocumentProxy.insertText(n.text)
            store?.removeObject(forKey:k)
            baseline = textDocumentProxy.documentContextBeforeInput
            typing.followContext(textDocumentProxy)
            refresh(force:true)
            return
        }
        let visible = rows.reversed()
        let stored = store?.data(forKey: CaptureUpdate.keyboardKey)
            .flatMap { try? JSONDecoder().decode(CaptureUpdate.self, from: $0) }
        let latest = [pushedCapture, stored].compactMap { $0 }.max { $0.sentAt < $1.sentAt }
        let host = latest?.current(at: now) ?? .idle
        recordingTarget = host == .recording ? latest?.dictationTarget : nil
        hostReceiving = host == .receiving || host == .transcribing
        if hostReceiving {
            directCandidate = RingHoldCandidate()
            directUntil = 0
            directDown = false
        }
        var activity = latest?.keyboardActivity(at: now, observedRelease: directRelease) ?? .idle
        if !hostReceiving && directDown && now < directUntil {
            activity = .recording

        }
        if host == .transcribing { directRelease = 0 }
        if !hasFullAccess { render(.needsAccess) }
        else if activity == .recording { render(.recording) }
        else if activity == .receiving { render(.receiving) }
        else if activity == .transcribing { render(.transcribing) }
        else if showingHistory { render(.pendingList) }
        else if let (slot, note) = visible.first, (0..<600).contains(now - note.time) {
            let preview = note.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            render(.offer(slot: slot, preview: String(preview.prefix(80))))
        } else if let issue = store?.dictionary(forKey: "voice.keyboardIssue"),
                  let time = issue["time"] as? Double, (0..<8).contains(now - time),
                  let message = issue["message"] as? String {
            render(.issue(message))
        } else { render(.idle) }
        guard showingHistory else { return }
        let next = visible.map { $0.0 }
        guard force || next != keys else { return }
        keys = next
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        emptyHistory.isHidden = !rows.isEmpty
        scroll.isHidden = rows.isEmpty
        for (slot, note) in visible {
            let button = UIButton(type: .system)
            var config = UIButton.Configuration.tinted()
            config.title = note.text
            config.baseForegroundColor = .label
            config.titleLineBreakMode = .byTruncatingTail
            button.configuration = config
            button.contentHorizontalAlignment = .leading
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            button.accessibilityHint = "Insert at the cursor"
            button.addAction(UIAction { [weak self] _ in
                self?.insertPending(slot)
            }, for: .touchUpInside)
            list.addArrangedSubview(button)
        }
    }
}
