import Foundation
import AVFoundation
import UserNotifications
import Combine
import CryptoKit

@MainActor final class ChatAlerts {
    static let shared = ChatAlerts()
    private let center = UNUserNotificationCenter.current()
    private var revision = UUID()

    static func prefix(_ session: CloudSession) -> String { "jotring.chat.reminder." + session.generation + "." }

    func requestPermission() async -> Bool {
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            return (try? await center.requestAuthorization(options: [.alert, .sound])) == true
        }
        return [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus)
    }

    func cancel(session: CloudSession) {
        revision = UUID()
        let prefix = Self.prefix(session)
        Task {
            let pending = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(prefix) }
            let delivered = await center.deliveredNotifications().map { $0.request.identifier }.filter { $0.hasPrefix(prefix) }
            center.removePendingNotificationRequests(withIdentifiers: pending)
            center.removeDeliveredNotifications(withIdentifiers: delivered)
        }
    }

    func schedule(_ items: [ChatItem], session: CloudSession) async -> String? {
        let pass = UUID()
        revision = pass
        let prefix = Self.prefix(session)
        let settings = await center.notificationSettings()
        let pending = await center.pendingNotificationRequests()
        let delivered = await center.deliveredNotifications()
        guard revision == pass else { return nil }
        var active = [String: Int64]()
        for item in items where !item.done { active[item.id] = item.due_at }
        center.removeDeliveredNotifications(withIdentifiers: ReminderActions.obsolete(delivered, prefix: prefix, active: active))
        let upcoming = items.filter { !$0.done && ($0.due ?? .distantPast) > Date() }
            .sorted { ($0.due_at ?? 0) < ($1.due_at ?? 0) }
        let budget = max(0, 64 - pending.filter { !$0.identifier.hasPrefix(prefix) }.count)
        let scheduled = upcoming.prefix(budget)
        let desired = Set(scheduled.map { prefix + $0.id })
        let existing = pending.filter { $0.identifier.hasPrefix(prefix) }
        center.removePendingNotificationRequests(withIdentifiers: existing.map(\.identifier).filter { !desired.contains($0) })
        guard !upcoming.isEmpty else { return nil }
        guard [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus) else {
            return "Allow notifications for reminders on this iPhone."
        }
        let old = Dictionary(uniqueKeysWithValues: existing.map { ($0.identifier, $0.content) })
        for item in scheduled {
            guard revision == pass, let due = item.due, let stamp = item.due_at, due > Date() else { continue }
            let id = prefix + item.id
            if let saved = old[id], saved.categoryIdentifier == ReminderActions.category, saved.body == item.title, saved.userInfo["due"] as? Int64 == stamp { continue }
            let content = UNMutableNotificationContent()
            content.categoryIdentifier = ReminderActions.category
            content.title = "Reminder"
            content.body = item.title
            content.sound = .default
            content.userInfo = ["due": stamp]
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, due.timeIntervalSinceNow), repeats: false)
            do { try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger)) }
            catch { return "Some alerts weren’t scheduled. Open Reminders to retry." }
            if revision != pass {
                if JotringAccount.shared.session?.generation != session.generation { center.removePendingNotificationRequests(withIdentifiers: [id]) }
                return nil
            }
        }
        if scheduled.count < upcoming.count { return "iOS has room for \(scheduled.count) upcoming reminders. Open Jotring later to schedule the rest." }
        return nil
    }
}

