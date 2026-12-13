import AuthenticationServices
import CryptoKit
import Foundation
#if canImport(Security)
import Security
#endif
#if os(macOS)
import AppKit
#endif
#if os(iOS)
import UIKit
#endif

private struct SpotifyTokens: Codable, Sendable {
    var access: String
    var refresh: String
    var expiresAt: Date
}

private struct SpotifyTokenResponse: Decodable {
    let access_token: String
    let refresh_token: String?
    let expires_in: Double?
}

private final class SpotifySessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [ASWebAuthenticationSession] = []
    private var contexts: [AnyObject] = []

    func add(_ session: ASWebAuthenticationSession, context: AnyObject) {
        lock.lock(); defer { lock.unlock() }
        sessions.append(session)
        contexts.append(context)
    }

    func remove(_ session: ASWebAuthenticationSession) {
        lock.lock(); defer { lock.unlock() }
        sessions.removeAll { $0 === session }
        if contexts.count == sessions.count + 1 { contexts.removeLast() }
    }
}

private final class SpotifyPresentationContext: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if os(iOS)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        if let key = windows.first(where: { $0.isKeyWindow }) { return key }
        if let any = windows.first { return any }
        return UIWindow(frame: .zero)
        #else
        return NSApplication.shared.keyWindow ?? NSWindow()
        #endif
    }
}

/// Spotify OAuth (PKCE, sin client secret): el token se guarda rotando el
/// refresh en Keychain (con archivo stand-in si la firma sin group lo niega,
/// como AccountKeychain). El Client ID lo pone el usuario en Ajustes (su
/// propia app de Spotify; redirect `koda-spotify://callback`).
@MainActor
@Observable
public final class SpotifyAuth {
    public private(set) var isConnected = false
    public private(set) var accountName = ""

    public var clientId: String = UserDefaults.standard.string(forKey: Keys.clientId) ?? "" {
        didSet { UserDefaults.standard.set(clientId, forKey: Keys.clientId) }
    }

    private var tokens: SpotifyTokens?
    private let directory: URL
    nonisolated(unsafe) private static let box = SpotifySessionBox()

    private enum Keys {
        static let clientId = "koda.spotify.clientId"
    }

    public static let redirectURI = "koda-spotify://callback"
    public static let scopes = "streaming user-read-email user-read-private user-read-playback-state user-modify-playback-state user-read-currently-playing user-library-read user-library-modify playlist-read-private playlist-read-collaborative user-read-recently-played"

    public init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.tokens = Self.loadTokens(service: Self.service, fallback: fallbackFile)
        self.isConnected = tokens != nil
    }

    public func connect() async throws {
        guard !clientId.isEmpty else { throw SpotifyError.missingClientId }
        let verifier = Self.randomString(64)
        let challenge = Self.pkceChallenge(verifier)
        var comps = URLComponents(string: "https://accounts.spotify.com/authorize")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "scope", value: Self.scopes),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        guard let url = comps.url else { throw SpotifyError.noCode }
        let context = SpotifyPresentationContext()
        let code: String = try await withCheckedThrowingContinuation { cont in
            var session: ASWebAuthenticationSession?
            let s = ASWebAuthenticationSession(url: url, callbackURLScheme: "koda-spotify") { callbackURL, error in
                if let s = session { Self.box.remove(s) }
                if let error {
                    cont.resume(throwing: (error as NSError).code == ASWebAuthenticationSessionError.canceledLogin.rawValue ? SpotifyError.cancelled : error)
                    return
                }
                guard let callbackURL,
                      let code = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "code" })?.value else {
                    cont.resume(throwing: SpotifyError.noCode)
                    return
                }
                cont.resume(returning: code)
            }
            session = s
            s.presentationContextProvider = context
            s.prefersEphemeralWebBrowserSession = false
            Self.box.add(s, context: context)
            _ = s.start()
        }
        let resp = try await tokenRequest([
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": Self.redirectURI,
            "client_id": clientId,
            "code_verifier": verifier,
        ])
        let newTokens = SpotifyTokens(access: resp.access_token, refresh: resp.refresh_token ?? "", expiresAt: Date().addingTimeInterval(resp.expires_in ?? 3600))
        tokens = newTokens
        saveTokens(newTokens)
        isConnected = true
        await refreshProfile()
    }

    public func disconnect() {
        tokens = nil
        Self.deleteTokens(service: Self.service, fallback: fallbackFile)
        isConnected = false
        accountName = ""
    }

    public func accessToken() async throws -> String {
        guard var t = tokens else { throw SpotifyError.notConnected }
        if Date() < t.expiresAt.addingTimeInterval(-60) { return t.access }
        let resp = try await tokenRequest([
            "grant_type": "refresh_token",
            "refresh_token": t.refresh,
            "client_id": clientId,
        ])
        t.access = resp.access_token
        t.expiresAt = Date().addingTimeInterval(resp.expires_in ?? 3600)
        if let r = resp.refresh_token, !r.isEmpty { t.refresh = r }
        tokens = t
        saveTokens(t)
        return t.access
    }

    public func refreshProfile() async {
        guard let token = try? await accessToken() else { return }
        var req = URLRequest(url: URL(string: "https://api.spotify.com/v1/me")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        accountName = (obj["display_name"] as? String) ?? ""
    }

    private func tokenRequest(_ form: [String: String]) async throws -> SpotifyTokenResponse {
        var req = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body = form.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0.value)" }
            .joined(separator: "&")
        req.httpBody = Data(body.utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw SpotifyError.http(code, "token") }
        return try JSONDecoder().decode(SpotifyTokenResponse.self, from: data)
    }

    private var fallbackFile: URL { directory.appending(path: "spotify-tokens.json") }

    private static let service = "ivors.Koda.spotify"

    private func saveTokens(_ t: SpotifyTokens) {
        guard let data = try? JSONEncoder().encode(t) else { return }
        #if canImport(Security)
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: "tokens",
        ]
        let attrs: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecSuccess {
            try? FileManager.default.removeItem(at: fallbackFile)
            return
        }
        if status == errSecItemNotFound {
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            query[kSecValueData as String] = data
            if SecItemAdd(query as CFDictionary, nil) == errSecSuccess {
                try? FileManager.default.removeItem(at: fallbackFile)
                return
            }
        }
        #endif
        try? data.write(to: fallbackFile, options: .atomic)
    }

    private static func loadTokens(service: String, fallback: URL) -> SpotifyTokens? {
        #if canImport(Security)
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "tokens",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data,
           let t = try? JSONDecoder().decode(SpotifyTokens.self, from: data) {
            return t
        }
        query.removeValue(forKey: kSecReturnData as String)
        _ = query
        #endif
        guard let data = try? Data(contentsOf: fallback) else { return nil }
        return try? JSONDecoder().decode(SpotifyTokens.self, from: data)
    }

    private static func deleteTokens(service: String, fallback: URL) {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "tokens",
        ]
        _ = SecItemDelete(query as CFDictionary)
        #endif
        try? FileManager.default.removeItem(at: fallback)
    }

    private static func randomString(_ length: Int) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return String((0..<length).map { _ in alphabet.randomElement()! })
    }

    private static func pkceChallenge(_ verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
