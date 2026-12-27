//
//  GoogleDriveAuth.swift
//  Aidoku
//
//  Fork: signs in to the user's own Google Drive. The app may only see files it made itself.
//

import AuthenticationServices
import CryptoKit
import Foundation

enum GoogleDriveError: LocalizedError, Equatable {
    case notSetUp
    case cancelled
    case signedOut
    case signInFailed(String)
    case offline
    case full
    case apiOff
    case failed(String)

    var errorDescription: String? {
        switch self {
            case .notSetUp: ForkL10n.string("DRIVE_ERROR_NOT_SET_UP")
            case .cancelled: ForkL10n.string("DRIVE_ERROR_CANCELLED")
            case .signedOut: ForkL10n.string("DRIVE_ERROR_SIGNED_OUT")
            case let .signInFailed(message): ForkL10n.format("DRIVE_ERROR_SIGN_IN", message)
            case .offline: ForkL10n.string("DRIVE_ERROR_OFFLINE")
            case .full: ForkL10n.string("DRIVE_ERROR_FULL")
            case .apiOff: ForkL10n.string("DRIVE_ERROR_API_OFF")
            case let .failed(message): ForkL10n.format("DRIVE_ERROR_FAILED", message)
        }
    }
}

actor GoogleDriveAuth {
    static let shared = GoogleDriveAuth()

    static let scope = "https://www.googleapis.com/auth/drive.file"
    static let clientIDKey = "GoogleDrive.clientID"
    private static let emailKey = "GoogleDrive.email"
    private static let refreshTokenAccount = "googledrive.refreshToken"

    private struct TokenResponse: Decodable {
        let accessToken: String
        let expiresIn: Double
        let refreshToken: String?
        let scope: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case expiresIn = "expires_in"
            case refreshToken = "refresh_token"
            case scope
        }
    }

    private struct TokenFailure: Decodable {
        let error: String
        let description: String?

        enum CodingKeys: String, CodingKey {
            case error
            case description = "error_description"
        }
    }

    /// What the browser sign-in needs, made once per attempt.
    struct Request: Equatable, Sendable {
        let clientID: String
        let verifier: String
        let state: String

        init(clientID: String) {
            self.clientID = clientID
            verifier = Self.random()
            state = Self.random()
        }

        var callbackScheme: String {
            "com.googleusercontent.apps." + clientID.replacingOccurrences(of: ".apps.googleusercontent.com", with: "")
        }

        var redirectURI: String {
            "\(callbackScheme):/oauth2redirect"
        }

        var url: URL {
            let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
            var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
            components.queryItems = [
                .init(name: "client_id", value: clientID),
                .init(name: "redirect_uri", value: redirectURI),
                .init(name: "response_type", value: "code"),
                .init(name: "scope", value: GoogleDriveAuth.scope),
                .init(name: "code_challenge", value: challenge),
                .init(name: "code_challenge_method", value: "S256"),
                .init(name: "state", value: state)
            ]
            return components.url!
        }

        func code(from callback: URL) throws -> String {
            let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
            if let error = value("error") {
                throw error == "access_denied" ? GoogleDriveError.cancelled : GoogleDriveError.signInFailed(error)
            }
            guard value("state") == state, let code = value("code") else {
                throw GoogleDriveError.signInFailed("unexpected answer")
            }
            return code
        }

        private static func random() -> String {
            var generator = SystemRandomNumberGenerator()
            return base64URL(Data((0..<48).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
        }

        private static func base64URL(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
    }

    private let keychain: SyncKeychainStoreProtocol
    private let session: URLSession
    private nonisolated(unsafe) let defaults: UserDefaults
    private var token: (value: String, expires: Date)?
    private var refresh: Task<String, Error>?

    init(
        keychain: SyncKeychainStoreProtocol = SyncKeychainStore(
            service: "\(Bundle.main.bundleIdentifier ?? "io.github.vatac.Dokuha").googledrive"
        ),
        defaults: UserDefaults = .standard,
        session: URLSession = URLSessionSyncHTTPClient.makeDefaultSession()
    ) {
        self.keychain = keychain
        self.defaults = defaults
        self.session = session
    }

    /// The ID Google gave the user for their own copy of the app: from the build, or typed in.
    static var clientID: String? {
        let built = Bundle.main.object(forInfoDictionaryKey: "GoogleDriveClientID") as? String
        return [built, UserDefaults.standard.string(forKey: clientIDKey)].lazy
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: isClientID)
    }

    static func isClientID(_ text: String) -> Bool {
        text.range(of: #"^[0-9]+-[a-z0-9]+\.apps\.googleusercontent\.com$"#, options: .regularExpression) != nil
    }

    /// The signed-in account, or nil.
    nonisolated var email: String? {
        defaults.string(forKey: Self.emailKey)
    }

    func signIn(_ request: Request, code: String) async throws {
        let answer = try await send([
            "client_id": request.clientID,
            "code": code,
            "code_verifier": request.verifier,
            "grant_type": "authorization_code",
            "redirect_uri": request.redirectURI
        ])
        guard let refreshToken = answer.refreshToken, answer.scope?.contains(Self.scope) != false else {
            throw GoogleDriveError.signInFailed(ForkL10n.string("DRIVE_ERROR_NO_PERMISSION"))
        }
        try keychain.writeString("\(request.clientID)\n\(refreshToken)", account: Self.refreshTokenAccount)
        remember(answer)
    }

    func setEmail(_ email: String) {
        defaults.set(email, forKey: Self.emailKey)
    }

    /// Only this device forgets the account. Telling Google would sign out the user's other devices too.
    func signOut() {
        try? keychain.delete(account: Self.refreshTokenAccount)
        defaults.removeObject(forKey: Self.emailKey)
        token = nil
        refresh = nil
    }

    func forgetAccessToken() {
        token = nil
    }

    func accessToken() async throws -> String {
        if let token, token.expires > Date() {
            return token.value
        }
        if let refresh {
            return try await refresh.value
        }
        let task = Task { try await renew() }
        refresh = task
        defer { refresh = nil }
        return try await task.value
    }

    private func renew() async throws -> String {
        let saved = try keychain.readString(account: Self.refreshTokenAccount)?.split(separator: "\n").map(String.init) ?? []
        guard saved.count == 2 else { throw GoogleDriveError.signedOut }
        let answer = try await send(["client_id": saved[0], "refresh_token": saved[1], "grant_type": "refresh_token"])
        remember(answer)
        return answer.accessToken
    }

    private func remember(_ answer: TokenResponse) {
        token = (answer.accessToken, Date().addingTimeInterval(answer.expiresIn - 60))
    }

    private func send(_ form: [String: String]) async throws -> TokenResponse {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = form
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&")
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is URLError {
            throw GoogleDriveError.offline
        }
        if (response as? HTTPURLResponse)?.statusCode == 200 {
            return try JSONDecoder().decode(TokenResponse.self, from: data)
        }
        let failure = try? JSONDecoder().decode(TokenFailure.self, from: data)
        if failure?.error == "invalid_grant" {
            signOut()
            throw GoogleDriveError.signedOut
        }
        throw GoogleDriveError.signInFailed(failure?.description ?? failure?.error ?? "no answer")
    }
}

/// Shows Google's own sign-in page. The app never sees the password.
@MainActor
final class GoogleSignInPage: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    func open(_ request: GoogleDriveAuth.Request) async throws -> String {
        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: request.url, callbackURLScheme: request.callbackScheme) { url, error in
                if let url {
                    continuation.resume(returning: url)
                } else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                    continuation.resume(throwing: GoogleDriveError.cancelled)
                } else {
                    continuation.resume(throwing: GoogleDriveError.signInFailed(error?.localizedDescription ?? ""))
                }
            }
            session.presentationContextProvider = self
            self.session = session
            // when it can't start, iOS still calls the handler above
            session.start()
        }
        session = nil
        return try request.code(from: callback)
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first(where: \.isKeyWindow) ?? ASPresentationAnchor()
        }
    }
}
