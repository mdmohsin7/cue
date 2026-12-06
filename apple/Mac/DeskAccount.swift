import SwiftUI
import CryptoKit
import Security
import UserNotifications

struct DeskChatDraft: Codable {
    var capture: SavedCaptureContext? = nil
    let id: String
    let query: String
}

struct DeskMirror: Codable {
    var imageUploads: Set<String>?
    struct ImageRetry: Codable {
        var failures: Int
        var retryAfter: Double
    }
    var imageRetries: [String: ImageRetry]?
    var lastLocalCaptureID: String?
    var pageReceipts: [String: Double]?
    var chatDraft: DeskChatDraft?
    var notes: [String: AccountNote] = [:]
    var pending: [String: AccountNote] = [:]
    var cursor: Int64 = 0

    mutating func apply(_ page: SyncPage, sent: [AccountNote]) throws {
        guard page.cursor >= cursor, !page.has_more || page.cursor > cursor else {
            throw AccountError.message("Sync stopped because the server returned an invalid cursor.")
        }
        for change in sent where pending[change.id] == change { pending.removeValue(forKey: change.id) }
        for item in page.changes {
            if let local = pending[item.id], !item.supersedes(local) { continue }
            if let current = notes[item.id], current.supersedes(item) { continue }
            notes[item.id] = item
            pending.removeValue(forKey: item.id)
        }
        cursor = page.cursor
    }

    mutating func edit(id: String, text: String, deleted: Bool, created: Int64? = nil) {
        let current = notes[id]
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var note = AccountNote(id: id, text: deleted ? "" : text, created_at: current?.created_at ?? created ?? now,
                               updated_at: max(now, (current?.updated_at ?? 0) + 1), deleted: deleted)
        note.image_description = deleted ? nil : current?.image_description
        pending[id] = note
        note.savedSummary = deleted ? nil : current?.savedSummary
        notes[id] = note
    }
}

enum DeskCredentials {
    static var query: [String: Any] {
        [kSecClass as String:kSecClassGenericPassword,
         kSecAttrService as String:(Bundle.main.bundleIdentifier ?? "Jotring") + ".sync",
         kSecAttrAccount as String:"active"]
    }

    static func load() throws -> AccountSession? {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw AccountError.message("Could not read the session from Keychain.") }
        return try JSONDecoder().decode(AccountSession.self, from: data)
    }

    static func save(_ value: AccountSession?) throws {
        guard let value else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw AccountError.message("Could not remove the session from Keychain.") }
            return
        }
        let data = try JSONEncoder().encode(value)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String:data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw AccountError.message("Could not save the session in Keychain.") }
    }
}

@MainActor final class DeskAccount: ObservableObject {
    @Published private(set) var session: AccountSession?
    @Published private(set) var mirror = DeskMirror()
    @Published private(set) var syncing = false
    @Published private(set) var authenticating = false
    @Published var message: String?
    @Published private(set) var conversation = DeskConversation()
    @Published private(set) var updatingItems = Set<String>()
    @Published private(set) var reminderNotice: String?
    @Published private(set) var remindersEnabled = false
    @Published private(set) var conversationLoadError: String?
    private(set) var lastConversationFetch = Date.distantPast
    private var reminderPrefix: String { "chat.reminder." }
    private var stateRequest = UUID()
    @Published private(set) var recalling = false
    @Published var recallError: String?
    private var imageRetryTask: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?
    private var recallRequest = UUID()
    private var generation = UUID()
    private let api = DeskAccountAPI()
    private let root: URL

    #if JOTRING_MAC_CHECK
    init(root: URL, session: AccountSession) throws {
        self.root = root
        try activate(session)
    }
    #endif

    init() {
        root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Jotring/Accounts", isDirectory: true)
        do { if let saved = try DeskCredentials.load() { try activate(saved) } }
        catch { message = error.localizedDescription }
    }

