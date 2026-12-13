import Foundation

/// Puente entre el catalogo de Spotify y el motor de audio de Koda: una
/// `SpotifyTrack` suena resolviendo su version en YouTube Music (busqueda +
/// puntuacion por titulo/artista/duracion), igual que en mus. El DJ de
/// Spotify es la playlist oficial del DJ reproducida aqui, o en un dispositivo
/// del ecosistema (Alexa/Connect) con su context_uri.
@MainActor
@Observable
public final class SpotifyPlayback {
    public let api: SpotifyAPIClient
    public let music: YouTubeMusic

    /// trackId de Spotify -> cancion ya resuelta: no se busca dos veces.
    @ObservationIgnored private var cache: [String: Song] = [:]
    /// La cola de Spotify que esta sonando aqui; el Lock Screen reconcilia solo.
    public private(set) var localQueue: [SpotifyTrack] = []

    public init(api: SpotifyAPIClient, music: YouTubeMusic) {
        self.api = api
        self.music = music
    }

    /// La playlist oficial del DJ de Spotify (la misma que usa mus).
    public static let djPlaylistId = "37i9dQZF1EYkqdzj48dyYq"
    public static var djContextURI: String { "spotify:playlist:\(djPlaylistId)" }

    // MARK: Resolucion

    /// Resuelve una pista de Spotify a su `Song` de YouTube Music.
    public func resolve(_ track: SpotifyTrack) async -> Song? {
        if let cached = cache[track.id] { return cached }
        let query = "\(track.artistLine) \(track.title)"
        guard let results = try? await music.search(query, filter: .songs) else { return nil }
        let candidates = Array(results.songs.prefix(6)) + results.topSongs.filter { top in
            !results.songs.contains { $0.id == top.id }
        }
        guard let song = Self.bestMatch(candidates, for: track) else { return nil }
        cache[track.id] = song
        return song
    }

    /// Resuelve una lista entera en orden, saltando las que no tengan version.
    public func resolveQueue(_ tracks: [SpotifyTrack]) async -> [Song] {
        var out: [Song] = []
        out.reserveCapacity(tracks.count)
        for track in tracks {
            if let song = await resolve(track) { out.append(song) }
        }
        return out
    }

    /// Reproduce pistas del catalogo aqui, desde `startIndex` (se resuelven hasta 60).
    @discardableResult
    public func playTracks(_ tracks: [SpotifyTrack], player: Player, startIndex: Int = 0, shuffled: Bool = false) async -> Bool {
        guard !tracks.isEmpty else { return false }
        localQueue = tracks
        let window = Array(tracks.dropFirst(max(0, startIndex)).prefix(60))
        let songs = await resolveQueue(window)
        guard !songs.isEmpty else { return false }
        player.play(songs, startAt: 0, shuffled: shuffled)
        return true
    }

    // MARK: DJ de Spotify

    /// Las pistas de la sesion del DJ oficial.
    public func djTracks() async throws -> [SpotifyTrack] {
        try await api.playlistTracks(id: Self.djPlaylistId)
    }

    /// DJ aqui: la sesion oficial resuelta por el motor de YouTube.
    @discardableResult
    public func playDJ(player: Player, shuffled: Bool = false) async throws -> Int {
        let tracks = try await djTracks()
        localQueue = tracks
        let songs = await resolveQueue(Array(tracks.prefix(60)))
        guard !songs.isEmpty else { throw SpotifyError.unresolved("DJ") }
        player.play(songs, startAt: 0, shuffled: shuffled)
        return songs.count
    }

    /// DJ en un dispositivo del ecosistema (Alexa/Connect): manda el
    /// context_uri oficial; la sesion la lleva Spotify, sin pasar por aqui.
    public func playDJ(onDevice deviceId: String?) async throws {
        try await api.play(deviceId: deviceId, contextUri: Self.djContextURI)
    }

    // MARK: Ecosistema (Connect/Alexa)

    /// Transfiere la sesion de Spotify al dispositivo elegido y sigue ahi.
    public func transfer(to deviceId: String) async throws {
        try await api.play(deviceId: deviceId)
    }

    /// Reproduce una pista del catalogo en un dispositivo del ecosistema.
    public func playOnDevice(_ track: SpotifyTrack, deviceId: String?) async throws {
        try await api.play(deviceId: deviceId, uris: [track.uri])
    }

    /// Reproduce una playlist del catalogo en un dispositivo del ecosistema.
    public func playPlaylistOnDevice(_ playlist: SpotifyPlaylist, deviceId: String?) async throws {
        try await api.play(deviceId: deviceId, contextUri: playlist.uri)
    }

    // MARK: Puntuacion

    /// La mejor correspondencia de YouTube para una pista de Spotify:
    /// titulo y artista incluidos, duracion cercana, preferencia por el audio
    /// (no el video). Sin correspondencia clara devuelve nil.
    static func bestMatch(_ candidates: [Song], for track: SpotifyTrack) -> Song? {
        let wantedTitle = normalize(track.title)
        let wantedArtists = normalize(track.artistLine)
        var best: (song: Song, score: Double)?
        for song in candidates {
            var score = 100.0
            let title = normalize(song.title)
            if !title.isEmpty && !wantedTitle.isEmpty && title == wantedTitle {
                score -= 40
            } else if !title.isEmpty && !wantedTitle.isEmpty && (title.contains(wantedTitle) || wantedTitle.contains(title)) {
                score -= 15
            } else {
                score += 40
            }
            let artist = normalize(song.artistLine)
            if !artist.isEmpty && !wantedArtists.isEmpty && (artist.contains(wantedArtists) || wantedArtists.contains(artist)) {
                score -= 25
            } else {
                // Alguna palabra del artista en la linea de YouTube basta (duetos, "feat.").
                let words = wantedArtists.split(separator: " ").filter { $0.count > 2 }
                if words.contains(where: { artist.contains(String($0)) }) { score -= 10 } else { score += 25 }
            }
            if let duration = song.duration, track.duration > 0 {
                let diff = abs(duration - track.duration)
                score += min(40, diff * 2)
                if diff > 8 { score += 20 }
            }
            if song.isVideo { score += 8 }
            if best == nil || score < best!.score { best = (song, score) }
        }
        guard let best, best.score < 55 else { return nil }
        return best.song
    }

    private static func normalize(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US"))
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
