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
    /// El Client ID con el que se autorizo: viaja con el token para que una
    /// reinstalacion (UserDefaults borrado, Keychain vivo) no lo huérfane.
    var clientId: String?
}

private struct SpotifyTokenResponse: Decodable {
    let access_token: String
    let refresh_token: String?
    let expires_in: Double?
}

private struct SpotifyTokenErrorBody: Decodable {
    let error: String?
    let error_description: String?
}

/// Sesiones de autenticacion vivas y sus contextos de presentacion, por identidad.
private final class SpotifySessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var contexts: [ObjectIdentifier: AnyObject] = [:]
    private var sessions: [ObjectIdentifier: ASWebAuthenticationSession] = [:]

    func add(_ session: ASWebAuthenticationSession, context: AnyObject) {
        lock.lock(); defer { lock.unlock() }
        let key = ObjectIdentifier(session)
        sessions[key] = session
        contexts[key] = context
    }

    func remove(_ session: ASWebAuthenticationSession) {
        lock.lock(); defer { lock.unlock() }
        let key = ObjectIdentifier(session)
        sessions.removeValue(forKey: key)
        contexts.removeValue(forKey: key)
    }

    /// Cancela las sesiones en curso (cancelacion de la tarea que espera el codigo).
    func cancelAll() {
        lock.lock()
        let live = Array(sessions.values)
        lock.unlock()
        live.forEach { $0.cancel() }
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
/// refresh en Keychain (con archivo stand-in endurecido solo si no hay
/// Keychain, como AccountKeychain). El Client ID lo pone el usuario (su
/// propia app de Spotify; redirect `koda-spotify://callback`).
@MainActor
@Observable
public final class SpotifyAuth {
    public private(set) var isConnected = false
    public private(set) var accountName = ""

    public var clientId: String = UserDefaults.standard.string(forKey: Keys.clientId) ?? "" {
        didSet {
            // Siempre persistir el valor ya recortado (antes el recorte hacia
            // return y el ID pegado con espacios nunca se guardaba).
            let trimmed = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != clientId { clientId = trimmed }
            UserDefaults.standard.set(trimmed, forKey: Keys.clientId)
        }
    }

    /// Conectado pero sin Client ID que valga (reinstalacion o registro viejo):
    /// la UI muestra el campo para pegarlo sin desconectar.
    public var needsClientId: Bool {
        isConnected
            && (tokens?.clientId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// True mientras hay un login en curso: la UI deshabilita el boton y
    /// `connect()` no admite una segunda sesion encima.
    public private(set) var isConnecting = false

    private var tokens: SpotifyTokens?
    private let directory: URL
    nonisolated(unsafe) private static let box = SpotifySessionBox()

    /// Un solo refresco en vuelo para todos los que pidan token a la vez.
    @ObservationIgnored private var refreshInFlight: Task<String, Error>?
    /// Generacion de la sesion: desconectar (o conectar de nuevo) invalida lo
    /// que este en vuelo, para que nada resucite la cuenta tras desconectar.
    @ObservationIgnored private var authGeneration = 0

    private enum Keys {
        static let clientId = "koda.spotify.clientId"
    }

    public static let redirectURI = "koda-spotify://callback"
    public static let scopes = "streaming user-read-email user-read-private user-read-playback-state user-modify-playback-state user-read-currently-playing user-library-read user-library-modify playlist-read-private playlist-read-collaborative user-read-recently-played"

    /// Solo no reservados sin codificar: `&`/`=`/`+` dentro de un valor no
    /// pueden romper el formulario ni la consulta.
    static let strictAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))

    public init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.tokens = Self.loadTokens(service: Self.service, fallback: fallbackFile)
        self.isConnected = tokens != nil
        // El registro manda: si trae su Client ID (o el guardado no trae),
        // se restaura y se persiste explicitamente (didSet no corre en init).
        if let bound = tokens?.clientId?.trimmingCharacters(in: .whitespacesAndNewlines), !bound.isEmpty {
            clientId = bound
            UserDefaults.standard.set(bound, forKey: Keys.clientId)
        }
    }

    public func connect() async throws {
        guard !isConnecting else { throw SpotifyError.cancelled }
        let clientId = self.clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientId.isEmpty else { throw SpotifyError.missingClientId }
        isConnecting = true
        defer { isConnecting = false }
        authGeneration += 1
        let generation = authGeneration

        let verifier = Self.randomString(64)
        let challenge = Self.pkceChallenge(verifier)
        let state = Self.randomString(32)
        var comps = URLComponents(string: "https://accounts.spotify.com/authorize")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "scope", value: Self.scopes),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        guard let url = comps.url else { throw SpotifyError.noCode }
        let context = SpotifyPresentationContext()
        let code: String = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                var session: ASWebAuthenticationSession?
                let s = ASWebAuthenticationSession(url: url, callbackURLScheme: "koda-spotify") { callbackURL, error in
                    if let s = session { Self.box.remove(s) }
                    if let error {
                        cont.resume(throwing: (error as NSError).code == ASWebAuthenticationSessionError.canceledLogin.rawValue ? SpotifyError.cancelled : error)
                        return
                    }
                    guard let callbackURL,
                          let items = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems else {
                        cont.resume(throwing: SpotifyError.noCode)
                        return
                    }
                    if let denied = items.first(where: { $0.name == "error" })?.value {
                        cont.resume(throwing: SpotifyError.http(400, "Spotify devolvio: \(denied)"))
                        return
                    }
                    guard items.first(where: { $0.name == "state" })?.value == state,
                          let code = items.first(where: { $0.name == "code" })?.value else {
                        cont.resume(throwing: SpotifyError.noCode)
                        return
                    }
                    cont.resume(returning: code)
                }
                session = s
                s.presentationContextProvider = context
                s.prefersEphemeralWebBrowserSession = false
                Self.box.add(s, context: context)
                if !s.start() {
                    Self.box.remove(s)
                    cont.resume(throwing: SpotifyError.cancelled)
                }
            }
        } onCancel: {
            Self.box.cancelAll()
        }
        let resp = try await tokenRequest([
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": Self.redirectURI,
            "client_id": clientId,
            "code_verifier": verifier,
        ])
        guard let refresh = resp.refresh_token, !refresh.isEmpty else {
            throw SpotifyError.http(200, "Spotify no devolvio refresh token")
        }
        let newTokens = SpotifyTokens(access: resp.access_token, refresh: refresh, expiresAt: Date().addingTimeInterval(resp.expires_in ?? 3600), clientId: clientId)
        guard generation == authGeneration else { throw SpotifyError.cancelled }
        tokens = newTokens
        saveTokens(newTokens)
        isConnected = true
        await refreshProfile()
    }

    public func disconnect() {
        authGeneration += 1
        refreshInFlight = nil
        tokens = nil
        Self.deleteTokens(service: Self.service, fallback: fallbackFile)
        isConnected = false
        accountName = ""
    }

    /// Token de acceso vigente. Con `forceRefresh` se pide uno nuevo aunque
    /// el local parezca fresco (lo usa la API tras un 401).
    public func accessToken(forceRefresh: Bool = false) async throws -> String {
        guard let current = tokens else { throw SpotifyError.notConnected }
        if !forceRefresh, Date() < current.expiresAt.addingTimeInterval(-60) {
            return current.access
        }
        if let inFlight = refreshInFlight {
            return try await inFlight.value
        }
        let generation = authGeneration
        let refreshTokenValue = current.refresh
        // Manda el Client ID ligado al registro; el del campo es respaldo (registros viejos).
        let boundId = (current.clientId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let clientId = boundId.isEmpty ? self.clientId.trimmingCharacters(in: .whitespacesAndNewlines) : boundId
        guard !clientId.isEmpty else { throw SpotifyError.missingClientId }
        let task = Task<String, Error> {
            let resp = try await self.tokenRequest([
                "grant_type": "refresh_token",
                "refresh_token": refreshTokenValue,
                "client_id": clientId,
            ])
            guard self.authGeneration == generation else { throw SpotifyError.notConnected }
            var updated = self.tokens ?? current
            updated.access = resp.access_token
            updated.expiresAt = Date().addingTimeInterval(resp.expires_in ?? 3600)
            if let rotated = resp.refresh_token, !rotated.isEmpty { updated.refresh = rotated }
            if updated.clientId?.isEmpty ?? true { updated.clientId = clientId }
            self.tokens = updated
            self.saveTokens(updated)
            return updated.access
        }
        refreshInFlight = task
        do {
            let value = try await task.value
            refreshInFlight = nil
            return value
        } catch {
            refreshInFlight = nil
            // Refresh muerto o pareja invalida (invalid_grant/invalid_client):
            // la cuenta ya no vale tal cual, a desconectar para reconectar limpio.
            if case .http(_, let detail)? = error as? SpotifyError,
               detail.contains("invalid_grant") || detail.contains("invalid_client") {
                disconnect()
            }
            throw error
        }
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
        req.timeoutInterval = 20
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body = form.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: Self.strictAllowed) ?? $0.value)" }
            .joined(separator: "&")
        req.httpBody = Data(body.utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            // El cuerpo dice por que (invalid_grant, invalid_client...): se enseña tal cual.
            var detail = "token"
            if let body = try? JSONDecoder().decode(SpotifyTokenErrorBody.self, from: data) {
                detail = [body.error_description, body.error].compactMap { $0 }.joined(separator: ": ")
                if detail.isEmpty { detail = "token" }
            }
            throw SpotifyError.http(code, detail)
        }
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
        // Bloqueado, no ausente: el item guardado sigue valiendo y el proximo
        // refresco lo reintentara. Solo un build sin Keychain usa el archivo
        // (mismo criterio que AccountKeychain de Koda).
        guard status == errSecItemNotFound || status == errSecMissingEntitlement else { return }
        #endif
        writeFallback(data)
    }

    private func writeFallback(_ data: Data) {
        let url = fallbackFile
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var copy = url
        try? copy.setResourceValues(values)
    }

    private static func loadTokens(service: String, fallback: URL) -> SpotifyTokens? {
        #if canImport(Security)
        let query: [String: Any] = [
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
