import AppKit
import OSLog
import ApplicationServices
import CryptoKit
import Network
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

enum MacRingCommand: String, Decodable {
    case cycle, activate, favorite

    var clickCount: Int {
        switch self {
        case .cycle: return 1
        case .activate: return 2
        case .favorite: return 3
        }
    }
}

struct MacClicks: Decodable {
    let type: String
    let phone: PhoneIdentity
    var wantsPageReceipt: Bool? = nil
    var count: Int? = nil // Older phones send the confirmed count.
    var command: MacRingCommand? = nil
    let released: Double
    var collectionStart: Int? = nil
    var sentAt: Double? = nil
}

struct RingActivityPreview: Decodable {
    let type: String
    let phone: PhoneIdentity
    var wantsPageReceipt: Bool? = nil
    let observed: Double
    var collectionStart: Int? = nil
    var evidence: String? = nil
    var collectionCount: Int? = nil
    var sentAt: Double? = nil
}

private struct LegacyShortcutBinding: Codable, Identifiable {
    let id: String
    let appName: String
    let shortcut: String
}

enum EdgeStatusStyle {
    case progress, recording, incomingAudio, success, info
    var highlightsRing: Bool { self == .recording || self == .incomingAudio }
}

struct EdgeStatus {
    let text: String
    let style: EdgeStatusStyle
}

final class RingControls: ObservableObject {
    var sendPreset: (RingPreset, NSRunningApplication) throws -> Void = { try $0.perform(in: $1) }
    var capturePage: (NSRunningApplication) async throws -> MacCapture = MacCapture.capture(in:)
    var savePage: ((MacCapture) throws -> String)?
    var hasRingPhone = false { didSet { if oldValue != hasRingPhone { refreshEdge() } } }
    private let universalSave = RingAction(id: UUID(uuidString: "26E10F3D-C86B-405C-B973-42BA6DB13EC8")!, kind: .preset(.savePage))

    func actions(for id: String, name: String) -> AppActions {
        var group = bindings.first { $0.id == id } ?? AppActions(id: id, appName: name, actions: [])
        if let save = group.actions.first(where: { $0.kind == .preset(.savePage) }) {
            group.actions.removeAll { $0.kind == save.kind && $0.id != save.id }
        } else {
            group.actions.append(universalSave)
        }
        return group
    }
    enum CommentResult { case added, unavailable, retry }
    var annotatePage: ((String, String, String) -> CommentResult)?
    private var savingGesture: [UUID: Double] = [:]
    private var offers: [UUID: PageAnnotationOffer] = [:] {
        didSet {
            if let data = try? JSONEncoder().encode(offers) { defaults.set(data, forKey: "ring.pageOffers.v1") }
        }
    }
    func isSaving(phone: UUID, gesture: Double) -> Bool { savingGesture[phone] == gesture }
    func forgetOffers(from phone: UUID) {
        receipts.removeValue(forKey: phone)
        lastCollection.removeValue(forKey: phone)
        seen.removeValue(forKey: phone)
        savingGesture.removeValue(forKey: phone)
        offers = offers.filter { $0.value.phone != phone }
    }
    private enum AnnotationStage: Int { case offered, incomingAudio, recording, receiving, transcribing }
    private var activeOffer: UUID?
    private var stage = AnnotationStage.offered
    private var latestActivity = -Double.infinity
    private var previewPress: Double?
    private(set) var edgeMessage: EdgeStatus?
    private var messageID = UUID()
    private var captureEpoch = UUID()
    private var capturingPage = false
    private let gestureLog = Logger(subsystem: "app.jotring.mac", category: "RingGesture")
    private var contactPulse: UUID?
    private var contactOffer: UUID?
    private var canExplainSingle: Bool {
        guard sessionAwake, Self.unlocked, !approvals.hasRequest, selection == nil,
              !capturingPage, !(activeOffer != nil && edgeMessage != nil && stage != .offered),
              let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier else { return false }
        let group = actions(for: id, name: app.localizedName ?? id)
        return group.actions.count == 1 && group.actions[0].kind == .preset(.savePage)
    }

