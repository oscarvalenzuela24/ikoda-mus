import Foundation

/// Puente entre el catalogo de Spotify y el motor de audio de Koda: una
/// `SpotifyTrack` suena resolviendo su version en YouTube Music (busqueda +
/// puntuacion positiva por titulo/artista/duracion), igual que en mus. La
/// primera cancion que resuelve empieza al momento; el resto de la cola se
/// resuelve en segundo plano y se anade con `addToQueue`.
@MainActor
@Observable
public final class SpotifyPlayback {
    public let api: SpotifyAPIClient
    public let music: YouTubeMusic

    /// trackId de Spotify -> cancion ya resuelta: no se busca dos veces.
    @ObservationIgnored private var cache: [String: Song] = [:]
    /// Generacion de la ultima orden de reproduccion: lo que se resuelve en
    /// segundo plano solo se encola si sigue siendo la orden vigente.
    @ObservationIgnored private var playGeneration = 0

    /// La cola de Spotify que esta sonando aqui.
    public private(set) var localQueue: [SpotifyTrack] = []

    public init(api: SpotifyAPIClient, music: YouTubeMusic) {
        self.api = api
        self.music = music
    }

    /// La playlist oficial del DJ de Spotify (la misma que usa mus).
    public static let djPlaylistId = "37i9dQZF1EYkqdzj48dyYq"
    public static var djContextURI: String { "spotify:playlist:\(djPlaylistId)" }

    // MARK: Resolucion

    /// Resuelve una pista de Spotify a su `Song` de YouTube Music. Prueba
    /// "artista titulo", luego solo el titulo, y por ultimo la busqueda
    /// general (canciones + tarjeta superior).
    public func resolve(_ track: SpotifyTrack) async -> Song? {
        if let cached = cache[track.id] { return cached }
        let queries = ["\(track.artistLine) \(track.title)", track.title]
        var seen: Set<String> = []
        for query in queries where !query.isEmpty {
            guard let results = try? await music.search(query, filter: .songs) else { continue }
            let fresh = results.songs.filter { seen.insert($0.id).inserted }
            if let song = Self.bestMatch(fresh, for: track) {
                cache[track.id] = song
                return song
            }
        }
        if let results = try? await music.search(track.title, filter: .all) {
            let pool = (results.topSongs + results.songs).filter { seen.insert($0.id).inserted }
            if let song = Self.bestMatch(pool, for: track) {
                cache[track.id] = song
                return song
            }
        }
        return nil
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

    /// Reproduce pistas del catalogo aqui, desde `startIndex`: suena la primera
    /// que resuelve y el resto se encola cuando termina de resolver (hasta 60).
    @discardableResult
    public func playTracks(_ tracks: [SpotifyTrack], player: Player, startIndex: Int = 0, shuffled: Bool = false) async -> Bool {
        guard !tracks.isEmpty else { return false }
        localQueue = tracks
        var window = Array(tracks.dropFirst(max(0, startIndex)).prefix(60))
        if shuffled { window.shuffle() }
        guard let (firstIndex, first) = await firstResolved(window) else { return false }
        playGeneration += 1
        let generation = playGeneration
        player.play([first])
        let rest = Array(window.dropFirst(firstIndex + 1))
        enqueueResolvedInBackground(rest, player: player, generation: generation)
        return true
    }

    /// Resuelve el resto de la cola sin bloquear el arranque; solo se anade
    /// si ninguna otra orden de reproduccion ha llegado mientras tanto.
    private func enqueueResolvedInBackground(_ rest: [SpotifyTrack], player: Player, generation: Int) {
        guard !rest.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            let songs = await self.resolveQueue(rest)
            guard !songs.isEmpty, self.playGeneration == generation else { return }
            player.addToQueue(songs)
        }
    }

    private func firstResolved(_ window: [SpotifyTrack]) async -> (Int, Song)? {
        for (index, track) in window.enumerated() {
            if let song = await resolve(track) { return (index, song) }
        }
        return nil
    }

    // MARK: DJ de Spotify

    /// Las pistas de la sesion del DJ oficial.
    public func djTracks() async throws -> [SpotifyTrack] {
        try await api.playlistTracks(id: Self.djPlaylistId)
    }

    /// DJ aqui: la sesion oficial suena en el motor de Koda; empieza con la
    /// primera pista que resuelve y encola el resto en segundo plano.
    /// Devuelve cuantas pistas trae la sesion.
    @discardableResult
    public func playDJ(player: Player, shuffled: Bool = false) async throws -> Int {
        let tracks = try await djTracks()
        guard !tracks.isEmpty else { throw SpotifyError.unresolved("la sesion del DJ (vacia)") }
        localQueue = tracks
        var window = Array(tracks.prefix(60))
        if shuffled { window.shuffle() }
        guard let (firstIndex, first) = await firstResolved(window) else {
            throw SpotifyError.unresolved("la sesion del DJ en YouTube Music")
        }
        playGeneration += 1
        let generation = playGeneration
        player.play([first])
        let rest = Array(window.dropFirst(firstIndex + 1))
        enqueueResolvedInBackground(rest, player: player, generation: generation)
        return tracks.count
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

    /// Puntuacion positiva (0-100) de cada candidata de YouTube para una pista
    /// de Spotify. Se acepta la mejor si llega a 50: titulo coincidente solo
    /// ya suma 45, artista o duracion cercana empujan por encima. Devuelve
    /// nil si ninguna llega (cover, otra mezcla, duracion lejana...).
    static func bestMatch(_ candidates: [Song], for track: SpotifyTrack) -> Song? {
        let wantedTitle = normalize(track.title)
        let wantedArtist = normalize(track.artistLine)
        var best: (song: Song, score: Double)?
        for song in candidates {
            var score = 0.0
            let title = normalize(song.title)
            if !title.isEmpty && !wantedTitle.isEmpty && (title == wantedTitle || title.contains(wantedTitle) || wantedTitle.contains(title)) {
                score += 45
            } else if wordOverlap(title, wantedTitle) >= 0.5 {
                score += 25
            }
            let artist = normalize(song.artistLine)
            if !artist.isEmpty && !wantedArtist.isEmpty && (artist.contains(wantedArtist) || wantedArtist.contains(artist)) {
                score += 30
            } else if wantedArtist.split(separator: " ").contains(where: { $0.count > 2 && artist.contains(String($0)) }) {
                score += 12
            }
            if let duration = song.duration, track.duration > 0 {
                let diff = abs(duration - track.duration)
                if diff <= 2 { score += 15 }
                else if diff <= 5 { score += 10 }
                else if diff <= 10 { score += 4 }
                else if diff > 30 { score -= 30 }
                else { score -= 12 }
            }
            if song.isVideo { score -= 5 }
            if best == nil || score > best!.score { best = (song, score) }
        }
        guard let best, best.score >= 50 else { return nil }
        return best.song
    }

    /// Fraccion de palabras de `a` que aparecen en `b`.
    private static func wordOverlap(_ a: String, _ b: String) -> Double {
        let wa = Set(a.split(separator: " ").map(String.init)).filter { $0.count > 2 }
        let wb = Set(b.split(separator: " ").map(String.init))
        guard !wa.isEmpty else { return 0 }
        return Double(wa.intersection(wb).count) / Double(wa.count)
    }

    private static func normalize(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US"))
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
