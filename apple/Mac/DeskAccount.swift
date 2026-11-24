import SwiftUI
import CryptoKit
import Security

struct DeskMirror: Codable {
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
        let note = AccountNote(id: id, text: deleted ? "" : text, created_at: current?.created_at ?? created ?? now,
                               updated_at: max(now, (current?.updated_at ?? 0) + 1), deleted: deleted)
        notes[id] = note
        pending[id] = note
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
    @Published private(set) var recalled: RecallAnswer?
    @Published private(set) var recalling = false
    @Published var recallError: String?
    private var syncTask: Task<Void, Never>?
    private var recallRequest = UUID()
    private var generation = UUID()
    private let api = DeskAccountAPI()
    private let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Jotring/Accounts", isDirectory: true)

    init() {
        do { if let saved = try DeskCredentials.load() { try activate(saved) } }
        catch { message = error.localizedDescription }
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

    private func activate(_ account: AccountSession) throws {
        let path = file(account)
        let loaded = FileManager.default.fileExists(atPath: path.path)
            ? try JSONDecoder().decode(DeskMirror.self, from: Data(contentsOf: path)) : DeskMirror()
        session = account
        generation = UUID()
        mirror = loaded
        message = nil
    }

    private func persist(_ value: DeskMirror, for account: AccountSession) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: NSNumber(value: 0o700)])
        try JSONEncoder().encode(value).write(to: file(account), options: .atomic)
        mirror = value
    }

    func connectGoogle(url: String) async {
        await connect {
            let origin = try DeskAccountAPI.server(url)
            guard let window = NSApp.keyWindow else { throw AccountError.message("Open the Jotring window to sign in.") }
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
        generation = UUID()
        session = nil
        mirror = DeskMirror()
        syncTask?.cancel()
        syncTask = nil
        syncing = false
        resetRecall()
    }

    func signOut() async {
        guard let account = session else { return }
        do { try DeskCredentials.save(nil) } catch { message = error.localizedDescription; return }
        clear()
        message = nil
        let epoch = generation
        do { try await api.signOut(account) }
        catch { if generation == epoch { message = "Signed out on this Mac. The server could not confirm session revocation." } }
    }

    @discardableResult func save(id: String, text: String, deleted: Bool = false) -> Bool {
        guard let account = session else { return false }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard deleted || !value.isEmpty else { return false }
        guard text.utf16.count <= 32768 || deleted else { message = "A synced note can contain up to 32,768 characters."; return false }
        var next = mirror
        next.edit(id: id, text: text, deleted: deleted)
        do {
            try persist(next, for: account)
            Task { await sync() }
            return true
        } catch { message = error.localizedDescription; return false }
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
        defer { if generation == epoch { syncing = false; syncTask = nil } }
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
                    try persist(DeskMirror(notes: mirror.pending, pending: mirror.pending), for: account)
                    continue
                }
                guard generation == epoch else { return }
                var next = mirror
                try next.apply(page, sent: batch)
                if !batch.isEmpty || page.cursor != mirror.cursor || !page.changes.isEmpty { try persist(next, for: account) }
                if !page.has_more && mirror.pending.isEmpty { break }
            } while !Task.isCancelled
            message = nil
        } catch {
            guard generation == epoch else { return }
            if case AccountError.expired = error {
                do { try DeskCredentials.save(nil); clear() } catch { message = error.localizedDescription; return }
            }
            message = error.localizedDescription
        }
    }

    func resetRecall() {
        recallRequest = UUID()
        recalled = nil
        recallError = nil
        recalling = false
    }

    func recall(_ query: String) async {
        resetRecall()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let account = session, !text.isEmpty else { return }
        let request = recallRequest
        recalling = true
        defer { if recallRequest == request { recalling = false } }
        do {
            await sync()
            guard recallRequest == request, session == account else { return }
            if !mirror.pending.isEmpty { throw AccountError.message(message ?? "Your edits are waiting to sync. Try Recall again once they reach the server.") }
            let answer = try await api.recall(text, account: account)
            guard recallRequest == request else { return }
            recalled = answer
        } catch { if recallRequest == request { recallError = error.localizedDescription } }
    }
}
