import Foundation

/// A Spotify track as the catalogue layer sees it, before any YouTube resolution.
/// Sigue el modelo de mus (misma cancion en Spotify y en YouTube): el id de
/// Spotify es la identidad; el videoId se resuelve al reproducir aqui.
public struct SpotifyTrack: Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var artistLine: String
    public var albumTitle: String?
    public var durationMs: Double
    public var artworkURL: URL?

    public init(id: String, title: String, artistLine: String, albumTitle: String? = nil, durationMs: Double = 0, artworkURL: URL? = nil) {
        self.id = id
        self.title = title
        self.artistLine = artistLine
        self.albumTitle = albumTitle
        self.durationMs = durationMs
        self.artworkURL = artworkURL
    }

    public var uri: String { "spotify:track:\(id)" }
    public var duration: TimeInterval { durationMs / 1000 }
    public var artwork: Artwork? { artworkURL.map { Artwork(url: $0) } }
}

public struct SpotifyPlaylist: Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var detail: String?
    public var trackCount: Int?
    public var artworkURL: URL?

    public init(id: String, name: String, detail: String? = nil, trackCount: Int? = nil, artworkURL: URL? = nil) {
        self.id = id
        self.name = name
        self.detail = detail
        self.trackCount = trackCount
        self.artworkURL = artworkURL
    }

    public var uri: String { "spotify:playlist:\(id)" }
    public var artwork: Artwork? { artworkURL.map { Artwork(url: $0) } }
}

public struct SpotifyDevice: Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var type: String
    public var isActive: Bool

    public init(id: String, name: String, type: String, isActive: Bool) {
        self.id = id
        self.name = name
        self.type = type
        self.isActive = isActive
    }
}

public struct SpotifyPlaybackState: Sendable {
    public var trackId: String
    public var title: String
    public var artistLine: String
    public var durationMs: Double
    public var progressMs: Double
    public var isPlaying: Bool
    public var deviceId: String
    public var deviceName: String
    /// Portada del item (album o show), para reflejarlo en el reproductor.
    public var artworkURL: URL?
    public var albumTitle: String?
    public var shuffleState: Bool
    /// "off" | "context" | "track"
    public var repeatState: String
    public var contextUri: String?
    public var deviceVolumePercent: Int?

    public init(trackId: String, title: String, artistLine: String, durationMs: Double, progressMs: Double, isPlaying: Bool, deviceId: String, deviceName: String,
                artworkURL: URL? = nil, albumTitle: String? = nil, shuffleState: Bool = false, repeatState: String = "off", contextUri: String? = nil, deviceVolumePercent: Int? = nil) {
        self.trackId = trackId
        self.title = title
        self.artistLine = artistLine
        self.durationMs = durationMs
        self.progressMs = progressMs
        self.isPlaying = isPlaying
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.artworkURL = artworkURL
        self.albumTitle = albumTitle
        self.shuffleState = shuffleState
        self.repeatState = repeatState
        self.contextUri = contextUri
        self.deviceVolumePercent = deviceVolumePercent
    }

    public var progressFraction: Double {
        durationMs > 0 ? min(1.0, max(0.0, progressMs / durationMs)) : 0
    }
}

/// La cola del dispositivo activo (GET /me/player/queue, como en mus).
public struct SpotifyQueueState: Sendable {
    public var currentlyPlaying: SpotifyTrack?
    public var queue: [SpotifyTrack]
    public var isPlaying: Bool

    public init(currentlyPlaying: SpotifyTrack? = nil, queue: [SpotifyTrack] = [], isPlaying: Bool = false) {
        self.currentlyPlaying = currentlyPlaying
        self.queue = queue
        self.isPlaying = isPlaying
    }
}

public enum SpotifyError: Error, Sendable {
    // MARK: Mensajes legibles (sin esto, el error se ve como "SpotifyError error 0")
    case notConnected
    case missingClientId
    case cancelled
    case noCode
    case http(Int, String)
    case noDevice
    case unresolved(String)
}

extension SpotifyError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Spotify no esta conectado. Conecta tu cuenta en la pestana Spotify."
        case .missingClientId:
            return "Falta el Client ID de Spotify. Pegalo en la pestana Spotify."
        case .cancelled:
            return "Conexion cancelada."
        case .noCode:
            return "Spotify no devolvio el codigo de acceso."
        case .http(let code, let detail):
            let clean = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            if code == 401 {
                return "Spotify rechazo el token (HTTP 401)\(clean.isEmpty ? "" : ": \(clean)"). Vuelve a conectar tu cuenta."
            }
            if code == 403 {
                if clean.localizedCaseInsensitiveContains("premium") {
                    return "Esta accion requiere Spotify Premium (HTTP 403): \(clean)"
                }
                return "Spotify denego esta operacion (HTTP 403)\(clean.isEmpty ? "" : ": \(clean)"). No es el token: suele ser la politica de la app en Spotify (modo desarrollador / usuario autorizado) o del endpoint."
            }
            if code == 404 {
                return "Spotify no encontro eso (HTTP 404)\(clean.isEmpty ? "" : ": \(clean)")."
            }
            return "Error de Spotify (HTTP \(code))" + (clean.isEmpty ? "" : ": \(clean)")
        case .noDevice:
            return "No hay ningun dispositivo de Spotify activo (Alexa/Connect). Abre uno primero."
        case .unresolved(let what):
            return "No se encontro version en YouTube Music para \(what)."
        }
    }
}
