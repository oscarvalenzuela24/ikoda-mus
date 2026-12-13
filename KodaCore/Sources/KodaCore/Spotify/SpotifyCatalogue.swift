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
    @ObservationIgnored private var loadedAt: Date?

    /// Lo fresco que se considera un catalogo ya cargado (5 min).
    public static let ttl: TimeInterval = 300

    public init(api: SpotifyAPIClient) {
        self.api = api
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
        if let inFlight {
            await inFlight.value
            if !force { return }
        }
        let task = Task {
            // En paralelo: mismo resultado, un tercio del tiempo de radio.
            async let playlistsResult = self.api.myPlaylists()
            async let likedResult = self.api.likedTracks()
            async let recentResult = self.api.recentlyPlayed()
            var firstError: String?
            do {
                self.playlists = try await playlistsResult
            } catch {
                if firstError == nil { firstError = "Tus playlists: " + error.localizedDescription }
            }
            do {
                self.liked = try await likedResult
            } catch {
                if firstError == nil { firstError = "Me gusta: " + error.localizedDescription }
            }
            do {
                self.recent = try await recentResult
            } catch {
                if firstError == nil { firstError = "Escuchado reciente: " + error.localizedDescription }
            }
            self.lastError = firstError
            self.isLoaded = true
            self.loadedAt = Date()
            self.inFlight = nil
        }
        inFlight = task
        await task.value
    }
}