    func previewClicks(_ activity: RingActivityPreview, now: Date = Date()) -> Bool {
        let phone = activity.phone.id
        if activity.type == "ring.firmwareClicks" {
            guard let count = activity.collectionCount, (1...3).contains(count),
                  let end = activity.collectionStart, (0...255).contains(end),
                  (-0.25...2).contains(now.timeIntervalSince1970 - activity.observed),
                  activity.observed >= focusSince.timeIntervalSince1970,
                  sessionAwake, Self.unlocked, !approvals.hasRequest else { return false }
            let clicks = MacClicks(type: "ring.clicks", phone: activity.phone, count: count,
                                  released: activity.observed, collectionStart: end)
            return accept(clicks, now: now, fromRadio: true)
        }
        if activity.type == "ring.pickerStep" || activity.type == "ring.broadcastStep" {
            guard sessionAwake, Self.unlocked, !approvals.hasRequest,
                  var active = selection, !active.usesFinalCounts, active.phone == phone, active.expires > now,
                  palette.visible, NSWorkspace.shared.frontmostApplication?.processIdentifier == active.pid,
                  (-0.25...6).contains(now.timeIntervalSince1970 - activity.observed),
                  let previous = seen[phone], activity.observed >= previous,
                  let last = lastCollection[phone], let reported = activity.collectionStart else { return false }
            let expected = ((active.previewCollections.last ?? last) + 1) & 65535
            // The advertisement carries only the low byte. It must describe exactly
            // the next collection after a confirmed command or a contiguous preview.
            let broadcast = activity.type == "ring.broadcastStep"
            guard reported == (broadcast ? expected & 255 : expected),
                  active.previewCollections.count < 8 else { return false }
            active.previewCollections.append(expected)
            selection = active
            renderEdge()
            gestureLog.info("Picker highlight from \(activity.type, privacy: .public) for collection \(expected, privacy: .public)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self, self.selection?.phone == phone,
                      self.selection?.previewCollections.contains(expected) == true else { return }
                self.selection?.previewCollections.removeAll()
                self.renderEdge()
            }
            return true
        }
        if activity.type == "ring.followUpAudio" {
            guard sessionAwake, Self.unlocked, !approvals.hasRequest, let activeOffer,
                  let offer = offers[activeOffer], offer.phone == phone, stage.rawValue <= AnnotationStage.recording.rawValue,
                  seen[phone] == activity.observed, (0...7).contains(offer.opened - activity.observed),
                  (0...FocusHistory.maxAge).contains(now.timeIntervalSince1970 - offer.opened) else { return false }
            // A chunk proves audio arrived. Only a button observation establishes
            // whether the ring is still held; leave subsequent recording updates eligible.
            showStage(stage == .recording ? .recording : .incomingAudio)
            return true
        }
        guard activity.type == "ring.contact", stage == .offered, let activeOffer,
              offers[activeOffer]?.accepts(activity.observed, from: phone) == true,
              (-0.25...6).contains(now.timeIntervalSince1970 - activity.observed),
              activity.observed >= focusSince.timeIntervalSince1970, sessionAwake,
              Self.unlocked, !approvals.hasRequest else { return false }
        let pulse = UUID()
        contactPulse = pulse
        contactOffer = activeOffer
        refreshEdge()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.25) { [weak self] in
            guard let self, self.contactPulse == pulse else { return }
            self.contactPulse = nil
            self.refreshEdge()
        }
        return true
    }

    func clearPageOffers() { contactPulse = nil; captureEpoch = UUID(); savingGesture.removeAll(); offers.removeAll(); activeOffer = nil; edgeMessage = nil; refreshEdge() }

    private func endPagePrompt() {
        contactPulse = nil
        let now = Date().timeIntervalSince1970
        for (token, offer) in offers where offer.closed == nil { offers[token]?.closed = now }
        activeOffer = nil
        edgeMessage = nil
    }

    func savedCaptureID(phone: UUID, gesture: Double) -> String? {
        offers.values.first { $0.phone == phone && $0.gesture == gesture }?.noteID
    }

    func offerAnnotation(noteID: String, phone: UUID, gesture: Double? = nil) {
        let now = Date().timeIntervalSince1970
        // A phone may resolve the recording after the user has already saved another tab.
        offers = offers.filter { now - $0.value.opened <= 30 * 86400 }
        for (token, previous) in offers where previous.phone == phone && previous.closed == nil {
            offers[token]?.closed = now
        }
        let offer = PageAnnotationOffer(noteID: noteID, phone: phone, opened: now, gesture: gesture)
        offers[offer.token] = offer
        activeOffer = offer.token
        stage = .offered
        previewPress = nil
        latestActivity = -.infinity
        showMessage("Saved · Hold to add a note", style: .success, seconds: PageAnnotationOffer.window)
    }

    private func showStage(_ next: AnnotationStage) {
        guard next.rawValue >= stage.rawValue else { return }
        contactPulse = nil
        if stage != next { gestureLog.info("Annotation stage \(next.rawValue, privacy: .public)") }
        stage = next
        switch next {
        case .offered: break
        case .incomingAudio: showMessage("Receiving your note…", style: .incomingAudio, seconds: CaptureUpdate.lifetime)
        case .recording: showMessage("Recording your note…", style: .recording, seconds: CaptureUpdate.lifetime)
        case .receiving: showMessage("Processing your note…", style: .progress, seconds: FocusHistory.maxAge)
        case .transcribing: showMessage("Transcribing your note…", style: .progress, seconds: FocusHistory.maxAge)
        }
    }

    func annotationActivity(_ update: CaptureUpdate, from phone: UUID) {
        let now = Date().timeIntervalSince1970
        guard let activeOffer, let offer = offers[activeOffer], offer.phone == phone,
              update.sentAt >= offer.opened, abs(now - update.sentAt) < CaptureUpdate.lifetime,
              update.sentAt > latestActivity else { return }
        if let press = update.holdStartedAt {
            guard offer.accepts(press, from: phone) || (previewPress == press && offer.closed == nil) else { return }
            if let previewPress, previewPress != press { return }
        }
        switch update.activity {
        case .recording:
            guard update.holdStartedAt != nil || previewPress != nil else { return }
            if let press = update.holdStartedAt { previewPress = press }
            showStage(.recording)
        case .receiving:
            guard stage != .offered else { return }
            showStage(.receiving)
        case .idle:
            // A gap in radio observations is not a release. The recording badge has
            // its own expiry if the paired phone stops reporting altogether.
            return
        case .transcribing:
            guard stage != .offered else { return }
            showStage(.transcribing)
        }
        latestActivity = update.sentAt
    }

    func annotationFocus(phone: UUID, press: Double, intent: String) -> FocusSpan? {
        let now = Date().timeIntervalSince1970
        guard sessionAwake, Self.unlocked, (0...FocusHistory.maxAge).contains(now - press),
              ["preview", "claim"].contains(intent) else { return nil }
        guard var offer = offers.values.filter({ $0.completedRecording == nil && $0.accepts(press, from: phone) }).max(by: { $0.opened < $1.opened }) else { return nil }
        if offer.token == activeOffer {
            if intent == "preview" { previewPress = press; showStage(.recording) }
            else { showStage(.receiving) }
        }
        if intent == "claim" {
            offer.press = press
            offers[offer.token] = offer
        }
        return FocusSpan(token: offer.token, start: press, end: press, activity: press)
    }

    func attach(_ note: Utterance, from phone: UUID) -> Bool {
        guard let token = note.field, offers[token]?.press == note.time else { return false }
        return attach(PageCommentPacket(recordingID: note.id, words: note.text, pressedAt: note.time, token: token), from: phone) == .added
    }

    func attach(_ packet: PageCommentPacket, from phone: UUID) -> CommentResult {
        let offer = packet.token.flatMap { offers[$0] } ?? offers.values.first {
            packet.token == nil && $0.phone == phone && packet.gesture != nil && $0.gesture == packet.gesture
        }
        guard var offer, offer.accepts(packet.pressedAt, from: phone) else { return .unavailable }
        if let completed = offer.completedRecording { return completed == packet.recordingID ? .added : .unavailable }
        let token = offer.token
        let receipt = token.uuidString + "/" + packet.recordingID
        let result = annotatePage?(offer.noteID, packet.words, receipt) ?? .retry
        guard result == .added else { return result }
        offer.completedRecording = packet.recordingID
        offer.press = packet.pressedAt
        offers[token] = offer
        if activeOffer == token {
            activeOffer = nil
            gestureLog.info("Saved spoken annotation")
            showMessage("Note added", style: .success, seconds: 3)
        }
        return .added
    }

    private func showMessage(_ text: String, style: EdgeStatusStyle = .info, seconds: Double? = nil) {
        feedback = text
        edgeMessage = EdgeStatus(text: text, style: style)
        let version = UUID()
        messageID = version
        refreshEdge()
        guard let seconds else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.messageID == version else { return }
            if style.highlightsRing, self.activeOffer != nil {
                self.showMessage("Waiting for ring…", seconds: FocusHistory.maxAge)
            } else {
                self.edgeMessage = nil
                self.refreshEdge()
            }
        }
    }

    private let shortcutsTool: URL
    private let defaults: UserDefaults
    private let approvals = AgentApprovalServer()
    private var focusSince = Date()
    private var seen: [UUID: Double] = [:]
    private var lastCollection: [UUID: Int] = [:]
    private var observations: [(NotificationCenter, NSObjectProtocol)] = []
    private var inspecting = false
    private var edgeRefreshPending = false
    private var sessionAwake = true
    @Published var showsEdge: Bool {
        didSet { defaults.set(showsEdge, forKey: "ring.showsEdge"); closePalette() }
    }
    private let palette = RingPalette()
    private struct PickerSelection {
        let app: String
        let pid: pid_t
        let phone: UUID
        let index: Int
        var expires: Date
        var presentedAt: Date?
        var previewCollections: [Int] = []
        var usesFinalCounts = false
        var awaitingBondedConfirmation: Set<Int> = []
    }
    // The radio reports the low byte of the same collection the transfer reports
    // in full. It cannot wrap in this short interval with a 350 ms gesture gap.
    private struct ClickReceipt {
        let end: Int
        let count: Int
        let radio: Bool
        let at: Date
        let accepted: Bool
    }
    private var receipts: [UUID: [ClickReceipt]] = [:]
    private var selection: PickerSelection?
    #if JOTRING_MAC_CHECK
    var presentedPickerIndex: Int? { palette.visible && selection?.presentedAt != nil ? selection?.index : nil }
    var visiblePickerIndex: Int? { palette.displayedIndex }
    #endif
    private var paletteExpiry: DispatchWorkItem?
    private var paletteClosed = Date.distantPast
    @Published private(set) var bindings: [AppActions]
    @Published var feedback = ""
    @Published var approvalsEnabled: Bool {
        didSet {
            defaults.set(approvalsEnabled, forKey: "ring.approvals")
            if approvalsEnabled { startApprovals() } else { approvals.stop() }
        }
    }
    init(defaults: UserDefaults, shortcutsTool: URL = URL(fileURLWithPath: "/usr/bin/shortcuts")) {
        self.shortcutsTool = shortcutsTool
        self.defaults = defaults
        if let data = defaults.data(forKey: "ring.pageOffers.v1"),
           let saved = try? JSONDecoder().decode([UUID: PageAnnotationOffer].self, from: data) {
            offers = saved.filter { Date().timeIntervalSince1970 - $0.value.opened <= 30 * 86400 }
        }
        showsEdge = defaults.object(forKey: "ring.showsEdge") as? Bool ?? (defaults === UserDefaults.standard)
        if let data = defaults.data(forKey: "ring.actions") {
            bindings = (try? JSONDecoder().decode([AppActions].self, from: data)) ?? []
        } else {
            let old = defaults.data(forKey: "ring.shortcuts").flatMap { try? JSONDecoder().decode([LegacyShortcutBinding].self, from: $0) } ?? []
            bindings = old.map { AppActions(id: $0.id, appName: $0.appName, actions: [.init(kind: .appleShortcut($0.shortcut))]) }
        }
        approvalsEnabled = defaults.bool(forKey: "ring.approvals")
        let workspace = NSWorkspace.shared.notificationCenter
        for (center, name) in [(workspace, NSWorkspace.didActivateApplicationNotification),
                               (workspace, NSWorkspace.activeSpaceDidChangeNotification),
                               (NotificationCenter.default, NSApplication.didChangeScreenParametersNotification)] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                if name != NSApplication.didChangeScreenParametersNotification { self?.endPagePrompt() }
                self?.focusSince = Date()
                self?.closePalette()
            }
            observations.append((center, token))
        }
        approvals.canPresent = { [weak self] in self?.selection == nil }
        approvals.presentationChanged = { [weak self] in self?.closePalette() }
        if approvalsEnabled { startApprovals() }
        refreshEdge()
    }
    deinit { for (center, token) in observations { center.removeObserver(token) } }
    private func startApprovals() {
        approvals.start { [weak self] text in self?.feedback = text }
    }
    func copyHookSettings() {
        guard let url = Bundle.main.url(forResource: "jotring_permission", withExtension: "py") else {
            feedback = "The permission hook is missing from this build."
            return
        }
        let path = "'" + url.path.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
        let hook: [String: Any] = ["type": "command", "command": "python3 " + path, "timeout": 50]
        let settings = ["hooks": ["PermissionRequest": [["matcher": "*", "hooks": [hook]]]]]
        guard let data = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        feedback = "Copied Claude Code hook settings."
    }
    func resetFocus(awake: Bool = true) { if !awake { endPagePrompt() }; sessionAwake = awake; focusSince = Date(); closePalette(); approvals.dismiss() }
    func save(app: String, name: String, action: RingAction) {
        if let i = bindings.firstIndex(where: { $0.id == app }) {
            if action.kind == .preset(.savePage), bindings[i].tripleTap == universalSave.id { bindings[i].tripleTap = action.id }
            if let j = bindings[i].actions.firstIndex(where: { $0.id == action.id }) { bindings[i].actions[j] = action }
            else { bindings[i].actions.append(action) }
        } else {
            bindings.append(.init(id: app, appName: name, actions: [action]))
            bindings.sort { $0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending }
        }
        persist()
    }
    func remove(_ app: String, action: UUID) {
        guard let i = bindings.firstIndex(where: { $0.id == app }) else { return }
        if bindings[i].tripleTap == action { bindings[i].tripleTap = nil }
        bindings[i].actions.removeAll { $0.id == action }
        if bindings[i].actions.isEmpty { bindings.remove(at: i) }
        persist()
    }
    func makeFirst(_ app: String, action: UUID) {
        guard let i = bindings.firstIndex(where: { $0.id == app }),
              let j = bindings[i].actions.firstIndex(where: { $0.id == action }) else { return }
        let item = bindings[i].actions.remove(at: j)
        bindings[i].actions.insert(item, at: 0)
        persist()
    }
    func setTripleTap(_ app: String, action: UUID?) {
        guard let i = bindings.firstIndex(where: { $0.id == app }) else { return }
        bindings[i].tripleTap = action
        persist()
    }

    func mediaRoutingState(for phone: UUID) -> RingMacState {
        guard sessionAwake, Self.unlocked else { return .asleep }
        if approvals.hasRequest { return .approval }
        if let until = pickerDeadline(for: phone), until > Date().timeIntervalSince1970 { return .picker }
        let input: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .mouseMoved, .scrollWheel]
        return input.contains {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < 60
        } ? .active : .idle
    }

    func pickerDeadline(for phone: UUID) -> Double? {
        guard let selection, selection.phone == phone else { return nil }
        return selection.expires.timeIntervalSince1970
    }

    private func persist() {
        closePalette()
        if let data = try? JSONEncoder().encode(bindings) { defaults.set(data, forKey: "ring.actions") }
    }
    private func closePalette() {
        paletteExpiry?.cancel()
        if selection != nil { paletteClosed = Date() }
        selection = nil
        inspecting = false
        refreshEdge()
    }
    private func refreshEdge() {
        // Measuring a second hosting view inside a SwiftUI update re-enters its layout graph.
        guard !edgeRefreshPending else { return }
        edgeRefreshPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.edgeRefreshPending = false
            self.renderEdge()
        }
    }
    private func renderEdge() {
        guard sessionAwake, Self.unlocked, !approvals.hasRequest,
              let app = NSWorkspace.shared.frontmostApplication, app.activationPolicy != .prohibited,
              let id = app.bundleIdentifier else { palette.close(); return }
        let group = actions(for: id, name: app.localizedName ?? id)
        guard selection != nil || (showsEdge && (hasRingPhone || !bindings.isEmpty || edgeMessage != nil)) else { palette.close(); return }
        let pid = app.processIdentifier
        let message: EdgeStatus?
        if contactPulse != nil, activeOffer != nil, contactOffer == activeOffer, stage == .offered {
            message = EdgeStatus(text: "Ring active…", style: .progress)
        } else { message = edgeMessage }
        let highlighted = selection.map { ($0.index + $0.previewCollections.count) % group.actions.count }
        palette.show(group, selected: highlighted, expanded: inspecting || selection != nil, message: message, contact: contactPulse != nil, toggle: { [weak self] in
            guard let self, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            if self.selection != nil { self.closePalette() }
            else { self.inspecting.toggle(); self.refreshEdge() }
        }, run: { [weak self] action in
            guard let self, Self.unlocked, !self.approvals.hasRequest,
                  let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier == pid,
                  let saved = self.actions(for: id, name: group.appName).actions.first(where: { $0.id == action.id }) else { return }
            self.closePalette()
            _ = self.perform(saved.kind, in: front)
        })
        if selection?.pid == pid, palette.orderedOnScreen, selection?.presentedAt == nil {
            selection?.presentedAt = Date()
        }
    }
    static var unlocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session["kCGSSessionOnConsoleKey"] as? Bool == true else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool != true
    }
    func accept(_ clicks: MacClicks, now: Date = Date(), fromRadio: Bool = false) -> Bool {
        let release = Date(timeIntervalSince1970: clicks.released)
        let maximumAge: TimeInterval = approvals.hasRequest ? 4 : 6
        let age = now.timeIntervalSince(release)
        let phone = clicks.phone.id
        let command: MacRingCommand
        switch (clicks.type, clicks.command, clicks.count) {
        case ("ring.command", let explicit?, nil): command = explicit
        case ("ring.clicks", nil, 1): command = .cycle
        case ("ring.clicks", nil, 2): command = .activate
        case ("ring.clicks", nil, 3): command = .favorite
        default: return false
        }
        let collection = clicks.collectionStart.flatMap { (0...65535).contains($0) ? $0 : nil }
        var recent = (receipts[phone] ?? []).filter { now.timeIntervalSince($0.at) < 12 }
        if let collection, let prior = recent.last(where: { $0.end == (collection & 255) }) {
            if prior.radio || fromRadio {
                guard prior.radio, !fromRadio, prior.count == command.clickCount, prior.accepted else { return false }
                if selection?.phone == phone { selection?.awaitingBondedConfirmation.remove(prior.end) }
                return true
            }
        }
        if fromRadio {
            guard !approvals.hasRequest, let collection else { return false }
            if let prior = recent.last {
                let distance = (collection - prior.end) & 255
                guard (1..<128).contains(distance) else { return false }
            }
            // The advertisement identifies the bonded peripheral but does not
            // authenticate its contents. Privileged actions use the bonded transfer.
            guard radioCanHandle(command, phone: phone) else { return false }
        } else if let collection, let prior = recent.last, prior.radio,
                  ((collection - prior.end) & 255) >= 128 {
            return false
        }
        guard (-0.25...maximumAge).contains(age), sessionAwake, Self.unlocked, release > paletteClosed else { return false }
        let handled = apply(command, clicks: clicks, fromRadio: fromRadio, now: now)
        if let collection, handled || seen[phone] == clicks.released {
            recent.append(ClickReceipt(end: collection & 255, count: command.clickCount, radio: fromRadio,
                                       at: now, accepted: handled))
            receipts[phone] = recent
        }
        return handled
    }

    private func radioCanHandle(_ command: MacRingCommand, phone: UUID) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication, let id = front.bundleIdentifier else { return false }
        let group = actions(for: id, name: front.localizedName ?? id)
        switch command {
        case .cycle: return selection?.phone == phone
        case .activate:
            if selection == nil && group.actions.count > 1 { return true }
            let index = selection?.index ?? 0
            guard group.actions.indices.contains(index) else { return false }
            return group.actions[index].kind.allowsRadioGesture
        case .favorite:
            return group.actions.first(where: { $0.id == group.tripleTap })?.kind.allowsRadioGesture == true
        }
    }

    private func apply(_ command: MacRingCommand, clicks: MacClicks, fromRadio: Bool, now: Date) -> Bool {
        let phone = clicks.phone.id
        let release = Date(timeIntervalSince1970: clicks.released)
        let age = now.timeIntervalSince(release)
        if let previous = seen[phone] {
            guard clicks.released >= previous else { return false }
            if clicks.released == previous {
                // The ring sometimes reports releases with whole-second precision.
                guard let last = lastCollection[phone], let next = clicks.collectionStart,
                      (0...65535).contains(next), (1..<32768).contains((next - last) & 65535) else { return false }
            }
        }
        seen[phone] = clicks.released
        lastCollection[phone] = clicks.collectionStart.flatMap { (0...65535).contains($0) ? $0 : nil }
        gestureLog.info("Phone command radio=\(fromRadio, privacy: .public) \(command.rawValue, privacy: .public), release age \(Int(age * 1000), privacy: .public) ms")
        if !fromRadio, let handled = approvals.handle(count: command.clickCount, released: release) { return handled }
        guard release >= focusSince, let front = NSWorkspace.shared.frontmostApplication,
              let id = front.bundleIdentifier else {
            showMessage("The active app changed. Double-click again.", seconds: 4)
            return false
        }
        let group = actions(for: id, name: front.localizedName ?? id)
        if let active = selection {
            guard active.phone == phone, active.pid == front.processIdentifier, active.app == id,
                  now < active.expires, palette.visible else { return false }
        }
        let index: Int
        switch command {
        case .cycle:
            guard let active = selection else {
                guard canExplainSingle else { return false }
                showMessage("One click received. Double-click to save.", seconds: 3)
                return true
            }
            index = (active.index + 1) % group.actions.count
        case .activate:
            if let active = selection {
                guard let shown = active.presentedAt else { return false }
                // Some rings round releases to the second. Reject only releases
                // that are known to predate this highlight.
                let latestRelease = clicks.released.rounded(.down) == clicks.released
                    ? release.addingTimeInterval(1) : release
                let action = group.actions[active.index]
                guard latestRelease >= shown,
                      action.kind.allowsRadioGesture || active.awaitingBondedConfirmation.isEmpty else { return false }
                closePalette()
                let handled = perform(action.kind, in: front, phone: phone, gesture: clicks.released, fromRadio: fromRadio)
                gestureLog.info("Picker dispatched index=\(active.index, privacy: .public) collection=\(clicks.collectionStart ?? -1, privacy: .public) handled=\(handled, privacy: .public)")
                return handled
            }
            if group.actions.count == 1 {
                if inspecting { closePalette() }
                return perform(group.actions[0].kind, in: front, phone: phone, gesture: clicks.released, fromRadio: fromRadio)
            }
            index = 0
        case .favorite:
            guard let action = group.actions.first(where: { $0.id == group.tripleTap }) else { return false }
            closePalette()
            return perform(action.kind, in: front, phone: phone, gesture: clicks.released, fromRadio: fromRadio)
        }
        var remaining: [Int] = []
        if command == .cycle, let confirmed = clicks.collectionStart,
           let previews = selection?.previewCollections, let match = previews.firstIndex(of: confirmed) {
            remaining = Array(previews.suffix(from: match + 1))
        }
        let usesFinalCounts = fromRadio || selection?.usesFinalCounts == true
        var awaiting = selection?.awaitingBondedConfirmation ?? []
        if fromRadio, let end = clicks.collectionStart { awaiting.insert(end & 255) }
        selection = PickerSelection(app: id, pid: front.processIdentifier, phone: phone, index: index,
                                    expires: now.addingTimeInterval(10), previewCollections: remaining,
                                    usesFinalCounts: usesFinalCounts, awaitingBondedConfirmation: awaiting)
        renderEdge()
        renewPickerDeadline(now: now)
        return true
    }
    private func renewPickerDeadline(now: Date) {
        selection?.expires = now.addingTimeInterval(10)
        paletteExpiry?.cancel()
        let expiry = DispatchWorkItem { [weak self] in
            self?.gestureLog.info("Picker closed after ten seconds of inactivity")
            self?.closePalette()
        }
        paletteExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: expiry)
    }
    private func perform(_ action: RingActionKind, in app: NSRunningApplication, phone: UUID? = nil, gesture: Double? = nil, fromRadio: Bool = false) -> Bool {
        guard !fromRadio || action.allowsRadioGesture else { return false }
        do {
            switch action {
            case .preset(.savePage):
                guard let savePage else { throw RingActionError("Open Cue and sign in to save to Notes.") }
                guard !capturingPage else { return false }
                activeOffer = nil
                capturingPage = true
                if let phone { savingGesture[phone] = gesture }
                showMessage("Saving…", style: .progress)
                let epoch = captureEpoch
                Task { @MainActor in
                    defer { capturingPage = false }
                    do {
                        let page = try await capturePage(app)
                        guard epoch == captureEpoch, sessionAwake, Self.unlocked else { return }
                        let id = try savePage(page)
                        gestureLog.info("Saved note locally")
                        if let phone { offerAnnotation(noteID: id, phone: phone, gesture: gesture) }
                        else { showMessage("Saved to Notes", style: .success, seconds: 3) }
                    } catch { showMessage(error.localizedDescription, seconds: 6) }
                }
                return true
            case .preset(let preset): try sendPreset(preset, app)
            case .keyboard(let key): try RingKey.send(code: key.code, flags: key.flags, to: app)
            case .appleShortcut(let name): return runAppleShortcut(name)
            case .script(_, let source):
                Task { @MainActor in
                    do {
                        _ = try await ActionProgram.output(URL(fileURLWithPath: "/usr/bin/osascript"), ["-"], input: source)
                        feedback = "Ran “\(action.title)”."
                    } catch { feedback = error.localizedDescription }
                }
                return true
            }
            feedback = "Sent “\(action.title)” to \(app.localizedName ?? "the active app")."
            return true
        } catch { showMessage(error.localizedDescription, seconds: 6); return false }
    }
    private func runAppleShortcut(_ name: String) -> Bool {
        let process = Process()
        process.executableURL = shortcutsTool
        process.arguments = ["run", name]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] completed in
            DispatchQueue.main.async {
                self?.feedback = completed.terminationStatus == 0 ? "Ran “\(name)”." : "Couldn’t run “\(name)”. Check its name and permissions in Shortcuts."
            }
        }
        do { try process.run(); return true }
        catch { feedback = error.localizedDescription; return false }
    }
}