    var notebookScope: String? {
        guard let session else { return nil }
        let origin = session.server.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return SHA256.hash(data: Data((origin + "|" + session.user).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    var notes: [AccountNote] {
        mirror.notes.values.filter { !$0.deleted }.sorted {
            $0.created_at == $1.created_at ? $0.id < $1.id : $0.created_at > $1.created_at
        }
    }

    private func file(_ account: AccountSession) -> URL {
        let bytes = Data((account.server.absoluteString + "\n" + account.user).utf8)
        let name = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(name + ".json")
    }

    private func windowImageURL(_ id: String, account: AccountSession) -> URL? {
        let prefix = id.hasPrefix("saved-image-") ? "saved-image-" : "saved-"
        guard id.hasPrefix(prefix), let uuid = UUID(uuidString: String(id.dropFirst(prefix.count))) else { return nil }
        return file(account).deletingPathExtension().appendingPathComponent(uuid.uuidString + ".png")
    }

    func windowImage(for id: String) -> URL? {
        guard let session, let path = windowImageURL(id, account: session),
              FileManager.default.fileExists(atPath: path.path) else { return nil }
        return path
    }

    func saveCapture(_ capture: MacCapture) throws -> String {
        guard let session else { throw RingActionError("Sign in to your Cue notebook to save for later.") }
        let id = (capture.windowPNG == nil ? "saved-" : "saved-image-") + UUID().uuidString
        let path = windowImageURL(id, account: session)!
        if let image = capture.windowPNG {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: NSNumber(value: 0o700)])
            try image.write(to: path, options: .atomic)
        }
        guard save(id: id, text: capture.text, uploadImage: capture.windowPNG != nil, localCapture: true) else {
            if capture.windowPNG != nil { try? FileManager.default.removeItem(at: path) }
            throw RingActionError(message ?? "Couldn’t save this capture.")
        }
        return id
    }

    private func activate(_ account: AccountSession) throws {
        let path = file(account)
        let loaded = FileManager.default.fileExists(atPath: path.path)
            ? try JSONDecoder().decode(DeskMirror.self, from: Data(contentsOf: path)) : DeskMirror()
        session = account
        generation = UUID()
        mirror = loaded
        scheduleImageRetry()
        remindersEnabled = UserDefaults.standard.bool(forKey: "reminders." + path.lastPathComponent)
        lastConversationFetch = .distantPast
        reminderNotice = nil
        message = nil
    }

    private func persist(_ value: DeskMirror, for account: AccountSession) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: NSNumber(value: 0o700)])
        try JSONEncoder().encode(value).write(to: file(account), options: .atomic)
        mirror = value
    }

    func connectApple(origin: URL, proof: Data) async {
        await connect { try await self.api.apple(server: origin, proof: proof) }
    }

    func connectGoogle(url: String) async {
        await connect {
            let origin = try DeskAccountAPI.server(url)
            guard let window = NSApp.keyWindow else { throw AccountError.message("Open the Cue window to sign in.") }
            let proof = try await BrowserLogin(window: window).google(origin: origin)
            return try await self.api.exchange(server: origin, proof: proof)
        }
    }

    private func connect(using login: () async throws -> AccountSession) async {
        guard !authenticating, session == nil else { return }
        authenticating = true
        defer { authenticating = false }
        do {
            let account = try await login()
            try activate(account)
            do { try DeskCredentials.save(account) } catch { clear(); throw error }
            await sync()
        } catch { message = error.localizedDescription }
    }

    private func clear() {
        if let account = session { removeReminders(for: account) }
        reminderNotice = nil
        remindersEnabled = false
        generation = UUID()
        session = nil
        mirror = DeskMirror()
        imageRetryTask?.cancel()
        imageRetryTask = nil
        syncTask?.cancel()
        syncTask = nil
        syncing = false
        stateRequest = UUID()
        conversation = DeskConversation()
        conversationLoadError = nil
        lastConversationFetch = .distantPast
        updatingItems = []
        recallError = nil
        recalling = false
        recallRequest = UUID()
    }

    func signOut() async {
        guard let account = session else { return }
        do { try DeskCredentials.save(nil) } catch { message = error.localizedDescription; return }
        clear()
        message = nil
        let epoch = generation
        do { try await api.signOut(account) }
        catch { if generation == epoch { message = "Signed out on this Mac. Server sign-out unconfirmed." } }
    }

    @discardableResult func save(id: String, text: String, deleted: Bool = false, pageReceipt: String? = nil, uploadImage: Bool = false, localCapture: Bool = false) -> Bool {
        guard let account = session else { return false }
        if let pageReceipt, mirror.pageReceipts?[pageReceipt] != nil { return true }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard deleted || !value.isEmpty else { return false }
        guard text.utf16.count <= 32768 || deleted else { message = "A synced note can contain up to 32,768 characters."; return false }
        var next = mirror
        if localCapture { next.lastLocalCaptureID = id }
        if uploadImage { next.imageUploads = (next.imageUploads ?? []).union([id]) }
        if deleted { next.imageUploads?.remove(id); next.imageRetries?.removeValue(forKey: id) }
        if let pageReceipt {
            let now = Date().timeIntervalSince1970
            var receipts = (next.pageReceipts ?? [:]).filter { now - $0.value < 31 * 86400 }
            receipts[pageReceipt] = now
            next.pageReceipts = receipts
        }
        next.edit(id: id, text: text, deleted: deleted)
        do {
            try persist(next, for: account)
            if deleted, let path = windowImageURL(id, account: account) { try? FileManager.default.removeItem(at: path) }
            Task { await sync() }
            return true
        } catch { message = error.localizedDescription; return false }
    }

    func remember(_ rule: Spelling) {
        guard let account = session else { return }
        Vocabulary.remember(rule, scope: file(account).lastPathComponent)
        Task { await sync() }
    }

    // Window-scoped polling stops when the notebook closes. Keep pending
    // attachments moving for people who use Cue solely from the menu bar.
    private func scheduleImageRetry() {
        imageRetryTask?.cancel()
        imageRetryTask = nil
        guard let pending = mirror.imageUploads, !pending.isEmpty, session != nil else { return }
        let now = Date().timeIntervalSince1970
        let delay = pending.map { max(10, (mirror.imageRetries?[$0]?.retryAfter ?? now + 30) - now) }.min() ?? 30
        imageRetryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(min(delay, 900) * 1_000_000_000)) } catch { return }
            guard let self else { return }
            self.imageRetryTask = nil
            await self.sync()
        }
    }

    func sync() async {
        if let task = syncTask { await task.value; return }
        guard let account = session else { return }
        let epoch = generation
        let task = Task { await self.exchange(account, epoch: epoch) }
        syncTask = task
        await task.value
    }

    private func exchange(_ account: AccountSession, epoch: UUID) async {
        guard generation == epoch else { return }
        var limit = 10
        syncing = true
        defer { if generation == epoch { syncing = false; syncTask = nil; scheduleImageRetry() } }
        do {
            repeat {
                let batch = Array(mirror.pending.values.sorted { $0.id < $1.id }.prefix(limit))
                let page: SyncPage
                do { page = try await api.sync(account, cursor: mirror.cursor, changes: batch) }
                catch AccountError.reduceBatch where batch.count > 1 {
                    limit = max(1, batch.count / 2)
                    continue
                } catch AccountError.resetCursor where generation == epoch && mirror.cursor > 0 {
                    // A restored server may predate this cursor. Repopulate from it and keep unsent edits.
                    try persist(DeskMirror(imageUploads: mirror.imageUploads, imageRetries: mirror.imageRetries, lastLocalCaptureID: mirror.lastLocalCaptureID, pageReceipts: mirror.pageReceipts, chatDraft: mirror.chatDraft, notes: mirror.pending, pending: mirror.pending), for: account)
                    continue
                }
                guard generation == epoch else { return }
                var next = mirror
                try next.apply(page, sent: batch)
                if !batch.isEmpty || page.cursor != mirror.cursor || !page.changes.isEmpty { try persist(next, for: account) }
                for item in page.changes where item.deleted && mirror.notes[item.id]?.deleted == true {
                    if let path = windowImageURL(item.id, account: account) { try? FileManager.default.removeItem(at: path) }
                }
                if !page.has_more && mirror.pending.isEmpty { break }
            } while !Task.isCancelled
            guard generation == epoch, !Task.isCancelled else { return }
            for id in (mirror.imageUploads ?? []).sorted() {
                guard generation == epoch, !Task.isCancelled else { return }
                if let retry = mirror.imageRetries?[id], retry.retryAfter > Date().timeIntervalSince1970 { continue }
                if let note = mirror.notes[id], !note.deleted {
                    do {
                        guard let path = windowImage(for: id) else { throw URLError(.fileDoesNotExist) }
                        try await api.uploadWindowImage(path, id: id, account: account)
                    } catch AccountError.expired { throw AccountError.expired }
                    catch {
                        guard generation == epoch, !Task.isCancelled else { return }
                        guard mirror.imageUploads?.contains(id) == true else { continue }
                        var next = mirror
                        let failures = min((next.imageRetries?[id]?.failures ?? 0) + 1, 7)
                        let delay = min(900, 10 * (1 << (failures - 1)))
                        if next.imageRetries == nil { next.imageRetries = [:] }
                        next.imageRetries?[id] = .init(failures: failures, retryAfter: Date().timeIntervalSince1970 + Double(delay))
                        try persist(next, for: account)
                        continue
                    }
                }
                guard generation == epoch else { return }
                var next = mirror
                next.imageUploads?.remove(id)
                next.imageRetries?.removeValue(forKey: id)
                try persist(next, for: account)
            }
            let scope = file(account).lastPathComponent
            let rules = try await api.vocabulary(account, rules: Vocabulary.rules(scope))
            guard generation == epoch else { return }
            Vocabulary.merge(rules, scope: scope)
            message = nil
            if remindersEnabled && Date.now.timeIntervalSince(lastConversationFetch) >= 60 { await loadConversation() }
        } catch {
            guard generation == epoch else { return }
            if case AccountError.expired = error {
                do { try DeskCredentials.save(nil); clear() } catch { message = error.localizedDescription; return }
            }
            message = error.localizedDescription
        }
    }

    func fetchWindowImage(_ id: String) async throws -> Data {
        guard let account = session else { throw AccountError.expired }
        return try await api.windowImage(id, account: account)
    }

    func earlierMessages(before: Int64) async throws {
        guard let account = session, conversation.older_before == before else { throw CancellationError() }
        let page = try await api.history(before, account: account)
        guard session == account, conversation.older_before == before else { throw CancellationError() }
        conversation.prepend(page)
    }

    func loadConversation() async {
        guard let account = session else { return }
        let request = UUID()
        stateRequest = request
        do {
            var state = try await api.conversation(account)
            guard session == account, stateRequest == request else { return }
            state.keepHistory(from: conversation)
            conversation = state
            conversationLoadError = nil
            if let id = mirror.chatDraft?.id, state.turns.contains(where: { $0.id == id }) {
                var next = mirror
                next.chatDraft = nil
                try persist(next, for: account)
            }
            lastConversationFetch = .now
            if remindersEnabled { await updateReminders(state.items, for: account, request: request) }
        } catch {
            if session == account, stateRequest == request, !Task.isCancelled { conversationLoadError = error.localizedDescription }
        }
    }

    func enableReminders() async {
        guard let account = session else { return }
        do {
            let center = UNUserNotificationCenter.current()
            let granted = try await center.requestAuthorization(options: [.alert, .sound])
            guard session == account else { return }
            if granted {
                UserDefaults.standard.set(true, forKey: "reminders." + file(account).lastPathComponent)
                remindersEnabled = true
                reminderNotice = nil
                await loadConversation()
            } else { reminderNotice = "Allow Cue notifications in System Settings to receive reminders on this Mac." }
        } catch { if session == account { reminderNotice = error.localizedDescription } }
    }

    private func removeReminders(for account: AccountSession) {
        let prefix = reminderPrefix + file(account).lastPathComponent + "."
        Task {
            let center = UNUserNotificationCenter.current()
            let pending = await center.pendingNotificationRequests()
            guard session?.user != account.user || session?.server != account.server else { return }
            center.removePendingNotificationRequests(withIdentifiers: pending.map(\.identifier).filter { $0.hasPrefix(prefix) })
            let delivered = await center.deliveredNotifications()
            guard session?.user != account.user || session?.server != account.server else { return }
            center.removeDeliveredNotifications(withIdentifiers: delivered.map { $0.request.identifier }.filter { $0.hasPrefix(prefix) })
        }
    }

    func respondToReminder(_ response: UNNotificationResponse) async {
        guard let account = session,
              let change = ReminderActions.change(response, prefix: reminderPrefix + file(account).lastPathComponent + ".") else { return }
        do {
            let receipt = try await api.respondToReminder(change, account: account)
            guard session == account else { return }
            await ReminderActions.apply(receipt, change: change, to: response.notification.request)
        } catch {
            if session == account { await ReminderActions.showFailure(response.notification.request) }
            return
        }
        if session == account { await loadConversation() }
    }

    private func updateReminders(_ items: [ChecklistItem], for account: AccountSession, request: UUID) async {
        let center = UNUserNotificationCenter.current()
        let prefix = reminderPrefix + file(account).lastPathComponent + "."
        let now = Int64(Date.now.timeIntervalSince1970 * 1000)
        let upcoming = items.filter { !$0.done && ($0.due_at ?? 0) > now }
            .sorted { ($0.due_at ?? 0) < ($1.due_at ?? 0) }.prefix(60)
        let settings = await center.notificationSettings()
        guard session == account, stateRequest == request else { return }
        if settings.authorizationStatus == .denied {
            reminderNotice = "Allow Cue notifications in System Settings to receive reminders on this Mac."
            return
        }
        reminderNotice = nil
        let wanted = Set(upcoming.map { prefix + $0.id })
        let pending = await center.pendingNotificationRequests()
        guard session == account, stateRequest == request else { return }
        let delivered = await center.deliveredNotifications()
        guard session == account, stateRequest == request else { return }
        var active = [String: Int64]()
        for item in items where !item.done { active[item.id] = item.due_at }
        center.removeDeliveredNotifications(withIdentifiers: ReminderActions.obsolete(delivered, prefix: prefix, active: active))
        let existing = Dictionary(uniqueKeysWithValues: pending.map { ($0.identifier, $0) })
        center.removePendingNotificationRequests(withIdentifiers: existing.keys.filter { $0.hasPrefix(prefix) && !wanted.contains($0) })
        for item in upcoming {
            guard session == account, stateRequest == request, let due = item.due_at else { return }
            let id = prefix + item.id
            if let old = existing[id]?.content, old.categoryIdentifier == ReminderActions.category, old.body == item.title, old.title == item.list,
               (old.userInfo["due"] as? NSNumber)?.int64Value == due, old.userInfo["itemId"] as? String == item.id { continue }
            let content = UNMutableNotificationContent()
            content.categoryIdentifier = ReminderActions.category
            content.title = item.list
            content.body = item.title
            content.sound = .default
            content.userInfo = ["due": due, "itemId": item.id]
            let interval = Double(due) / 1000 - Date.now.timeIntervalSince1970
            guard interval > 0 else { continue }
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(interval, 1), repeats: false)
            do { try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger)) }
            catch { if session == account { reminderNotice = "Couldn’t schedule a reminder on this Mac." }; return }
        }
    }

    func saveReply(_ id: String) async throws {
        guard let account = session else { throw AccountError.expired }
        _ = try await api.library("v1/chat/save-note", body: JSONEncoder().encode(["id": id]), account: account)
        guard session == account else { throw CancellationError() }
        await sync()
    }

    func noteActions(_ id: String, retry: Bool = false, answer: String? = nil, questionID: String? = nil) async throws -> NoteActions {
        guard let account = session else { throw AccountError.expired }
        let actions = try await api.noteActions(id, retry: retry, answer: answer, questionID: questionID, account: account)
        guard session == account else { throw CancellationError() }
        return actions
    }

    func updateLinkedReminder(_ id: String, title: String, due: Int64, item: String? = nil) async throws {
        guard let account = session else { throw AccountError.expired }
        try await api.updateLinkedReminder(id, title: title, due: due, item: item, account: account)
        guard session == account else { throw CancellationError() }
        await loadConversation()
    }

    func reschedule(_ item: ChecklistItem, to date: Date, title: String? = nil) async throws {
        guard let account = session else { throw AccountError.expired }
        try await api.reschedule(item, to: date, title: title, account: account)
        guard session == account else { throw CancellationError() }
        await loadConversation()
    }

    func createList(id: UUID, name: String, titles: [String]) async throws {
        guard let account = session else { throw AccountError.expired }
        try await api.createList(id: id, name: name, titles: titles, account: account)
        guard session == account else { throw CancellationError() }
        await loadConversation()
    }

    func changeListItem(_ item: ChecklistItem, change: [String:String]?) async throws {
        guard let account = session else { throw AccountError.expired }
        try await api.changeListItem(item, change: change, account: account)
        guard session == account else { throw CancellationError() }
        await loadConversation()
    }

    func createItem(id: UUID, title: String, list: String, due: Date?, sourceNote: String? = nil) async throws {
        guard let account = session else { throw AccountError.expired }
        _ = try await api.createItem(id: id, title: title, list: list, due: due, sourceNote: sourceNote, account: account)
        guard session == account else { throw CancellationError() }
        await loadConversation()
    }

    func complete(_ item: ChecklistItem) async throws {
        guard let account = session else { throw AccountError.expired }
        guard updatingItems.insert(item.id).inserted else { return }
        defer { if session == account { updatingItems.remove(item.id) } }
        try await api.complete(item, account: account)
        guard session == account else { throw CancellationError() }
        await loadConversation()
    }

    private func library<T: Encodable>(_ path: String, _ request: T) async throws -> Data {
        guard let account = session else { throw AccountError.expired }
        let data = try await api.library(path, body: JSONEncoder().encode(request), account: account)
        guard session == account else { throw CancellationError() }
        return data
    }

    func searchItems(_ query: String) async throws -> [ChecklistItem] {
        struct Results: Decodable { let items: [ChecklistItem] }
        let data = try await library("v1/items/search", ["query":query])
        return try JSONDecoder().decode(Results.self, from: data).items
    }

    func manageList(_ name: String, _ action: String, newName: String? = nil) async throws {
        _ = try await library("v1/lists/manage", ManageListRequest(name: name, action: action, newName: newName))
        await loadConversation()
    }

    func noteSummary(_ id: String, _ text: String, generate: Bool) async throws -> SavedNoteSummary? {
        let data = try await library("v1/notes/summary", NoteSummaryRequest(id:id, text:text, generate:generate))
        return try JSONDecoder().decode(NoteSummaryResponse.self, from: data).saved
    }

    func rewriteSelection(_ text: String, instruction: String) async throws -> String {
        struct Edit: Decodable { let replacement: String }
        let data = try await library("v1/dictation/rewrite", ["text": text, "instruction": instruction])
        let edit = try JSONDecoder().decode(Edit.self, from: data)
        guard !edit.replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CocoaError(.coderReadCorrupt)
        }
        return edit.replacement
    }

    func summarize(_ text: String) async throws -> String {
        guard let account = session else { throw AccountError.expired }
        let summary = try await api.summarize(text, account: account)
        guard session == account else { throw CancellationError() }
        return summary
    }

    func send(_ input: String) async -> Bool {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let account = session, !recalling, !text.isEmpty else { return false }
        let id = mirror.chatDraft.flatMap { $0.query == text ? $0.id : nil } ?? UUID().uuidString
        let request = UUID()
        recallRequest = request
        recalling = true
        recallError = nil
        defer { if recallRequest == request { recalling = false } }
        do {
            var next = mirror
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            let local = mirror.lastLocalCaptureID.flatMap { mirror.notes[$0] }
            let recent = local.flatMap { (0...120_000).contains(now - $0.created_at) ? $0 : nil }
            let capture = mirror.chatDraft.flatMap { $0.id == id ? $0.capture : nil } ?? SavedCaptureContext(at: now, id: recent?.id, after: recent?.created_at)
            next.chatDraft = DeskChatDraft(capture: capture, id: id, query: text)
            try persist(next, for: account)
            if let target = capture.id, mirror.pending.isEmpty && mirror.imageUploads?.contains(target) == true {
                Task { await sync() }
            } else {
                await sync()
            }
            guard session == account, recallRequest == request else { return false }
            if !mirror.pending.isEmpty { throw AccountError.message(message ?? "Your edits are waiting to sync.") }
            let knownDue = Set(conversation.items.compactMap { $0.due_at == nil ? nil : $0.id })
            let priorChatLoaded = lastConversationFetch != .distantPast
            let answer = try await api.chat(text, id: id, account: account, capture: capture)
            guard session == account, recallRequest == request else { return false }
            if !conversation.turns.contains(where: { $0.id == id }) {
                conversation.turns.append(ChatTurn(id: id, question: text, answer: answer.answer, sources: answer.sources,
                                                   created_at: Int64(Date.now.timeIntervalSince1970 * 1000), item_changes: answer.item_changes))
            }
            await loadConversation()
            guard session == account else { return false }
            if priorChatLoaded && !remindersEnabled && conversation.items.contains(where: {
                !$0.done && $0.due_at != nil && !knownDue.contains($0.id)
            }) {
                let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
                if session == account && status == .notDetermined { await enableReminders() }
            }
            return true
        } catch {
            if session == account, recallRequest == request { recallError = error.localizedDescription }
            return false
        }
    }
}
