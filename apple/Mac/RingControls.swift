import AppKit
import OSLog
import ApplicationServices
import CryptoKit
import Network
import SwiftUI
import UniformTypeIdentifiers

struct MacClicks: Decodable {
    let type: String
    let phone: PhoneIdentity
    var wantsPageReceipt: Bool? = nil
    let count: Int
    let released: Double
}

struct RingActivityPreview: Decodable {
    let type: String
    let phone: PhoneIdentity
    var wantsPageReceipt: Bool? = nil
    let observed: Double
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
    var capturePage: (NSRunningApplication) async throws -> MacCapture = MacCapture.capture(in:)
    var savePage: ((MacCapture) throws -> String)?
    var hasRingPhone = false { didSet { if oldValue != hasRingPhone { refreshEdge() } } }
    private let universalSave = RingAction(kind: .preset(.savePage))

    func actions(for id: String, name: String) -> AppActions {
        var group = bindings.first { $0.id == id } ?? AppActions(id: id, appName: name, actions: [])
        let save = group.actions.first { $0.kind == .preset(.savePage) } ?? universalSave
        let primaryIsSave = group.actions.first?.kind == save.kind
        group.actions.removeAll { $0.kind == save.kind }
        group.actions.insert(save, at: group.actions.isEmpty || primaryIsSave ? 0 : 1)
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
    private var readingClicks: (phone: UUID, version: UUID)?
    private let gestureLog = Logger(subsystem: "app.jotring.mac", category: "RingGesture")
    private var contactPulse: UUID?
    private var contactOffer: UUID?
    private var earlySave: [UUID: Double] = [:]
    private var lastSingle: [UUID: Double] = [:]
    private var lastGestureReceipt: [UUID: Double] = [:]

    private var canPreviewSave: Bool {
        guard sessionAwake, Self.unlocked, !approvals.hasRequest, selection == nil,
              !capturingPage, !(activeOffer != nil && edgeMessage != nil && stage != .offered),
              let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier else { return false }
        return actions(for: id, name: app.localizedName ?? id).actions.first?.kind == .preset(.savePage)
    }

    func previewClicks(_ activity: RingActivityPreview, now: Date = Date()) -> Bool {
        let phone = activity.phone.id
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
        let annotationContact = activity.type == "ring.contact" && stage == .offered &&
            activeOffer.flatMap { offers[$0] }?.accepts(activity.observed, from: phone) == true
        guard (-0.25...6).contains(now.timeIntervalSince1970 - activity.observed),
              activity.observed > lastGestureReceipt[phone, default: 0],
              activity.observed >= focusSince.timeIntervalSince1970,
              canPreviewSave || (annotationContact && sessionAwake && Self.unlocked && !approvals.hasRequest) else { return false }
        switch activity.type {
        case "ring.contact":
            guard readingClicks == nil else { return true }
            let pulse = UUID()
            contactPulse = pulse
            contactOffer = annotationContact ? activeOffer : nil
            gestureLog.info("Showing first ring contact")
            refreshEdge()
            DispatchQueue.main.asyncAfter(deadline: .now() + (annotationContact ? 3.25 : 0.75)) { [weak self] in
                guard let self, self.contactPulse == pulse else { return }
                self.contactPulse = nil
                self.refreshEdge()
            }
            return true
        case "ring.twoPresses":
            // A shortcut, palette choice or permission decision must use the final gesture.
            guard !approvalsEnabled, !inspecting, savePage != nil,
                  let front = NSWorkspace.shared.frontmostApplication, let id = front.bundleIdentifier,
                  actions(for: id, name: front.localizedName ?? id).actions.count == 1 else { return false }
            let clicks = MacClicks(type: "ring.clicks", phone: activity.phone, count: 2, released: activity.observed)
            guard accept(clicks, now: now) else { return false }
            earlySave[phone] = clicks.released
            gestureLog.info("Started sole save action on second press")
            return true
        case "ring.activity": break
        default: return false
        }
        if let readingClicks { return readingClicks.phone == phone }
        let version = UUID()
        gestureLog.info("Showing ring activity")
        readingClicks = (phone, version)
        refreshEdge()
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.readingClicks?.version == version else { return }
            self.readingClicks = nil
            self.showMessage("Double-click wasn’t confirmed. Try again.", seconds: 3)
        }
        return true
    }

    func clearPageOffers() { contactPulse = nil; readingClicks = nil; captureEpoch = UUID(); savingGesture.removeAll(); offers.removeAll(); activeOffer = nil; edgeMessage = nil; refreshEdge() }