private final class EdgePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class EdgeHost: NSHostingView<RingEdgeView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class RingPalette {
    private var panel: EdgePanel?
    private var expandedLastTime = false
    private(set) var displayedIndex: Int?
    var orderedOnScreen: Bool { panel?.isVisible == true }
    var visible: Bool { orderedOnScreen && panel?.occlusionState.contains(.visible) == true }
    func close() { panel?.orderOut(nil); panel = nil; expandedLastTime = false; displayedIndex = nil }
    deinit { panel?.orderOut(nil) }

    func show(_ group: AppActions, selected: Int?, expanded: Bool, message: EdgeStatus?, contact: Bool,
              toggle: @escaping () -> Void, run: @escaping (RingAction) -> Void) {
        let window = panel ?? EdgePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                        backing: .buffered, defer: false)
        window.identifier = .init("JotringRingEdge")
        window.level = .floating
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let rect = screen?.visibleFrame else { close(); return }
        let content = RingEdgeView(group: group, selected: selected, expanded: expanded, message: message, contact: contact, toggle: toggle, run: run)
        let view: EdgeHost
        if let existing = window.contentView as? EdgeHost {
            view = existing
            view.rootView = content
            view.invalidateIntrinsicContentSize()
        } else {
            view = EdgeHost(rootView: content)
            window.contentView = view
        }
        let size = view.fittingSize
        let frame = NSRect(x: rect.maxX - size.width - 4, y: (rect.midY - size.height / 2).rounded(),
                           width: size.width, height: size.height)
        if frame != window.frame { window.setFrame(frame, display: true) }
        if expanded && !expandedLastTime && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            view.wantsLayer = true
            let reveal = CABasicAnimation(keyPath: "opacity")
            reveal.fromValue = 0.35
            reveal.toValue = 1
            reveal.duration = 0.12
            view.layer?.add(reveal, forKey: "openPicker")
        }
        displayedIndex = expanded ? selected : nil
        expandedLastTime = expanded
        panel = window
        window.orderFrontRegardless()
    }
}

