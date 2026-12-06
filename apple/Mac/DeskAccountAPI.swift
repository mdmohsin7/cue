import Foundation
import ImageIO
import UniformTypeIdentifiers

struct AccountNote: Identifiable, Codable, Equatable {
    let id: String
    var text: String
    let created_at: Int64
    var updated_at: Int64
    var deleted: Bool
    var image_description: String?
    var savedSummary: SavedNoteSummary?

    func supersedes(_ other: Self) -> Bool {
        if updated_at != other.updated_at { return updated_at > other.updated_at }
        if deleted != other.deleted { return deleted }
        if !text.utf16.elementsEqual(other.text.utf16) {
            return other.text.utf16.lexicographicallyPrecedes(text.utf16)
        }
        return created_at < other.created_at
    }
}

struct AccountSession: Codable, Equatable {
    let server: URL
    let user: String
    let email: String
    let token: String
}

struct RecallSource: Codable, Identifiable {
    let id: String
    let text: String
    let created_at: Int64
}

struct RecallAnswer: Codable {
    let answer: String
    let sources: [RecallSource]
    let mode: String
    var item_changes: [ChecklistItem]?
}

struct ChatTurn: Decodable, Identifiable {
    let id: String
    let question: String
    let answer: String
    let sources: [RecallSource]
    let created_at: Int64
    var item_changes: [ChecklistItem]?
}

struct ChecklistItem: Codable, Identifiable, Equatable {
    let id: String
    let list: String
    let title: String
    let due_at: Int64?
    let done: Bool
    var removed: Bool?
    var sourceNote: String?
}

struct NoteActions: Decodable {
    let sources: [RecallSource]?
    struct Clarification: Decodable {
        let question, title: String
        let suggested_due: Int64?
    }
    let question: String?
    let question_id: String?
    let problem: String?
    let clarification: Clarification?
    enum State: String, Decodable { case none, pending, done, failed }
    let state: State
    let items: [ChecklistItem]
}

struct NoteAttention: Decodable { let id, question: String }

