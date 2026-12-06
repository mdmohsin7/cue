import Foundation
import CryptoKit
import Security

extension Notification.Name {
    static let jotringCloudChanged = Notification.Name("JotringCloudNotebookChanged")
}

enum CloudIssue: LocalizedError {
    case address, invalidReply, unauthorized, noAccount, keychain, http(Int, String), server(String)
    var errorDescription: String? {
        switch self {
        case .address: return "Enter the HTTPS address of your Cue server."
        case .invalidReply: return "The server returned an unreadable response."
        case .unauthorized: return "Your session has expired. Sign in again."
        case .noAccount: return "Sign in to use Recall."
        case .keychain: return "Unlock your iPhone to update your account."
        case .server(let message), .http(_, let message): return message
        }
    }
}

struct CloudUser: Codable { let id: String; let email: String }
struct CloudLogin: Codable { let user: CloudUser }

struct CloudSession: Codable {
    let origin: URL
    let user: CloudUser
    let token: String
    let generation: String
    var scope: String { SHA256.hash(data: Data((origin.absoluteString + "|" + user.id).utf8)).map { String(format: "%02x", $0) }.joined() }

    private static var key: [String: Any] { [
        kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: "jotring.account.v1",
        kSecAttrService as String: Bundle.main.bundleIdentifier ?? "app.jotring.mobile"
    ] }
    static func read() -> Self? {
        var query = key
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
    func save() throws {
        let attributes: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(self),
                                         kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(Self.key as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            guard SecItemAdd(Self.key.merging(attributes) { $1 } as CFDictionary, nil) == errSecSuccess else { throw CloudIssue.keychain }
        } else if status != errSecSuccess { throw CloudIssue.keychain }
    }
    static func remove() throws {
        let status = SecItemDelete(key as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CloudIssue.keychain }
    }
}

struct RecallSource: Codable, Identifiable {
    let id: String
    let text: String
    let created_at: Int64
}
struct RecallAnswer: Codable {
    var calendar: CaptureCalendarEvent? = nil
    var calendar_edit: CaptureCalendarEvent? = nil
    var answer: String
    let sources: [RecallSource]
    let mode: String
    var item_changes: [ChatItemChange]? = nil
}
struct RecallDisplay: Codable, Identifiable {
    var id = UUID()
    var turnID: String? = nil
    let question: String
    let result: RecallAnswer
}

struct ChatTurn: Codable, Identifiable {
    var calendar: CaptureCalendarEvent? = nil
    var calendar_edit: CaptureCalendarEvent? = nil
    let id: String
    let question: String
    var answer: String
    let sources: [RecallSource]
    let created_at: Int64
    var item_changes: [ChatItemChange]? = nil
}

struct ChatItemChange: Codable, Identifiable {
    let id: String
    let list: String
    let title: String
    let due_at: Int64?
    let done: Bool
    let removed: Bool
    var section: NotebookSection { due_at != nil ? .reminders : .lists }
}

struct NoteActions: Decodable {
    let sources: [RecallSource]?
    let calendar: CaptureCalendarEvent?
    struct Clarification: Decodable {
        let question, title: String
        let suggested_due: Int64?
    }
    let receipt: CaptureReceipt?
    let question: String?
    let retry_scheduled: Bool?
    let question_id: String?
    let problem: String?
    let clarification: Clarification?
    enum State: String, Decodable { case none, pending, done, failed }
    let state: State
    let items: [ChatItem]
}

struct ChatItem: Codable, Identifiable, Equatable {
    var sourceNote: String?
    let id: String
    let list: String
    let title: String
    let due_at: Int64?
    let done: Bool
    var isReminder: Bool { due_at != nil }
    var due: Date? { due_at.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
}

enum NotebookSection: String, CaseIterable, Identifiable {
    case notes = "Notes", lists = "Lists", reminders = "Reminders"
    var id: Self { self }
}

struct CollectionDestination: Identifiable {
    let id = UUID()
    let section: NotebookSection
    let list: String?
    let itemID: String?
}

struct NoteAttention: Codable { let id, question: String }

struct ChatState: Codable, PagedConversation {
    var attention: [NoteAttention]?
    var older_before: Int64?
    var expandedHistory: Bool?
    var turns: [ChatTurn] = []
    var items: [ChatItem] = []
    var archivedLists: [String]?
    var lists: [String]?
    var listNames: [String] {
        Set((lists ?? []) + items.filter { !$0.isReminder }.map(\.list)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

final class CloudTransport: NSObject, URLSessionTaskDelegate {
    static let shared = CloudTransport()
    lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    static func origin(_ string: String) throws -> URL {
        guard var components = URLComponents(string: string.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = components.host, !host.isEmpty, components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil, ["", "/"].contains(components.path)
        else { throw CloudIssue.address }
        var allowed = components.scheme?.lowercased() == "https"
        #if DEBUG
        if components.scheme == "http", ["localhost", "127.0.0.1", "[::1]"].contains(host.lowercased()) { allowed = true }
        #endif
        guard allowed else { throw CloudIssue.address }
        components.path = ""
        components.host = host.lowercased()
        guard let result = components.url else { throw CloudIssue.address }
        return result
    }

    func send(_ origin: URL, path: String, body: Data, token: String? = nil) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: origin.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = ["v1/chat", "v1/summary", "v1/recall"].contains(path) ? 90 : 25
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if path.hasPrefix("api/auth/") { request.setValue(origin.absoluteString, forHTTPHeaderField: "Origin") }
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw CloudIssue.invalidReply }
        guard (200..<300).contains(response.statusCode) else {
            if response.statusCode == 401 && token != nil { throw CloudIssue.unauthorized }
            struct Failure: Decodable { let message: String?; let error: String? }
            let error = try? JSONDecoder().decode(Failure.self, from: data)
            throw CloudIssue.http(response.statusCode, error?.message ?? error?.error ?? "The server returned HTTP \(response.statusCode).")
        }
        return (data, response)
    }
}
