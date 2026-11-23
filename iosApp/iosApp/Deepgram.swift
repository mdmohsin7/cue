import Foundation
import Security

enum TranscriptionProvider: String, CaseIterable, Identifiable {
    case deepgram, assemblyai, onDevice, appleSpeech
    var id: Self { self }
    var name: String {
        switch self {
        case .deepgram: return "Deepgram"
        case .assemblyai: return "AssemblyAI"
        case .onDevice: return "Cactus Whistle"
        case .appleSpeech: return "Apple Speech"
        }
    }
    var isLocal: Bool { self == .onDevice || self == .appleSpeech }

    static var selected: Self { Self(rawValue: UserDefaults.standard.string(forKey: "voice.provider") ?? "") ?? .deepgram }

    func upload(key: String, wav: URL) throws -> (URLRequest, URL) {
        guard !isLocal else { throw URLError(.unsupportedURL) }
        if self == .deepgram { return (Deepgram.request(key: key), wav) }
        let boundary = UUID().uuidString
        let body = FileManager.default.temporaryDirectory.appendingPathComponent("assembly-" + boundary)
        guard FileManager.default.createFile(atPath: body.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        do {
            let output = try FileHandle(forWritingTo: body)
            defer { try? output.close() }
            let input = try FileHandle(forReadingFrom: wav)
            defer { try? input.close() }
            let prefix = "--" + boundary + "\r\nContent-Disposition: form-data; name=\"config\"\r\nContent-Type: application/json\r\n\r\n{\"language_codes\":[\"en\"]}\r\n--" + boundary + "\r\nContent-Disposition: form-data; name=\"audio\"; filename=\"ring.wav\"\r\nContent-Type: audio/wav\r\n\r\n"
            try output.write(contentsOf: Data(prefix.utf8))
            while let chunk = try input.read(upToCount: 64 * 1024), !chunk.isEmpty { try output.write(contentsOf: chunk) }
            try output.write(contentsOf: Data(("\r\n--" + boundary + "--\r\n").utf8))
        } catch { try? FileManager.default.removeItem(at: body); throw error }
        var request = URLRequest(url: URL(string: "https://sync.assemblyai.com/v1/transcribe")!, timeoutInterval: 90)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "Authorization")
        request.setValue("universal-3-6-pro", forHTTPHeaderField: "X-AAI-Model")
        request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        return (request, body)
    }

    func transcript(data: Data?, status: Int) throws -> String {
        guard !isLocal else { throw URLError(.unsupportedURL) }
        if self == .deepgram { return try Deepgram.transcript(data: data, status: status) }
        guard (200..<300).contains(status) else { throw Deepgram.Failure.http(status) }
        struct Reply: Decodable { let text: String }
        guard let data, let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw Deepgram.Failure.unreadable }
        let words = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { throw Deepgram.Failure.noSpeech }
        return words
    }
}

enum Deepgram {
    private static let endpoint = URL(string: "https://api.deepgram.com/v1/listen?model=nova-3&language=en&smart_format=true&mip_opt_out=true")!

    static func request(key: String) -> URLRequest {
        var request = URLRequest(url: endpoint, timeoutInterval: 90)
        request.httpMethod = "POST"
        request.setValue("Token " + key, forHTTPHeaderField: "Authorization")
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        return request
    }

    private struct Reply: Decodable {
        struct Results: Decodable {
            struct Channel: Decodable {
                struct Alternative: Decodable { let transcript: String }
                let alternatives: [Alternative]
            }
            let channels: [Channel]
        }
        let results: Results
    }

    enum Failure: Error, Equatable {
        case noSpeech, unreadable, http(Int)

        var terminalOutcome: String? {
            switch self {
            case .noSpeech: return "noSpeech"
            case let .http(code) where [400, 413, 415, 422].contains(code): return "rejectedAudio"
            default: return nil
            }
        }

        var message: String {
            switch self {
            case .noSpeech: return "No speech was recognized in this recording."
            case .unreadable: return "The transcription service returned an unreadable response."
            case .http(401), .http(403): return "The transcription service rejected the API key. Check its permissions or replace it."
            case .http(402): return "Check the credit balance on your transcription account."
            case .http(429): return "The transcription service is rate limiting requests. Retry in a moment."
            case let .http(code): return "The transcription service returned HTTP " + String(code) + "."
            }
        }
    }

    static func transcript(data: Data?, status: Int) throws -> String {
        guard (200..<300).contains(status) else { throw Failure.http(status) }
        guard let data, let reply = try? JSONDecoder().decode(Reply.self, from: data),
              let alternative = reply.results.channels.first?.alternatives.first else { throw Failure.unreadable }
        let words = alternative.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { throw Failure.noSpeech }
        return words
    }
}

enum DeepgramKey {
    private static func query(_ provider: TranscriptionProvider) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "IndexVoice") + "." + provider.rawValue,
         kSecAttrAccount as String: "transcription"]
    }

    static func read(_ provider: TranscriptionProvider = .deepgram) -> String? {
        var lookup = query(provider)
        lookup[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &item) == errSecSuccess,
              let bytes = item as? Data else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    static func save(_ key: String, provider: TranscriptionProvider = .deepgram) -> Bool {
        let query = query(provider)
        let attributes: [String: Any] = [kSecValueData as String: Data(key.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let entry = query.merging(attributes) { _, value in value }
            return SecItemAdd(entry as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }

    static func remove(_ provider: TranscriptionProvider = .deepgram) -> Bool {
        let query = query(provider)
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