struct DeskConversation: Decodable, PagedConversation {
    var attention: [NoteAttention]?
    var older_before: Int64?
    var expandedHistory: Bool?
    var turns: [ChatTurn] = []
    var items: [ChecklistItem] = []
    var archivedLists: [String]?
    var lists: [String]?
    var listNames: [String] {
        Set((lists ?? []) + items.filter { $0.due_at == nil }.map(\.list)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

struct SyncPage: Decodable {
    let changes: [AccountNote]
    let cursor: Int64
    let has_more: Bool
}

enum AccountError: LocalizedError {
    case message(String), expired, resetCursor, reduceBatch
    var errorDescription: String? {
        switch self {
        case .message(let value): return value
        case .reduceBatch: return "The sync batch is too large."
        case .resetCursor: return "The notebook needs to sync again."
        case .expired: return "Your session expired. Sign in again to continue syncing."
        }
    }
}

final class DeskAccountAPI: NSObject, URLSessionTaskDelegate {
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 45
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func server(_ input: String) throws -> URL {
        guard let parts = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/",
              parts.scheme == "https" || (parts.scheme == "http" && ["localhost","127.0.0.1","[::1]","::1"].contains(host)),
              !host.hasSuffix(".convex.cloud"), let url = parts.url else {
            throw AccountError.message("Enter the HTTPS address for your Cue server. For Convex Cloud, use the .convex.site address.")
        }
        var origin = URLComponents()
        origin.scheme = parts.scheme
        origin.host = host
        origin.port = parts.port
        return origin.url ?? url
    }

    private func post(_ path: String, base: URL, token: String?, body: Data) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: base.appendingPathComponent(path))
        if path == "v1/chat" || path == "v1/recall" { request.timeoutInterval = 90 }
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if path.hasPrefix("api/auth/") { request.setValue(base.absoluteString, forHTTPHeaderField: "Origin") }
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let (data, raw) = try await session.data(for: request)
        guard let response = raw as? HTTPURLResponse else { throw AccountError.message("Unexpected server response.") }
        guard (200..<300).contains(response.statusCode) else {
            if response.statusCode == 413 && path == "v1/sync" { throw AccountError.reduceBatch }
            if response.statusCode == 409 && path == "v1/sync" { throw AccountError.resetCursor }
            if response.statusCode == 401 && token != nil { throw AccountError.expired }
            struct Problem: Decodable { var message: String?; var error: String? }
            let problem = try? JSONDecoder().decode(Problem.self, from: data)
            throw AccountError.message(problem?.message ?? problem?.error ?? "The server returned HTTP \(response.statusCode).")
        }
        return (data,response)
    }

    func apple(server: URL, proof: Data) async throws -> AccountSession {
        let (data, response) = try await post("api/auth/sign-in/social", base: server, token: nil, body: proof)
        return try readLogin(data, response: response, server: server)
    }

    func exchange(server: URL, proof: Data) async throws -> AccountSession {
        let (data, response) = try await post("v1/login/exchange", base: server, token: nil, body: proof)
        return try readLogin(data, response: response, server: server)
    }

    private func readLogin(_ data: Data, response: HTTPURLResponse, server: URL) throws -> AccountSession {
        struct User: Decodable { let id: String; let email: String }
        struct Result: Decodable { let user: User }
        let user = try JSONDecoder().decode(Result.self, from: data).user
        guard let token = response.value(forHTTPHeaderField: "set-auth-token"), !token.isEmpty else {
            throw AccountError.message("Sign-in failed. The server didn’t return a session.")
        }
        return AccountSession(server: server, user: user.id, email: user.email, token: token)
    }

    func sync(_ account: AccountSession, cursor: Int64, changes: [AccountNote]) async throws -> SyncPage {
        struct Body: Encodable { let cursor: Int64; let changes: [AccountNote] }
        let (data, _) = try await post("v1/sync", base: account.server, token: account.token,
                                       body: JSONEncoder().encode(Body(cursor: cursor, changes: changes)))
        return try JSONDecoder().decode(SyncPage.self, from: data)
    }

    func windowImage(_ id: String, account: AccountSession) async throws -> Data {
        try await WindowImageTransfer.read(id: id, origin: account.server, token: account.token, session: session)
    }

    func uploadWindowImage(_ file: URL, id: String, account: AccountSession) async throws {
        let jpeg: Data = try await Task.detached {
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 2800
                  ] as CFDictionary) else { throw AccountError.message("Couldn’t read the screenshot.") }
            for quality in [0.87, 0.70, 0.48, 0.30] {
                let bytes = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else { break }
                CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
                if CGImageDestinationFinalize(destination), bytes.length <= 3 * 1024 * 1024 { return bytes as Data }
            }
            throw AccountError.message("Couldn’t prepare the screenshot for sync.")
        }.value
        var request = WindowImageTransfer.request(id: id, origin: account.server, token: account.token)
        request.httpMethod = "POST"
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        let (_, response) = try await session.upload(for: request, from: jpeg)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 401 { throw AccountError.expired }
        guard http.statusCode == 204 else { throw AccountError.message("Screenshot upload is pending (HTTP \(http.statusCode)). Cue will retry.") }
    }

    func vocabulary(_ account: AccountSession, rules: [Spelling]) async throws -> [Spelling] {
        let (data, _) = try await post("v1/vocabulary", base: account.server, token: account.token,
                                      body: JSONEncoder().encode(VocabularyPage(rules: rules)))
        return try JSONDecoder().decode(VocabularyPage.self, from: data).rules
    }

    func recall(_ query: String, account: AccountSession) async throws -> RecallAnswer {
        let (data, _) = try await post("v1/recall", base: account.server, token: account.token,
                                       body: JSONEncoder().encode(["query":query]))
        return try JSONDecoder().decode(RecallAnswer.self, from: data)
    }

    func chat(_ query: String, id: String, account: AccountSession, capture: SavedCaptureContext? = nil) async throws -> RecallAnswer {
        struct Body: Encodable { let query, id, timezone: String; let capture: SavedCaptureContext? }
        let body = Body(query: query, id: id, timezone: TimeZone.current.identifier, capture: capture)
        let (data, _) = try await post("v1/chat", base: account.server, token: account.token, body: JSONEncoder().encode(body))
        return try JSONDecoder().decode(RecallAnswer.self, from: data)
    }

    func history(_ before: Int64, account: AccountSession) async throws -> ChatHistoryPage {
        let data = try JSONEncoder().encode(["before": before])
        let (response, _) = try await post("v1/chat/history", base: account.server, token: account.token, body: data)
        return try JSONDecoder().decode(ChatHistoryPage.self, from: response)
    }

    func conversation(_ account: AccountSession) async throws -> DeskConversation {
        let (data, _) = try await post("v1/chat/state", base: account.server, token: account.token, body: Data("{}".utf8))
        return try JSONDecoder().decode(DeskConversation.self, from: data)
    }

    func noteActions(_ id: String, retry: Bool, answer: String?, questionID: String?, account: AccountSession) async throws -> NoteActions {
        var body = ["id": id]
        body["answer"] = answer
        body["question_id"] = questionID
        let path = retry ? "v1/notes/actions/retry" : "v1/notes/actions"
        let (data, _) = try await post(path, base: account.server, token: account.token,
                                       body: JSONEncoder().encode(body))
        return try JSONDecoder().decode(NoteActions.self, from: data)
    }

    func updateLinkedReminder(_ id: String, title: String, due: Int64, item: String?, account: AccountSession) async throws {
        struct Update: Encodable { let id, title: String; let due: Int64; let item: String? }
        let body = try JSONEncoder().encode(Update(id: id, title: title, due: due, item: item))
        _ = try await post("v1/notes/reminder", base: account.server, token: account.token, body: body)
    }

    func respondToReminder(_ change: ReminderActions.Change, account: AccountSession) async throws -> ReminderActions.Receipt {
        let (data, _) = try await post("v1/reminders/respond", base: account.server, token: account.token, body: JSONEncoder().encode(change))
        return try JSONDecoder().decode(ReminderActions.Receipt.self, from: data)
    }

    func reschedule(_ item: ChecklistItem, to date: Date, title: String? = nil, account: AccountSession) async throws {
        guard let previousDue = item.due_at else { throw AccountError.message("This item has no reminder.") }
        struct Edit: Encodable { let id, title, previousTitle: String; let due_at, previousDue: Int64 }
        let edit = Edit(id: item.id, title: title ?? item.title, previousTitle: item.title,
                        due_at: Int64(date.timeIntervalSince1970 * 1000), previousDue: previousDue)
        _ = try await post("v1/reminders/edit", base: account.server, token: account.token,
                           body: JSONEncoder().encode(edit))
    }

    func createList(id: UUID, name: String, titles: [String], account: AccountSession) async throws {
        struct Request: Encodable { let id: UUID; let name: String; let titles: [String] }
        _ = try await post("v1/lists/create", base: account.server, token: account.token,
                           body: JSONEncoder().encode(Request(id: id, name: name, titles: titles)))
    }

    func changeListItem(_ item: ChecklistItem, change: [String:String]?, account: AccountSession) async throws {
        let body: [String:Any] = ["id": item.id, "previousTitle": item.title, "previousList": item.list, "change": change as Any? ?? NSNull()]
        _ = try await post("v1/items/change", base: account.server, token: account.token,
                           body: JSONSerialization.data(withJSONObject: body))
    }

    func createItem(id: UUID, title: String, list: String, due: Date?, sourceNote: String? = nil, account: AccountSession) async throws -> ChecklistItem {
        let dueValue: Any = due.map { NSNumber(value: Int64($0.timeIntervalSince1970 * 1000)) } as Any? ?? NSNull()
        var body: [String: Any] = ["id": id.uuidString, "title": title, "list": list, "due_at": dueValue]
        body["sourceNote"] = sourceNote
        let (data, _) = try await post("v1/items/create", base: account.server, token: account.token,
                                       body: JSONSerialization.data(withJSONObject: body))
        struct Response: Decodable { let item: ChecklistItem }
        return try JSONDecoder().decode(Response.self, from: data).item
    }

    func complete(_ item: ChecklistItem, account: AccountSession) async throws {
        struct Change: Encodable { let id: String; let done: Bool }
        _ = try await post("v1/chat/item", base: account.server, token: account.token,
                           body: JSONEncoder().encode(Change(id: item.id, done: !item.done)))
    }

    func library(_ path: String, body: Data, account: AccountSession) async throws -> Data {
        let (data, _) = try await post(path, base: account.server, token: account.token, body: body)
        return data
    }

    func summarize(_ text: String, account: AccountSession) async throws -> String {
        struct Summary: Decodable { let summary: String }
        let (data, _) = try await post("v1/summary", base: account.server, token: account.token,
                                       body: JSONEncoder().encode(["text": text]))
        return try JSONDecoder().decode(Summary.self, from: data).summary
    }

    func signOut(_ account: AccountSession) async throws {
        _ = try await post("api/auth/sign-out", base: account.server, token: account.token, body: Data("{}".utf8))
    }
}
