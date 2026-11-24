import Foundation

struct AccountNote: Identifiable, Codable, Equatable {
    let id: String
    var text: String
    let created_at: Int64
    var updated_at: Int64
    var deleted: Bool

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
            throw AccountError.message("Enter the HTTPS address for your Jotring server. For Convex Cloud, use the .convex.site address.")
        }
        var origin = URLComponents()
        origin.scheme = parts.scheme
        origin.host = host
        origin.port = parts.port
        return origin.url ?? url
    }

    private func post(_ path: String, base: URL, token: String?, body: Data) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: base.appendingPathComponent(path))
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

    func exchange(server: URL, proof: Data) async throws -> AccountSession {
        let (data, response) = try await post("v1/login/exchange", base: server, token: nil, body: proof)
        return try readLogin(data, response: response, server: server)
    }

    private func readLogin(_ data: Data, response: HTTPURLResponse, server: URL) throws -> AccountSession {
        struct User: Decodable { let id: String; let email: String }
        struct Result: Decodable { let user: User }
        let user = try JSONDecoder().decode(Result.self, from: data).user
        guard let token = response.value(forHTTPHeaderField: "set-auth-token"), !token.isEmpty else {
            throw AccountError.message("The server did not issue a session. Check its Better Auth bearer configuration.")
        }
        return AccountSession(server: server, user: user.id, email: user.email, token: token)
    }

    func sync(_ account: AccountSession, cursor: Int64, changes: [AccountNote]) async throws -> SyncPage {
        struct Body: Encodable { let cursor: Int64; let changes: [AccountNote] }
        let (data, _) = try await post("v1/sync", base: account.server, token: account.token,
                                       body: JSONEncoder().encode(Body(cursor: cursor, changes: changes)))
        return try JSONDecoder().decode(SyncPage.self, from: data)
    }

    func recall(_ query: String, account: AccountSession) async throws -> RecallAnswer {
        let (data, _) = try await post("v1/recall", base: account.server, token: account.token,
                                       body: JSONEncoder().encode(["query":query]))
        return try JSONDecoder().decode(RecallAnswer.self, from: data)
    }

    func signOut(_ account: AccountSession) async throws {
        _ = try await post("api/auth/sign-out", base: account.server, token: account.token, body: Data("{}".utf8))
    }
}
