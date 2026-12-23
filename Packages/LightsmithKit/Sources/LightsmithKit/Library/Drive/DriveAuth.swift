import CryptoKit
import Foundation
import Security

/// What sign-in leaves behind: the refresh token, and the current access token while it lasts.
public struct DriveTokens: Codable, Sendable, Equatable {
    public var refreshToken: String
    public var accessToken: String?
    public var expiry: Date?

    public init(refreshToken: String, accessToken: String? = nil, expiry: Date? = nil) {
        self.refreshToken = refreshToken
        self.accessToken = accessToken
        self.expiry = expiry
    }
}

/// Where `DriveAuth` keeps tokens.
public protocol DriveTokenStorage: Sendable {
    func load() -> DriveTokens?
    /// nil deletes them (signed out).
    func save(_ tokens: DriveTokens?)
}

/// Tokens in the Keychain, readable after first unlock (so background uploads can refresh).
public struct KeychainDriveTokenStorage: DriveTokenStorage {
    public var service: String
    public var account: String

    public init(service: String = "fujidrop.library.drive", account: String = "tokens") {
        self.service = service
        self.account = account
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public func load() -> DriveTokens? {
        var q = query
        q[kSecReturnData as String] = true
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return try? JSONDecoder().decode(DriveTokens.self, from: data)
    }

    public func save(_ tokens: DriveTokens?) {
        SecItemDelete(query as CFDictionary)
        guard let tokens, let data = try? JSONEncoder().encode(tokens) else { return }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(item as CFDictionary, nil)
    }
}

/// Tokens in memory, for tests and previews.
public final class MemoryDriveTokenStorage: DriveTokenStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: DriveTokens?

    public init(_ tokens: DriveTokens? = nil) { self.tokens = tokens }

    public func load() -> DriveTokens? { lock.withLock { tokens } }
    public func save(_ tokens: DriveTokens?) { lock.withLock { self.tokens = tokens } }
}