@MainActor final class HeadphoneReply: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    static let shared = HeadphoneReply()
    @Published private(set) var route: AVAudioSessionPortDescription?
    @Published private(set) var playing = false
    private let audio = AVAudioSession.sharedInstance()
    private var observers: [NSObjectProtocol] = []
    private var synthesizer: AVSpeechSynthesizer?
    private var startTimeout: Task<Void, Never>?
    private var destination: String?
    private var playbackStartedAt: TimeInterval = 0
    private var scope: String?
    private var lastIssue: (scope: String, route: String, message: String)?
    func currentIssue(scope: String, route: String) -> String? {
        guard lastIssue?.scope == scope, lastIssue?.route == route else { return nil }
        return lastIssue?.message
    }
    private var isTest = false
    private var activated = false

    private override init() {
        super.init()
        refreshRoute()
        observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: audio, queue: nil) { [weak self] event in
            let observedAt = ProcessInfo.processInfo.systemUptime
            let current = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.uid)
            let removed = (event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            let previous = (event.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription)?.outputs.map(\.uid) ?? []
            Task { @MainActor in
                guard let self else { return }
                self.refreshRoute()
                guard let uid = self.destination else { return }
                let lostDuringPlayback = observedAt >= self.playbackStartedAt && removed && previous.contains(uid) && current != [uid]
                if self.route?.uid != uid || lostDuringPlayback { self.finish("Playback stopped when the audio route changed.") }
            }
        })
        observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: audio, queue: .main) { [weak self] event in
            if (event.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue == AVAudioSession.InterruptionType.began.rawValue {
                Task { @MainActor in self?.finish("Playback was interrupted.") }
            }
        })
    }

    func refreshRoute() { route = audio.currentRoute.outputs.count == 1 ? audio.currentRoute.outputs.first : nil }
    var bluetooth: Bool {
        guard let route else { return false }
        return [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE].contains(route.portType)
    }
    private func routeKey(_ scope: String, uid: String) -> String {
        let digest = SHA256.hash(data: Data(uid.utf8)).map { String(format: "%02x", $0) }.joined()
        return "jotring.chat.headphones." + scope + "." + digest
    }
    func enabled(_ scope: String) -> Bool {
        guard let route else { return false }
        if route.portType == .headphones { return !UserDefaults.standard.bool(forKey: "jotring.chat.muteWired." + scope) }
        return bluetooth && UserDefaults.standard.bool(forKey: routeKey(scope, uid: route.uid))
    }
    func setEnabled(_ value: Bool, scope: String) {
        guard let route else { return }
        if route.portType == .headphones { UserDefaults.standard.set(!value, forKey: "jotring.chat.muteWired." + scope) }
        else if bluetooth { UserDefaults.standard.set(value, forKey: routeKey(scope, uid: route.uid)) }
        if !value { finish("Spoken replies were turned off.", failed: false) }
        objectWillChange.send()
    }

    func status(_ scope: String, test: Bool) -> String? {
        UserDefaults.standard.string(forKey: "jotring.chat.playback." + scope + (test ? ".test" : ".ring"))
    }

    private func report(_ message: String) {
        guard let scope else { return }
        UserDefaults.standard.set(message, forKey: "jotring.chat.playback." + scope + (isTest ? ".test" : ".ring"))
        objectWillChange.send()
    }

    private func activate() throws {
        if audio.category != .playback || audio.mode != .spokenAudio { try audio.setCategory(.playback, mode: .spokenAudio, options: []) }
        if #available(iOS 17, *) { try audio.setPrefersInterruptionOnRouteDisconnect(true) }
        if !activated { try audio.setActive(true); activated = true }
        refreshRoute()
    }

    func stop() {
        startTimeout?.cancel()
        startTimeout = nil
        synthesizer?.delegate = nil
        synthesizer?.stopSpeaking(at: .immediate)
        synthesizer = nil
        destination = nil
        scope = nil
        playing = false
        if activated { activated = false; try? audio.setActive(false, options: .notifyOthersOnDeactivation) }
    }

    private func finish(_ reason: String, failed: Bool = true) {
        if failed, !isTest, let scope, let uid = route?.uid { lastIssue = (scope, uid, reason) }
        report(reason)
        stop()
    }

    func test(_ scope: String) {
        speak("Your headphones are connected.", scope: scope, test: true)
    }

    func speak(_ text: String, scope: String, test: Bool = false) {
        stop()
        refreshRoute()
        self.scope = scope
        lastIssue = nil
        isTest = test
        guard let initial = route?.uid, enabled(scope) else {
            finish(bluetooth ? "Enable this headset in Settings → Replies & notifications." : "No approved headphones were connected.")
            return
        }
        do { try activate() } catch { finish("Couldn’t start headphone playback."); return }
        guard route?.uid == initial, enabled(scope) else { finish("The output changed before playback."); return }
        guard audio.outputVolume > 0 else { finish("Turn up the headphone volume and test again."); return }
        guard let channels = route?.channels, !channels.isEmpty else { finish("Couldn’t play through these headphones."); return }
        playbackStartedAt = ProcessInfo.processInfo.systemUptime
        destination = initial
        let speech = AVSpeechSynthesizer()
        speech.usesApplicationAudioSession = true
        speech.outputChannels = channels
        speech.delegate = self
        synthesizer = speech
        playing = true
        report("Starting headphone playback…")
        let utterance = AVSpeechUtterance(string: text)
        speech.speak(utterance)
        startTimeout = Task { @MainActor [weak self, weak speech] in
            do { try await Task.sleep(nanoseconds: 7_000_000_000) } catch { return }
            guard let self, let speech, self.synthesizer === speech else { return }
            self.finish("The system voice didn’t start. Try Test headphones again.")
        }
    }

    nonisolated func speechSynthesizer(_ synth: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard synth === synthesizer else { return }
            startTimeout?.cancel()
            refreshRoute()
            guard let destination, let scope, route?.uid == destination, enabled(scope) else { finish("Playback stopped because the output changed."); return }
            report("Playing through headphones.")
        }
    }
    nonisolated func speechSynthesizer(_ synth: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            if synth === synthesizer {
                finish("Headphone playback finished.", failed: false)
            }
        }
    }
    nonisolated func speechSynthesizer(_ synth: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in if synth === synthesizer { finish("Headphone playback was canceled.") } }
    }
}
