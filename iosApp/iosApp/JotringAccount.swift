import Combine
import ComposeApp
import Foundation
import UserNotifications
import UIKit

@MainActor final class JotringAccount: ObservableObject {
    static let shared = JotringAccount()
    static var hostedOrigin: String {
        let address = Bundle.main.object(forInfoDictionaryKey: "JotringServerURL") as? String ?? ""
        return (try? CloudTransport.origin(address).absoluteString) ?? ""
    }

    @Published private(set) var session = CloudSession.read()
    @Published private(set) var syncing = false
    @Published private(set) var syncStatus = ""
    @Published private(set) var lastAnswer: RecallDisplay?
    @Published private(set) var ringPresentation: UUID?
    @Published private(set) var ringNotice: String?
    private var work: Task<Void, Error>?
    private var workID: UUID?

    func socialLogin(origin: URL, path: String, body: Data) async throws {
        let (data, response) = try await CloudTransport.shared.send(origin, path: path, body: body)
        try acceptLogin(data, response, at: origin)
    }

    private func acceptLogin(_ data: Data, _ response: HTTPURLResponse, at origin: URL) throws {
        let user = try JSONDecoder().decode(CloudLogin.self, from: data).user
        guard let token = response.value(forHTTPHeaderField: "set-auth-token"), !token.isEmpty, !user.id.isEmpty else { throw CloudIssue.invalidReply }
        let previous = session
        if let previous, previous.origin != origin || previous.user.id != user.id {
            throw CloudIssue.server("Choose the account already in use, or sign out to switch notebooks.")
        }
        let same = previous?.origin == origin && previous?.user.id == user.id
        let account = CloudSession(origin: origin, user: user, token: token, generation: (same ? previous?.generation : nil) ?? UUID().uuidString,
                                   syncing: same && previous?.syncing == true)
        try account.save()
        if !same { try Notebook.shared.openLocal(); lastAnswer = nil; ringPresentation = nil; ringNotice = nil }
        session = account
        syncStatus = ""
    }

    func enableSync(importing: Bool) async throws {
        guard var account = session else { throw CloudIssue.noAccount }
        try Notebook.shared.openCloud(scope: account.scope, importing: importing)
        account.syncing = true
        do { try account.save() } catch { try? Notebook.shared.openLocal(); throw error }
        session = account
        try await synchronize()
    }

    private func answerURL(_ session: CloudSession) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Jotring/Accounts/\(session.scope)/Recall.json")
    }

    private func clearRingAnswer(_ session: CloudSession) {
        try? FileManager.default.removeItem(at: answerURL(session))
        let name = "jotring.recall." + session.generation
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [name])
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [name])
    }

    func signOut() async throws {
        guard let active = session else { return }
        work?.cancel(); work = nil; workID = nil; syncing = false
        try Notebook.shared.openLocal()
        do { try CloudSession.remove() } catch {
            if active.syncing { try? Notebook.shared.openCloud(scope: active.scope, importing: false) }
            throw error
        }
        clearRingAnswer(active)
        session = nil; lastAnswer = nil; ringPresentation = nil; ringNotice = nil; syncStatus = ""
        try? await IndexAgent().setAskGesture(scope: nil)
        do {
            _ = try await CloudTransport.shared.send(active.origin, path: "api/auth/sign-out", body: Data("{}".utf8), token: active.token)
        } catch { if session == nil { syncStatus = "Signed out on this phone. Server sign-out could not be confirmed." } }
    }

    func refresh() async {
        guard session?.syncing == true else { return }
        do { try await synchronize() } catch is CancellationError {} catch { syncStatus = error.localizedDescription }
    }

    func synchronize() async throws {
        guard let active = session, active.syncing else { throw CloudIssue.syncDisabled }
        if let work { return try await work.value }
        let id = UUID()
        workID = id
        let task = Task { @MainActor in
            let store = Notebook.shared
            try store.openCloud(scope: active.scope, importing: false)
            struct Update: Encodable { let cursor: Int; let changes: [CloudNote] }
            let remaining = try await store.syncChanges(scope: active.scope) { cursor, changes in
                guard self.session?.token == active.token else { throw CancellationError() }
                let body = try JSONEncoder().encode(Update(cursor: cursor, changes: changes))
                let (data, _) = try await CloudTransport.shared.send(active.origin, path: "v1/sync", body: body, token: active.token)
                guard self.session?.token == active.token else { throw CancellationError() }
                return try JSONDecoder().decode(SyncPage.self, from: data)
            }
            if workID == id {
                syncStatus = remaining == 0 ? "Up to date" : "Some notes are too large to sync. Shorten them to sync their text."
            }
        }
        work = task; syncing = true
        defer { if workID == id { workID = nil; work = nil; syncing = false } }
        do { try await task.value }
        catch { if workID == id { syncStatus = error.localizedDescription }; throw error }
    }

    func ask(_ input: String) async throws -> RecallDisplay {
        guard let account = session else { throw CloudIssue.noAccount }
        let question = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { throw CloudIssue.server("Enter a question about your notes.") }
        guard question.utf16.count <= 2000 else { throw CloudIssue.server("Shorten your question to 2,000 characters.") }
        try await synchronize()
        guard session?.token == account.token else { throw CancellationError() }
        let (data, _) = try await CloudTransport.shared.send(account.origin, path: "v1/recall",
            body: JSONEncoder().encode(["query":question]), token: account.token)
        guard session?.token == account.token else { throw CancellationError() }
        let display = RecallDisplay(question: question, result: try JSONDecoder().decode(RecallAnswer.self, from: data))
        lastAnswer = display
        return display
    }

    func presentRingAnswer(_ result: RecallDisplay) {
        guard let session, session.syncing else { return }
        lastAnswer = result; ringNotice = nil; ringPresentation = result.id
        guard UIApplication.shared.applicationState != .active else { return }
        let url = answerURL(session)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(result).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { return }
        let content = UNMutableNotificationContent()
        content.title = "Ask Jotring"
        content.body = "Your answer is ready. Tap to read it."
        let request = UNNotificationRequest(identifier: "jotring.recall." + session.generation, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    func openRingNotification(_ identifier: String) {
        guard let session, session.syncing, identifier == "jotring.recall." + session.generation,
              let data = try? Data(contentsOf: answerURL(session)), let display = try? JSONDecoder().decode(RecallDisplay.self, from: data) else { return }
        lastAnswer = display; ringNotice = nil; ringPresentation = UUID()
    }

    func didPresentRingResult(_ id: UUID) {
        if ringPresentation == id { ringPresentation = nil }
    }

    func reportRingIssue(_ text: String) { ringNotice = text; ringPresentation = UUID() }
}