struct RingEdgeView: View {
    let group: AppActions
    let selected: Int?
    let expanded: Bool
    var message: EdgeStatus? = nil
    var contact = false
    private var ringHighlighted: Bool { contact || message?.style.highlightsRing == true }
    let toggle: () -> Void
    let run: (RingAction) -> Void
    var body: some View {
        HStack(spacing: 6) {
            if let message, !expanded {
                HStack(spacing: 7) {
                    switch message.style {
                    case .progress: ProgressView().controlSize(.small)
                    case .incomingAudio: Image(systemName: "waveform").foregroundStyle(IndexStyle.accent)
                    case .recording: Image(systemName: "waveform").foregroundStyle(.orange)
                    case .success: Image(systemName: "checkmark.circle")
                    case .info: Image(systemName: "info.circle")
                    }
                    Text(message.text).font(.callout.weight(.medium)).lineLimit(3)
                }.padding(.horizontal, 11).padding(.vertical, 8)
                    .frame(maxWidth: 248).fixedSize(horizontal: true, vertical: true)
                    .background(edgeBackground(radius: 10))
                    .accessibilityElement(children: .combine)
            }
            Group {
                if expanded {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        AppActionIcon(id: group.id, size: 20)
                        Text(group.appName).font(.headline)
                        Spacer()
                        Button(action: toggle) { Image(systemName: "chevron.right").frame(width: 24, height: 24) }
                            .buttonStyle(DeskRowStyle()).accessibilityLabel("Collapse ring actions")
                    }.padding(10)
                    Divider()
                    if group.actions.isEmpty {
                        Text("No ring actions for this app").font(.callout).foregroundStyle(.secondary).padding(12)
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView {
                                VStack(spacing: 2) {
                                    ForEach(Array(group.actions.enumerated()), id: \.element.id) { index, item in
                                        Button { run(item) } label: {
                                            HStack(spacing: 9) {
                                                Image(systemName: item.kind.icon).frame(width: 17)
                                                Text(item.kind.title).lineLimit(2)
                                                Spacer()
                                                if index == (selected ?? 0) { Image(systemName: "circle.inset.filled").font(.caption2) }
                                            }.padding(.horizontal, 9).frame(minHeight: 33)
                                            .background(index == (selected ?? 0) ? Color.primary.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
                                            .contentShape(Rectangle())
                                        }.buttonStyle(DeskRowStyle()).id(item.id)
                                    }
                                }.padding(5)
                            }.frame(height: CGFloat(min(6, group.actions.count)) * 36 + 10)
                            .onAppear { if let i = selected { proxy.scrollTo(group.actions[i].id, anchor: .center) } }
                            .onChange(of: selected) { i in if let i { proxy.scrollTo(group.actions[i].id, anchor: .center) } }
                        }
                        Divider()
                        Text(group.actions.count > 1 ? "Tap for next · Double-tap to run" : "2 clicks to run")
                            .font(.caption).foregroundStyle(.secondary).padding(10)
                    }
                }.frame(width: 224)
            } else {
                Button(action: toggle) {
                    VStack(spacing: 5) {
                        AppActionIcon(id: group.id, size: 19)
                        Capsule().fill(ringHighlighted ? IndexStyle.accent : Color.white)
                            .frame(width: ringHighlighted ? 21 : 9, height: ringHighlighted ? 4 : 2)
                            .frame(height: 4)
                    }.frame(width: 32, height: 43).contentShape(Rectangle())
                }.buttonStyle(DeskRowStyle()).accessibilityLabel("Show ring actions for " + group.appName)
                    .help("Ring actions for " + group.appName)
            }
            }.background(edgeBackground(radius: expanded ? 13 : 11))
        }.foregroundStyle(.white).environment(\.colorScheme, .dark)
    }

    private func edgeBackground(radius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: radius).fill(Color(white: 0.12).opacity(0.97))
            .overlay { RoundedRectangle(cornerRadius: radius).strokeBorder(.white.opacity(0.18)) }
    }
}

struct AppActionIcon: View {
    let id: String
    let size: CGFloat
    var body: some View {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: size, height: size)
        } else {
            Image(systemName: "app").resizable().scaledToFit().frame(width: size, height: size)
        }
    }
}