    private func endPagePrompt() {
        contactPulse = nil
        readingClicks = nil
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
        readingClicks = nil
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
        if update.activity != .idle, abs(now - update.sentAt) < CaptureUpdate.lifetime, readingClicks?.phone == phone {
            readingClicks = nil
            refreshEdge()
        }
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
    private var observations: [(NotificationCenter, NSObjectProtocol)] = []
    private var inspecting = false
    private var edgeRefreshPending = false
    private var sessionAwake = true
    @Published var showsEdge: Bool {
        didSet { defaults.set(showsEdge, forKey: "ring.showsEdge"); closePalette() }
    }
    private let palette = RingPalette()
    private var selection: (app: String, pid: pid_t, phone: UUID, index: Int, opened: Date, expires: Date)?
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
        if readingClicks != nil { message = EdgeStatus(text: "Reading ring…", style: .progress) }
        else if contactPulse != nil, activeOffer != nil, contactOffer == activeOffer, stage == .offered {
            message = EdgeStatus(text: "Ring active…", style: .progress)
        } else { message = edgeMessage }
        palette.show(group, selected: selection?.index, expanded: inspecting || selection != nil, message: message, contact: contactPulse != nil, toggle: { [weak self] in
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
    }
    static var unlocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session["kCGSSessionOnConsoleKey"] as? Bool == true else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool != true
    }
    func accept(_ clicks: MacClicks, now: Date = Date()) -> Bool {
        let release = Date(timeIntervalSince1970: clicks.released)
        let maximumAge: TimeInterval = approvals.hasRequest ? 4 : 6
        let age = now.timeIntervalSince(release)
        let phone = clicks.phone.id
        if clicks.count == 2 && earlySave[phone] == clicks.released && (-0.25...12).contains(age) { return true }
        guard (1...3).contains(clicks.count), (-0.25...12).contains(age),
              clicks.released > seen[phone, default: 0] else { return false }
        if clicks.count == 1 && clicks.released <= lastSingle[phone, default: 0] { return false }
        gestureLog.info("Confirmed click count \(clicks.count, privacy: .public), release age \(Int(age * 1000), privacy: .public) ms")
        let wasReading = readingClicks?.phone == phone
        if wasReading { readingClicks = nil; refreshEdge() }
        lastGestureReceipt[phone] = now.timeIntervalSince1970
        guard age <= maximumAge else {
            if wasReading || (clicks.count == 2 && release >= focusSince && canPreviewSave) {
                showMessage("Gesture arrived too late. Double-click again.", seconds: 4)
            }
            return false
        }
        if clicks.count == 1 {
            guard release >= focusSince, canPreviewSave else { return false }
            lastSingle[phone] = clicks.released
            showMessage("One click received. Double-click to save.", seconds: 3)
            return true
        }
        seen[clicks.phone.id] = clicks.released
        guard Self.unlocked, release > paletteClosed else { return false }
        if let handled = approvals.handle(count: clicks.count, released: release) { return handled }
        guard release >= focusSince, let front = NSWorkspace.shared.frontmostApplication,
              let id = front.bundleIdentifier else {
            showMessage("The active app changed. Double-click again.", seconds: 4)
            return false
        }
        let group = actions(for: id, name: front.localizedName ?? id)
        if let active = selection {
            guard active.phone == clicks.phone.id, active.pid == front.processIdentifier, active.app == id,
                  release >= active.opened, now < active.expires, palette.visible else { return false }
            if clicks.count == 2 {
                closePalette()
                return perform(group.actions[active.index].kind, in: front, phone: clicks.phone.id, gesture: clicks.released)
            }
        } else if clicks.count == 2 { if inspecting { closePalette() }; return perform(group.actions[0].kind, in: front, phone: clicks.phone.id, gesture: clicks.released) }
        guard group.actions.count > 1 else { return false }
        let index = ((selection?.index ?? 0) + 1) % group.actions.count
        selection = (id, front.processIdentifier, clicks.phone.id, index, now, now.addingTimeInterval(10))
        refreshEdge()
        paletteExpiry?.cancel()
        let expiry = DispatchWorkItem { [weak self] in self?.closePalette() }
        paletteExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: expiry)
        return true
    }
    private func perform(_ action: RingActionKind, in app: NSRunningApplication, phone: UUID? = nil, gesture: Double? = nil) -> Bool {
        do {
            switch action {
            case .preset(.savePage):
                guard let savePage else { throw RingActionError("Open Jotring and sign in to save to Notes.") }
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
            case .preset(let preset): try preset.perform(in: app)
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
    override func animationResizeTime(_ newFrame: NSRect) -> TimeInterval { 0.14 }
}

private final class EdgeHost: NSHostingView<RingEdgeView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class RingPalette {
    private var panel: EdgePanel?
    var visible: Bool { panel?.isVisible == true && panel?.occlusionState.contains(.visible) == true }
    func close() { panel?.orderOut(nil); panel = nil }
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
        window.setFrame(NSRect(x: rect.maxX - size.width - 4, y: (rect.midY - size.height / 2).rounded(),
                               width: size.width, height: size.height), display: true,
                        animate: message == nil && window.isVisible && window.frame.size != size && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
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
                        }
                        Divider()
                        Text(group.actions.count > 1 ? "2 clicks to run   ·   3 to cycle" : "2 clicks to run")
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
