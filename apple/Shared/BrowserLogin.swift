import AuthenticationServices
import CryptoKit
import Foundation
import Security
#if os(macOS)
import AppKit
#else
import UIKit
#endif

enum SocialLoginError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

enum LoginProof {
    static func random() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw SocialLoginError.message("Couldn’t start a secure sign-in. Try again.")
        }
        return encoded(Data(bytes))
    }
    static func encoded(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

@MainActor final class BrowserLogin: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var browser: ASWebAuthenticationSession?
    private let window: ASPresentationAnchor

    init(window: ASPresentationAnchor) { self.window = window }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }

    func google(origin: URL) async throws -> Data {
        let state = try LoginProof.random()
        let verifier = try LoginProof.random()
        let challenge = LoginProof.encoded(Data(SHA256.hash(data: Data(verifier.utf8))))
        var start = URLComponents(url: origin.appendingPathComponent("v1/login/google"), resolvingAgainstBaseURL: false)!
        start.queryItems = [URLQueryItem(name: "state", value: state), URLQueryItem(name: "challenge", value: challenge)]
        defer { browser = nil }
        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: start.url!, callbackURLScheme: "jotringauth") { url, error in
                if let url { continuation.resume(returning: url) }
                else { continuation.resume(throwing: error ?? CancellationError()) }
            }
            browser = session
            session.presentationContextProvider = self
            if !session.start() { continuation.resume(throwing: SocialLoginError.message("Couldn’t open the sign-in browser.")) }
        }
        guard let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              parts.scheme == "jotringauth", parts.host == "login", parts.path == "/complete",
              parts.queryItems?.first(where: { $0.name == "state" })?.value == state else {
            throw SocialLoginError.message("Sign-in did not match this request. Try again.")
        }
        if parts.queryItems?.contains(URLQueryItem(name: "error", value: "unavailable")) == true {
            throw SocialLoginError.message("Google sign-in hasn’t been configured on this server.")
        }
        guard let code = parts.queryItems?.first(where: { $0.name == "code" })?.value, code.count == 43 else {
            throw SocialLoginError.message("Google sign-in was declined or cancelled.")
        }
        return try JSONEncoder().encode(["code":code, "verifier":verifier])
    }
}