/// Google sign-in for the Drive store: OAuth with PKCE for an iOS client, `drive.file` scope,
/// and refresh. The app presents the web sheet (`ASWebAuthenticationSession` with `signInURL()`
/// and `callbackScheme`) and passes what comes back to `finishSignIn(callback:)`.
public actor DriveAuth: DriveTokenProvider {
    public static let driveFileScope = "https://www.googleapis.com/auth/drive.file"
    /// Full Drive access: only for the owner's one-off import of an archive already in Drive
    /// (docs/DRIVE-ADOPT-PLAN.md), never the library's own sign-in. A restricted scope.
    public static let fullDriveScope = "https://www.googleapis.com/auth/drive"

    /// The iOS OAuth client ID ("….apps.googleusercontent.com").
    public nonisolated let clientID: String
    public nonisolated let scopes: [String]
    private let storage: DriveTokenStorage
    private let transport: DriveTransport
    private let now: @Sendable () -> Date
    private let authorizeURL = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    private let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!

    private var tokens: DriveTokens?
    private var pending: (verifier: String, state: String)?
    private var refreshing: Task<DriveTokens, Error>?
    /// Moves on at each sign-in and sign-out, so a refresh started before one can't put
    /// tokens back (or take new ones away) when it finishes after it.
    private var generation = 0

    public init(clientID: String, scopes: [String] = [DriveAuth.driveFileScope], storage: DriveTokenStorage,
                transport: DriveTransport = URLSessionDriveTransport(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.clientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.scopes = scopes
        self.storage = storage
        self.transport = transport
        self.now = now
        tokens = storage.load()
    }

    /// Google's iOS redirect scheme: the client ID reversed.
    public nonisolated var callbackScheme: String {
        "com.googleusercontent.apps." + clientID.replacingOccurrences(of: ".apps.googleusercontent.com", with: "")
    }

    public nonisolated var redirectURI: String { callbackScheme + ":/oauth2redirect" }

    public var isSignedIn: Bool { tokens != nil }

    /// The URL for the web sign-in sheet. Makes a new PKCE verifier and state each time.
    public func signInURL() -> URL {
        let verifier = Self.randomString()
        let state = Self.randomString(bytes: 16)
        pending = (verifier, state)
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        var c = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)!
        c.queryItems = [
            .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: scopes.joined(separator: " ")),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state),
        ]
        return c.url!
    }

    /// Exchanges the code in the sheet's callback URL for tokens and keeps them.
    public func finishSignIn(callback: URL) async throws {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let error = value("error") { throw DriveError.signInFailed(error) }
        guard let pending else { throw DriveError.signInFailed("no sign-in in progress") }
        guard value("state") == pending.state else { throw DriveError.signInFailed("state mismatch") }
        guard let code = value("code") else { throw DriveError.signInFailed("no code") }
        let body = try await tokenRequest([
            "code": code, "client_id": clientID, "redirect_uri": redirectURI,
            "grant_type": "authorization_code", "code_verifier": pending.verifier,
        ])
        guard let refresh = body["refresh_token"] as? String else { throw DriveError.signInFailed("no refresh token") }
        self.pending = nil
        generation += 1
        refreshing = nil
        set(DriveTokens(refreshToken: refresh, accessToken: body["access_token"] as? String,
                        expiry: now().addingTimeInterval((body["expires_in"] as? Double) ?? 3600)))
    }

    /// Forgets the tokens. The library's files stay in Drive.
    public func signOut() {
        generation += 1
        refreshing?.cancel()
        refreshing = nil
        set(nil)
    }

    /// An access token good for at least another minute, refreshed if needed. Throws
    /// `signedOut` when there's no refresh token or Google refuses it (`invalid_grant`).
    public func accessToken() async throws -> String {
        guard let current = tokens else { throw DriveError.signedOut }
        if let token = current.accessToken, let expiry = current.expiry, expiry.timeIntervalSince(now()) > 60 { return token }
        let generation = self.generation
        let task = refreshing ?? Task { try await self.refresh(current.refreshToken, generation: generation) }
        refreshing = task
        defer { if refreshing == task { refreshing = nil } }
        let fresh = try await task.value
        return fresh.accessToken ?? ""
    }

    public func tokenRejected() {
        tokens?.accessToken = nil
        tokens?.expiry = nil
    }

    private func refresh(_ refreshToken: String, generation: Int) async throws -> DriveTokens {
        let body: [String: Any]
        do {
            body = try await tokenRequest(["refresh_token": refreshToken, "client_id": clientID, "grant_type": "refresh_token"])
        } catch DriveError.http(let status, let reason, _) where status == 400 || status == 401 {
            // invalid_grant: revoked, or the 7-day limit of an OAuth app in "testing".
            if reason == "invalid_grant" || status == 401, generation == self.generation { set(nil) }
            throw DriveError.signedOut
        }
        // Signed out (or in again) meanwhile: this refresh belongs to the old sign-in.
        guard generation == self.generation else { throw DriveError.signedOut }
        guard let access = body["access_token"] as? String else { throw DriveError.malformed("no access token") }
        let fresh = DriveTokens(refreshToken: body["refresh_token"] as? String ?? refreshToken, accessToken: access,
                                expiry: now().addingTimeInterval((body["expires_in"] as? Double) ?? 3600))
        set(fresh)
        return fresh
    }

    private func set(_ tokens: DriveTokens?) {
        self.tokens = tokens
        storage.save(tokens)
    }

    private func tokenRequest(_ fields: [String: String]) async throws -> [String: Any] {
        var c = URLComponents()
        c.queryItems = fields.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        let body = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        let request = DriveRequest(method: "POST", url: tokenURL, headers: ["Content-Type": "application/x-www-form-urlencoded"],
                                   body: Data((body ?? "").utf8))
        let response = try await transport.send(request)
        let json = response.json
        guard (200..<300).contains(response.status) else {
            throw DriveError.http(status: response.status, reason: json["error"] as? String,
                                  message: json["error_description"] as? String ?? "")
        }
        return json
    }

    static func randomString(bytes count: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return base64URL(Data(bytes))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
