import Foundation

/// Puente entre el catálogo de Spotify y el motor de audio de Koda: una
/// `SpotifyTrack` suena resolviendo su version en YouTube Music (busqueda +
/// puntuacion positiva por titulo/artista/duracion), igual que en mus. La
/// primera canción que resuelve empieza al momento; el resto se resuelve por
/// trozos en segundo plano y se anade a la cola, con dos guardas: la orden
/// debe seguir siendo la vigente (generacion) y la cola debe seguir siendo
/// la nuestra (contiene la canción sembrada o las ya anadidas). Mientras
/// tanto `Player.queueReserved` impide que el autoplay meta radio en medio.
@MainActor
@Observable
public final class SpotifyPlayback {
    public let api: SpotifyAPIClient
    public let music: YouTubeMusic

    /// trackId de Spotify -> canción ya resuelta: no se busca dos veces.
    @ObservationIgnored private var cache: [String: Song] = [:]
    /// Ultimo error de busqueda (distingue "sin versión" de "YouTube no respondia").
    public private(set) var lastResolveError: String?
    /// Indice inverso canción->track (antes: barrido+sort de toda la cache por llamada).
    @ObservationIgnored private var reverseCache: [String: String] = [:]
    /// Cortocircuito por lote: tras un 429/botCheck persistente no se sigue
    /// machacando YouTube con el resto de la ventana (hasta 60 pistas x 6
    /// busquedas). Se reinicia al entrar en cada lote/trozo.
    @ObservationIgnored private var rateLimitAbort = false
    /// Generacion de la ultima orden: lo resuelto en segundo plano solo se
    /// encola si su orden sigue vigente. Se incrementa AL ENTRAR, asi manda
    /// el ultimo toque, no el ultimo en terminar de resolver.
    @ObservationIgnored private var playGeneration = 0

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
        var sawError: String?
        var sawRateLimit = false
        for query in queries where !query.isEmpty {
            let (results, error, failure) = await searchWithRetry(query, filter: .songs)
            if let error { sawError = error }
            if failure == .rateLimited || failure == .botCheck { sawRateLimit = true }
            guard let results else { continue }
            let fresh = results.songs.filter { seen.insert($0.id).inserted }
            if let song = Self.bestMatch(fresh, for: track) {
                let enriched = await enrich(song, track: track)
                storeInCache(enriched, for: track.id)
                lastResolveError = nil
                return enriched
            }
        }
        let (allResults, allError, allFailure) = await searchWithRetry(track.title, filter: .all)
        if let allError { sawError = allError }
        if allFailure == .rateLimited || allFailure == .botCheck { sawRateLimit = true }
        if let allResults {
            let pool = (allResults.topSongs + allResults.songs).filter { seen.insert($0.id).inserted }
            if let song = Self.bestMatch(pool, for: track) {
                let enriched = await enrich(song, track: track)
                storeInCache(enriched, for: track.id)
                lastResolveError = nil
                return enriched
            }
        }
        if sawRateLimit { rateLimitAbort = true }
        lastResolveError = sawError
        return nil
    }

    /// Guarda en cache (+indice inverso, con tope para sesiones largas).
    private func storeInCache(_ song: Song, for trackId: String) {
        cache[trackId] = song
        let existing = reverseCache[song.id]
        if existing == nil || trackId < existing! { reverseCache[song.id] = trackId }
        if cache.count > 1024 {
            for key in Array(cache.keys.prefix(256)) {
                if let evicted = cache.removeValue(forKey: key), reverseCache[evicted.id] == key {
                    reverseCache.removeValue(forKey: evicted.id)
                }
            }
        }
    }

    /// Una busqueda con UN reintento corto si LANZA (red/429): un fallo
    /// transitorio no debe leerse como "sin versión en YouTube" (era el bug
    /// de la rafaga concurrente: todo nil silencioso). Vacio no reintenta.
    private func searchWithRetry(_ query: String, filter: SearchFilter) async -> (results: SearchResults?, error: String?, failure: MusicError?) {
        do {
            return (try await music.search(query, filter: filter), nil, nil)
        } catch is CancellationError {
            return (nil, nil, nil)
        } catch let firstError {
            // 429: YouTube pide aire; el resto de fallos transitorios, un respiro corto.
            let waitMs: Int64 = (firstError as? MusicError) == .rateLimited ? 1500 : 800
            try? await Task.sleep(for: .milliseconds(waitMs))
            do {
                return (try await music.search(query, filter: filter), nil, nil)
            } catch is CancellationError {
                return (nil, nil, nil)
            } catch {
                return (nil, Self.describeSearchError(error), error as? MusicError)
            }
        }
    }

    /// Texto corto para `lastResolveError`: que el usuario (y el diagnostico)
    /// distinga "sin versión" de "YouTube no respondia en ese momento".
    private static func describeSearchError(_ error: Error) -> String {
        guard let musicError = error as? MusicError else { return String(describing: error) }
        switch musicError {
        case .network: return "sin conexión con YouTube Music"
        case .rateLimited: return "YouTube limito las busquedas (429)"
        case .badResponse(let code): return "YouTube respondio \(code)"
        case .botCheck: return "YouTube pidio esperar (bot check)"
        case .signedOut: return "la sesión de YouTube caduco"
        case .unplayable(let reason): return reason ?? "contenido no reproducible"
        }
    }

    /// Como `resolveQueue` pero con hasta `concurrency` resoluciones en vuelo
    /// (solo el camino de descargas): el orden se conserva por indice y la
    /// cache se guarda en el actor. La ruta de reproduccion sigue secuencial.
    /// Concurrencia baja a proposito (2) con escalonado suave: con 4 en vuelo
    /// YouTube respondia 429 y cada fallo se leia como "sin versión" (bug
    /// reportado en dispositivo en la IPA que trajo la descarga completa).
    public func resolveQueueConcurrent(_ tracks: [SpotifyTrack], concurrency: Int = 2) async -> [Song] {
        rateLimitAbort = false
        var songsByIndex: [Int: Song] = [:]
        var nextIndex = 0
        await withTaskGroup(of: (Int, Song?).self) { group in
            var inFlight = 0
            var launched = 0
            while inFlight < concurrency, nextIndex < tracks.count, !self.rateLimitAbort {
                if launched > 0 { try? await Task.sleep(for: .milliseconds(120)) }
                let index = nextIndex
                nextIndex += 1
                inFlight += 1
                launched += 1
                let track = tracks[index]
                group.addTask { [weak self] in
                    guard let self else { return (index, nil) }
                    return (index, await self.resolve(track))
                }
            }
            while let result = await group.next() {
                inFlight -= 1
                if let song = result.1 { songsByIndex[result.0] = song }
                if inFlight < concurrency, nextIndex < tracks.count, !self.rateLimitAbort {
                    try? await Task.sleep(for: .milliseconds(120))
                    let index = nextIndex
                    nextIndex += 1
                    inFlight += 1
                    let track = tracks[index]
                    group.addTask { [weak self] in
                        guard let self else { return (index, nil) }
                        return (index, await self.resolve(track))
                    }
                }
            }
        }
        return tracks.indices.compactMap { songsByIndex[$0] }
    }

    /// Resuelve una lista entera en orden, saltando las que no tengan version.
    public func resolveQueue(_ tracks: [SpotifyTrack]) async -> [Song] {
        await resolveQueue(tracks, shouldContinue: { true })
    }

    /// Como la anterior pero se detiene si la orden deja de ser vigente
    /// (ritmo de bateria: no seguir buscando para una cola ya abandonada).
    private func resolveQueue(_ tracks: [SpotifyTrack], shouldContinue: @MainActor () -> Bool) async -> [Song] {
        rateLimitAbort = false
        var out: [Song] = []
        out.reserveCapacity(tracks.count)
        for track in tracks {
            guard shouldContinue(), !rateLimitAbort else { break }
            if let song = await resolve(track) { out.append(song) }
        }
        return out
    }

    /// Rellena album/artwork/duracion que la busqueda no traiga: la ruta de
    /// respaldo (.all) no trae album nunca, y sin album el registro guardado
    /// (descarga) queda sin titulo ni enlace de album en toda la app.
    /// Solo pide detalles si falta algo; la ruta principal suele venir completa.
    private func enrich(_ song: Song, track: SpotifyTrack) async -> Song {
        var out = song
        if out.artwork == nil, let artwork = track.artwork { out.artwork = artwork }
        // Duración de estudio de Spotify (§82.31) solo si YouTube no trae ninguna
        // (§82.33): pisar la de YouTube rompia el emparejamiento ±8/60s cuando la
        // pista de Spotify es otra versión (single/radio) que la del álbum. El
        // álbum NO se adopta de Spotify: la referencia de YouTube es la que navega
        // a la página del álbum, y el matching ya tolera sufijos de edición.
        if out.duration == nil, track.durationMs > 0 { out.duration = track.duration }
        if out.album == nil || out.artwork == nil || out.duration == nil,
           let details = (try? await music.songDetails(out.id)) ?? nil {
            if out.album == nil { out.album = details.album }
            if out.artwork == nil { out.artwork = details.artwork }
            if out.duration == nil { out.duration = details.duration }
        }
        return out
    }

    /// El id de Spotify de una canción ya resuelta (para enviarla a un dispositivo).
    public func spotifyTrackID(for song: Song?) -> String? {
        guard let song else { return nil }
        return reverseCache[song.id]
    }

    /// Reproduce pistas del catálogo aquí, desde `startIndex`: suena la primera
    /// que resuelve y el resto se encola por trozos cuando va resolviendo.
    @discardableResult
    public func playTracks(_ tracks: [SpotifyTrack], player: Player, startIndex: Int = 0, shuffled: Bool = false) async -> Bool {
        guard !tracks.isEmpty else { return false }
        playGeneration += 1
        let generation = playGeneration
        var window = Array(tracks.dropFirst(max(0, startIndex)).prefix(60))
        if shuffled { window.shuffle() }
        guard let (firstIndex, first) = await firstResolved(window, generation: generation) else { return false }
        guard playGeneration == generation else { return false }
        player.play([first])
        player.queueReserved = true
        let rest = Array(window.dropFirst(firstIndex + 1))
        enqueueResolvedInBackground(rest, player: player, generation: generation, firstSongID: first.id)
        return true
    }

    // MARK: DJ de Spotify

    /// Las pistas de la sesión del DJ oficial.
    public func djTracks() async throws -> [SpotifyTrack] {
        // Solo se usan las primeras 60: con una pagina basta.
        try await api.playlistTracks(id: Self.djPlaylistId, maxPages: 1)
    }

    /// DJ aquí: la sesión oficial suena en el motor de Koda; empieza con la
    /// primera pista que resuelve y encola el resto en segundo plano.
    @discardableResult
    public func playDJ(player: Player, shuffled: Bool = false) async throws {
        playGeneration += 1
        let generation = playGeneration
        let tracks: [SpotifyTrack]
        do {
            tracks = try await djTracks()
        } catch let error as SpotifyError {
            // La playlist oficial del DJ puede venir restringida por la app
            // (403 de politica): la sesión aquí se arma desde Me gusta, que
            // sigue siendo catálogo de Spotify resuelto en local.
            if case .http(let code, _) = error, code == 403 || code == 404 {
                // Si Me gusta tambien falla, su error es el que se enseña:
                // es la causa vigente, no la playlist del DJ.
                let liked = try await api.likedTracks(maxPages: 2)
                guard !liked.isEmpty else { throw error }
                tracks = liked
            } else {
                throw error
            }
        }
        guard !tracks.isEmpty else { throw SpotifyError.unresolved("la sesión del DJ (vacia)") }
        var window = Array(tracks.prefix(60))
        if shuffled { window.shuffle() }
        guard let (firstIndex, first) = await firstResolved(window, generation: generation) else {
            if playGeneration != generation { throw SpotifyError.cancelled }
            let detail = lastResolveError.map { " (\($0))" } ?? ""
            throw SpotifyError.unresolved("la sesión del DJ en YouTube Music\(detail)")
        }
        guard playGeneration == generation else { throw SpotifyError.cancelled }
        player.play([first])
        player.queueReserved = true
        let rest = Array(window.dropFirst(firstIndex + 1))
        enqueueResolvedInBackground(rest, player: player, generation: generation, firstSongID: first.id)
    }

    /// DJ en un dispositivo del ecosistema (Alexa/Connect): manda el
    /// context_uri oficial; la sesión la lleva Spotify, sin pasar por aquí.
    /// La voz del DJ solo existe en la reproduccion del propio Spotify: en
    /// los dispositivos de la app de Spotify suena completa; en altavoces
    /// Connect depende del cliente del aparato. Aqui en Koda (YouTube) la
    /// voz es imposible por construccion. Se pausa lo local antes de mandar.
    public func playDJ(onDevice deviceId: String?, player: Player) async throws {
        player.pause(from: "DJ en dispositivo")
        try await api.play(deviceId: deviceId, contextUri: Self.djContextURI)
    }

    // MARK: Ecosistema (Connect/Alexa)


    // MARK: Cola en segundo plano

    private func firstResolved(_ window: [SpotifyTrack], generation: Int) async -> (Int, Song)? {
        rateLimitAbort = false
        for (index, track) in window.enumerated() {
            if playGeneration != generation { return nil }
            if let song = await resolve(track) { return (index, song) }
            if rateLimitAbort { return nil }
        }
        return nil
    }

    /// Resuelve el resto por trozos de 8 y los anade a la cola a medida que
    /// llegan. En cada paso exige: generacion vigente y cola nuestra (la
    /// canción actual o las siguientes son la sembrada o ya anadidas). Al
    /// terminar (o al abortar por ajeno) libera la reserva de cola.
    private func enqueueResolvedInBackground(_ rest: [SpotifyTrack], player: Player, generation: Int, firstSongID: String) {
        guard !rest.isEmpty else {
            player.queueReserved = false
            return
        }
        Task { [weak self] in
            guard let self else {
                player.queueReserved = false
                return
            }
            defer {
                if self.playGeneration == generation { player.queueReserved = false }
            }
            var expected: Set<String> = [firstSongID]
            var index = 0
            while index < rest.count {
                // Ritmo de bateria: no resolver todo de golpe. Se continua
                // cuando quedan pocas en espera (minutos de margen, sin huecos).
                while index > 0, player.upcoming.count > 3, self.playGeneration == generation, !player.externalSessionOwnsNowPlaying {
                    // Si la cola ya no es la nuestra, no seguir esperando ni resolviendo.
                    let idsNow = Set(([player.current?.id].compactMap { $0 }) + player.upcoming.map(\.song.id))
                    guard !idsNow.isDisjoint(with: expected) else { return }
                    try? await Task.sleep(for: .seconds(2))
                }
                guard self.playGeneration == generation,
                      !Set(([player.current?.id].compactMap { $0 }) + player.upcoming.map(\.song.id)).isDisjoint(with: expected) else { return }
                let chunk = Array(rest[index..<min(index + 8, rest.count)])
                let songs = await self.resolveQueue(chunk, shouldContinue: { [weak self] in
                    self?.playGeneration == generation && !player.externalSessionOwnsNowPlaying
                })
                guard self.playGeneration == generation,
                      !Set(([player.current?.id].compactMap { $0 }) + player.upcoming.map(\.song.id)).isDisjoint(with: expected) else { return }
                if !songs.isEmpty {
                    player.addToQueue(songs)
                    expected.formUnion(songs.map(\.id))
                }
                index += chunk.count
            }
        }
    }

    // MARK: Puntuacion

    /// Puntuacion positiva (0-100) de cada candidata de YouTube para una pista
    /// de Spotify. Se acepta la mejor si llega a 50 (un titulo exacto solo ya
    /// suma 45 y se acepta con eso si ademas no hay penalizacion de duracion
    /// seria). Devuelve nil si ninguna llega (cover, otra mezcla...).
    static func bestMatch(_ candidates: [Song], for track: SpotifyTrack) -> Song? {
        let wantedTitle = normalize(track.title)
        let wantedArtist = normalize(track.artistLine)
        var best: (song: Song, score: Double, exactTitle: Bool, hasSignal: Bool)?
        for song in candidates {
            var score = 0.0
            var exactTitle = false
            let title = normalize(song.title)
            if !title.isEmpty && !wantedTitle.isEmpty && title == wantedTitle {
                score += 45
                exactTitle = true
            } else if containsSafe(wantedTitle, in: title) || containsSafe(title, in: wantedTitle) {
                score += 45
            } else if wordOverlap(title, wantedTitle) >= 0.5 {
                score += 25
            }
            let artist = normalize(song.artistLine)
            var artistSignal = false
            if containsSafe(wantedArtist, in: artist) || containsSafe(artist, in: wantedArtist) {
                score += 30
                artistSignal = true
            } else if wantedArtist.split(separator: " ").contains(where: { $0.count > 2 && artist.contains(String($0)) }) {
                score += 12
                artistSignal = true
            }
            let durationSignal = song.duration != nil && track.duration > 0
            if let duration = song.duration, track.duration > 0 {
                let diff = abs(duration - track.duration)
                if diff <= 2 { score += 15 }
                else if diff <= 5 { score += 10 }
                else if diff <= 10 { score += 4 }
                else if diff > 30 { score -= 30 }
                else { score -= 12 }
            }
            if song.isVideo { score -= 5 }
            if best == nil || score > best!.score { best = (song, score, exactTitle, artistSignal || durationSignal) }
        }
        guard let best else { return nil }
        // Titulo exacto solo (45) exige alguna señal (artista o duracion conocida):
        // sin ella, un mismo-titulo de otro artista ganaba y se guardaba mal.
        if best.score >= 50 || (best.exactTitle && best.score >= 45 && best.hasSignal) { return best.song }
        return nil
    }

    /// `needle` dentro de `haystack` solo cuenta si la parte corta no es una
    /// migaja ("love" dentro de "love story" no vale 45).
    private static func containsSafe(_ needle: String, in haystack: String) -> Bool {
        guard needle.count >= 3, !haystack.isEmpty else { return false }
        guard Double(needle.count) / Double(haystack.count) >= 0.35 else { return false }
        return haystack.contains(needle)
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
