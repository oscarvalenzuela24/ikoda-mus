import Foundation

/// El catalogo de Spotify en memoria, compartido por el Home y la pestana
/// Spotify: una sola carga (single-flight) con TTL, para que abrir el Home no
/// repita las peticiones que ya hizo la pestana ni al reves. El Home lee de
/// aqui directamente (sin estado propio), asi caben huecos reservados y el
/// refresco (tirar del Home) actualiza todo con `refresh(force:)`.
///
/// Cada endpoint carga por su cuenta: si Spotify deniega uno (403 de politica
/// de la app, modo desarrollador...) los demas siguen enseñandose con lo que
/// tengan, y el error queda etiquetado por endpoint en `lastError`.
@MainActor
@Observable
public final class SpotifyCatalogue {
    public private(set) var playlists: [SpotifyPlaylist] = []
    public private(set) var liked: [SpotifyTrack] = []
    public private(set) var recent: [SpotifyTrack] = []
    /// True desde el primer intento (aunque falle: Home deja de dibujar
    /// huecos reservados y muestra lo que haya).
    public private(set) var isLoaded = false
    /// Primer error de la ultima carga, etiquetado: "Tus playlists: ...".
    public private(set) var lastError: String?

    private let api: SpotifyAPIClient
    @ObservationIgnored private var inFlight: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var loadedAt: Date?
    /// La lista completa de Me gusta (setLiked): un refresco TTL no la encoge
    /// otra vez a las primeras 200 hasta que se fuerza o se invalida.
    @ObservationIgnored private var likedIsFull = false

    /// Lo fresco que se considera un catalogo ya cargado (5 min).
    public static let ttl: TimeInterval = 300

    public init(api: SpotifyAPIClient) {
        self.api = api
    }

    /// La lista completa de Me gusta (recien traida entera) se comparte tal cual.
    public func setLiked(_ tracks: [SpotifyTrack]) {
        liked = tracks
        likedIsFull = true
        loadedAt = Date()
    }

    /// Cuenta cambiada (desconectar/conectar): fuera lo anterior y el TTL.
    public func invalidate() {
        loadGeneration += 1
        inFlight?.cancel()
        inFlight = nil
        playlists = []
        liked = []
        recent = []
        isLoaded = false
        loadedAt = nil
        likedIsFull = false
        lastError = nil
    }

    /// Carga playlists, Me gusta y lo reciente (cada uno por su cuenta).
    /// Sin `force`, reutiliza lo cargado si esta dentro del TTL y sin error.
    /// Llamadas simultaneas comparten una misma pasada.
    public func refresh(force: Bool = false) async {
        if !force, isLoaded, let loadedAt {
            // Con error reciente no se machaca la radio en cada aparicion:
            // 60 s de respiro (el refresco manual sigue forzando).
            let freshness: TimeInterval = lastError == nil ? Self.ttl : 60
            if Date().timeIntervalSince(loadedAt) < freshness { return }
        }
        if force { likedIsFull = false }
        if let inFlight {
            await inFlight.value
            if !force { return }
            // Dos forzados seguidos comparten la pasada que acaba de terminar.
            if let loadedAt, Date().timeIntervalSince(loadedAt) < 3 { return }
        }
        loadGeneration += 1
        let generation = loadGeneration
        let task = Task {
            // En paralelo: mismo resultado, un tercio del tiempo de radio.
            async let playlistsResult = self.api.myPlaylists()
            async let likedResult = self.api.likedTracks()
            async let recentResult = self.api.recentlyPlayed()
            var errors: [String] = []
            var newPlaylists: [SpotifyPlaylist]?
            var newLiked: [SpotifyTrack]?
            var newRecent: [SpotifyTrack]?
            do {
                newPlaylists = try await playlistsResult
            } catch {
                errors.append("Tus playlists: " + error.localizedDescription)
            }
            do {
                newLiked = try await likedResult
            } catch {
                errors.append("Me gusta: " + error.localizedDescription)
            }
            do {
                newRecent = try await recentResult
            } catch {
                errors.append("Escuchado reciente: " + error.localizedDescription)
            }
            guard loadGeneration == generation else { return }
            if let newPlaylists { playlists = newPlaylists }
            if let newLiked, !likedIsFull { liked = newLiked }
            if let newRecent { recent = newRecent }
            lastError = errors.isEmpty ? nil : errors.joined(separator: "; ")
            isLoaded = true
            loadedAt = Date()
            if loadGeneration == generation { inFlight = nil }
        }
        inFlight = task
        await task.value
    }
}
