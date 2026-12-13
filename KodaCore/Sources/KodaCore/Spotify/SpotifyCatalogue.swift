import Foundation

/// El catalogo de Spotify en memoria, compartido por el Home y la pestana
/// Spotify: una sola carga (single-flight) con TTL, para que abrir el Home no
/// repita las peticiones que ya hizo la pestana ni al reves. El Home lee de
/// aqui directamente (sin estado propio), asi caben huecos reservados y el
/// refresco (tirar del Home) actualiza todo con `refresh(force:)`.
@MainActor
@Observable
public final class SpotifyCatalogue {
    public private(set) var playlists: [SpotifyPlaylist] = []
    public private(set) var liked: [SpotifyTrack] = []
    public private(set) var recent: [SpotifyTrack] = []
    /// True desde la primera carga intentada (aunque falle: Home deja de
    /// dibujar huecos reservados y muestra lo que haya).
    public private(set) var isLoaded = false
    public private(set) var lastError: String?

    private let api: SpotifyAPIClient
    @ObservationIgnored private var inFlight: Task<Void, Never>?
    @ObservationIgnored private var loadedAt: Date?

    /// Lo fresco que se considera un catalogo ya cargado (5 min).
    public static let ttl: TimeInterval = 300

    public init(api: SpotifyAPIClient) {
        self.api = api
    }

    /// Carga playlists, Me gusta y lo reciente. Sin `force`, reutiliza lo
    /// cargado si esta dentro del TTL. Llamadas simultaneas comparten una.
    public func refresh(force: Bool = false) async {
        if !force, let loadedAt, Date().timeIntervalSince(loadedAt) < Self.ttl, isLoaded, lastError == nil {
            return
        }
        if let inFlight {
            await inFlight.value
            if !force { return }
        }
        let task = Task {
            do {
                async let playlistsTask = self.api.myPlaylists()
                async let likedTask = self.api.likedTracks()
                async let recentTask = self.api.recentlyPlayed()
                let loadedPlaylists = try await playlistsTask
                let loadedLiked = try await likedTask
                let loadedRecent = try? await recentTask
                self.playlists = loadedPlaylists
                self.liked = loadedLiked
                self.recent = loadedRecent ?? []
                self.lastError = nil
            } catch {
                self.lastError = error.localizedDescription
            }
            self.isLoaded = true
            self.loadedAt = Date()
            self.inFlight = nil
        }
        inFlight = task
        await task.value
    }
}
