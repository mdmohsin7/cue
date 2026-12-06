import Foundation
import Network
import CryptoKit
import Security

enum MacService {
    static let type = "_indexvoice._tcp"
    static func name(for token: String) -> String {
        let digest = SHA256.hash(data: Data(token.utf8))
        return "IndexDesk-" + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func endpoint(_ name: String) -> NWEndpoint {
        .service(name: name, type: type, domain: "local.", interface: nil)
    }
}

struct PairingInvite: Codable {
    let version: Int
    let service: String
    let secret: String

    init(token: String) {
        version = 1
        service = MacService.name(for: token)
        secret = Envelope.newKey()
    }

    var qrText: String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return "indexvoice:pair:" + data.base64EncodedString()
    }

    static func scan(_ text: String) -> Self? {
        let prefix = "indexvoice:pair:"
        guard text.count <= 1024, text.hasPrefix(prefix),
              let data = Data(base64Encoded: String(text.dropFirst(prefix.count))),
              let invite = try? JSONDecoder().decode(Self.self, from: data),
              invite.version == 1, invite.service.range(of: "^IndexDesk-[0-9a-f]{24}$", options: .regularExpression) != nil,
              Envelope.key(invite.secret) != nil else { return nil }
        return invite
    }
}

struct PairRequest: Codable { let claim: UUID }
struct PairResponse: Codable { let claim: UUID; let credential: String }
struct PhoneIdentity: Codable, Equatable, Identifiable {
    let id: UUID
    let name: String
    let platform: String
}
struct MacHello: Codable {
    let challenge: UUID
    var phone: PhoneIdentity? = nil
    var sentAt: Date? = nil
    var ringControlsEnabled: Bool? = nil
}
// A paired phone holds one request open. The Mac answers on a state change or
// after 25 seconds so a suspended phone can expire its last observation.
enum RingMacState: String, Codable { case idle, active, picker, approval, asleep }
struct RingStateWatch: Codable {
    let watchRingState: UUID
    let phone: PhoneIdentity
    var previous: RingMacState?
}
struct RingStateReport: Codable {
    let watchRingState: UUID
    let state: RingMacState
}
struct MacDisconnect: Codable {
    let phone: PhoneIdentity
    let disconnectedAt: Date
}
struct MacHelloReply: Codable {
    let challenge: UUID
    let computerName: String
    var savedPageRecovery: Bool? = nil
    var notebookVersion: Int? = nil
    var notebookDigest: String? = nil
}

struct NotebookChunk: Codable {
    static let chunkSize = 48 * 1024
    static let maximumSize = 64 * 1024 * 1024
    let phone: PhoneIdentity
    let digest: String
    let offset: Int
    let total: Int
    let bytes: Data

    static func digest(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct NotebookReceipt: Codable {
    let digest: String
    let nextOffset: Int
}

// Single item per app, independent of the key used for speech transcription.
enum MacCredential {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "IndexVoice") + ".handoff",
         kSecAttrAccount as String: "Mac pairing"]
    }
    enum StoreError: Error { case keychain(OSStatus), invalid }
    static func read() throws -> String? {
        var q = query
        q[kSecReturnData as String] = true
        var value: CFTypeRef?
        let result = SecItemCopyMatching(q as CFDictionary, &value)
        if result == errSecItemNotFound { return nil }
        guard result == errSecSuccess else { throw StoreError.keychain(result) }
        guard let data = value as? Data, let text = String(data: data, encoding: .utf8),
              Envelope.key(text) != nil else { throw StoreError.invalid }
        return text
    }
    static func save(_ token: String) throws {
        guard Envelope.key(token) != nil else { throw StoreError.invalid }
        var attrs: [String: Any] = [kSecValueData as String: Data(token.utf8)]
        #if os(iOS)
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        var result = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if result == errSecItemNotFound {
            result = SecItemAdd(query.merging(attrs) { _, b in b } as CFDictionary, nil)
        }
        guard result == errSecSuccess else { throw StoreError.keychain(result) }
    }
    static func remove() throws {
        let result = SecItemDelete(query as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw StoreError.keychain(result) }
    }
    static func migrate(defaults: UserDefaults, oldKey: String, create: Bool) throws -> String? {
        let token: String?
        if let stored = try read() { token = stored }
        else if let old = defaults.string(forKey: oldKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
                Envelope.key(old) != nil { try save(old); token = old }
        else if create { let fresh = Envelope.newKey(); try save(fresh); token = fresh }
        else { token = nil }
        if token != nil { defaults.removeObject(forKey: oldKey) }
        return token
    }
}

// The receiver accepts one length-prefixed encrypted request and returns an encrypted reply to EOF.
enum MacExchange {
    static func send(_ data: Data, to endpoint: NWEndpoint, key: SymmetricKey,
                     startedConnection: NWConnection? = nil, timeout: TimeInterval = 3, completion: @escaping (Data?) -> Void) {
        guard let body = try? Envelope.seal(data, key: key), body.count <= 131072 else { completion(nil); return }
        let connection = startedConnection ?? NWConnection(to: endpoint, using: .tcp)
        var finished = false
        func finish(_ data: Data?) {
            guard !finished else { return }
            finished = true
            connection.stateUpdateHandler = nil
            connection.cancel()
            completion(data)
        }
        var response = Data()
        func read() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { chunk, _, end, error in
                guard !finished else { return }
                if let chunk { response.append(chunk) }
                if error != nil || response.count > 8192 { finish(nil) }
                else if end { finish(try? Envelope.open(response, key: key)) }
                else { read() }
            }
        }
        var length = UInt32(body.count).bigEndian
        let frame = withUnsafeBytes(of: &length) { Data($0) } + body
        connection.stateUpdateHandler = { if case .failed = $0 { finish(nil) } }
        if startedConnection == nil { connection.start(queue: .main) }
        connection.send(content: frame, completion: .contentProcessed { error in
            if error == nil { read() } else { finish(nil) }
        })
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { finish(nil) }
    }
}
