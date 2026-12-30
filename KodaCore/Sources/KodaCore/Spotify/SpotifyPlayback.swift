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

    /// Lo guardado en disco: qué canción de YouTube es cada una de Spotify.
    private struct Match: Codable, Sendable {
        var song: Song
        var usedAt: Date
    }

    /// trackId de Spotify -> canción ya resuelta: no se busca dos veces, tampoco tras reabrir la app.
    @ObservationIgnored private var cache: [String: Match] = [:]
    @ObservationIgnored private let disk: SpotifyDisk?
    @ObservationIgnored private var restoring: Task<Void, Never>?
    @ObservationIgnored private var saving: Task<Void, Never>?
    /// Búsquedas en marcha: tocar una canción que ya se está preparando espera a la misma.
    @ObservationIgnored private var searching: [String: Task<Song?, Never>] = [:]
    @ObservationIgnored private var preparing: Task<Void, Never>?
    /// Tras un 429 no se prepara nada por adelantado durante un rato: solo lo que se toca.
    @ObservationIgnored private var quietUntil = Date.distantPast
    /// Videos que YouTube dio por no disponibles: se busca otra versión en vez de repetirlos.
    @ObservationIgnored private var refused: Set<String> = []
    /// Spotify no deja leer la lista del DJ a esta app: no se vuelve a pedir en cada toque.
    @ObservationIgnored private var djListRefused = false
    /// Ultimo error de busqueda (distingue "sin versión" de "YouTube no respondia").
    public private(set) var lastResolveError: String?
    /// Indice inverso canción->track (antes: barrido+sort de toda la cache por llamada).
    @ObservationIgnored private var reverseCache: [String: String] = [:]
    /// Cortocircuito por lote: tras un 429/botCheck persistente no se sigue
    /// machacando YouTube con el resto de la ventana (hasta 60 pistas x 6
    /// busquedas). Se reinicia al entrar en cada lote/trozo.
    @ObservationIgnored private var rateLimitAbort = false
    /// Justo antes de que suene algo aquí: quien tuviera la música fuera (el DJ, un altavoz) la
    /// suelta, o la cola nueva se quedaría en la primera canción.
    @ObservationIgnored public var willPlay: (() -> Void)?
    /// Generacion de la ultima orden: lo resuelto en segundo plano solo se
    /// encola si su orden sigue vigente. Se incrementa AL ENTRAR, asi manda
    /// el ultimo toque, no el ultimo en terminar de resolver.
    @ObservationIgnored private var playGeneration = 0

    /// `directory` es donde se guardan las equivalencias; nil no guarda nada.
    public init(api: SpotifyAPIClient, music: YouTubeMusic, directory: URL? = nil) {
        self.api = api
        self.music = music
        disk = directory.map { SpotifyDisk(directory: $0) }
        restoring = Task { [weak self] in await self?.restore() }
    }

    private func restore() async {
        guard let saved = await disk?.load([String: Match].self, "matches") else { return }
        cache.merge(saved) { current, _ in current }
        for (trackId, match) in cache { index(match.song, for: trackId) }
    }

    /// Escribe ya las equivalencias pendientes (la app se va a segundo plano).
    public func flush() {
        guard saving != nil else { return }
        saving?.cancel()
        saving = nil
        disk?.save(cache, "matches")
    }

    private func saveSoon() {
        guard disk != nil, saving == nil else { return }
        saving = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    /// YouTube dice que ese video ya no se puede reproducir: la próxima vez se busca otro.
    public func forget(_ song: Song) {
        refused.insert(song.id)
        let tracks = cache.filter { $0.value.song.id == song.id }.map(\.key)
        guard !tracks.isEmpty else { return }
        for id in tracks { cache[id] = nil }
        reverseCache[song.id] = nil
        saveSoon()
    }

    /// La versión de YouTube de una pista, si ya se sabe.
    public func knownSong(for track: SpotifyTrack) -> Song? { cache[track.id]?.song }

    /// Busca por adelantado las primeras canciones de una lista recién abierta y deja listo el
    /// audio de la primera, para que tocar suene al momento.
    public func prepare(_ tracks: [SpotifyTrack], limit: Int = 8) {
        preparing?.cancel()
        let wanted = Array(tracks.prefix(limit))
        guard !wanted.isEmpty else { return }
        preparing = Task(priority: .utility) { [weak self] in
            // Pasar de largo por una página no gasta búsquedas.
            try? await Task.sleep(for: .milliseconds(350))
            for (position, track) in wanted.enumerated() {
                guard let self, !Task.isCancelled, Date() >= self.quietUntil else { return }
                await self.restoring?.value
                let known = self.cache[track.id] != nil
                let song = await self.resolve(track)
                if position == 0, let song, !Task.isCancelled { _ = try? await self.music.stream(for: song.id) }
                if !known { try? await Task.sleep(for: .milliseconds(200)) }
            }
        }
    }

    /// La playlist oficial del DJ de Spotify (la misma que usa mus).
    public static let djPlaylistId = "37i9dQZF1EYkqdzj48dyYq"
    public static var djContextURI: String { "spotify:playlist:\(djPlaylistId)" }

    // MARK: Resolucion

    /// Resuelve una pista de Spotify a su `Song` de YouTube Music. Prueba
    /// "artista titulo", luego solo el titulo, y por ultimo la busqueda
    /// general (canciones + tarjeta superior).
    public func resolve(_ track: SpotifyTrack) async -> Song? {
        await restoring?.value
        if let known = cache[track.id] {
            cache[track.id]?.usedAt = Date()
            return known.song
        }
        if let running = searching[track.id] { return await running.value }
        let task = Task { await self.search(for: track) }
        searching[track.id] = task
        let song = await task.value
        searching[track.id] = nil
        return song
    }

    private func search(for track: SpotifyTrack) async -> Song? {
        let queries = ["\(track.artistLine) \(track.title)", track.title]
        var seen: Set<String> = []
        var sawError: String?
        var sawRateLimit = false
        for query in queries where !query.isEmpty {
            let (results, error, failure) = await searchWithRetry(query, filter: .songs)
            if let error { sawError = error }
            if failure == .rateLimited || failure == .botCheck { sawRateLimit = true }
            guard let results else { continue }
            let fresh = results.songs.filter { !refused.contains($0.id) && seen.insert($0.id).inserted }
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
            let pool = (allResults.topSongs + allResults.songs).filter { !refused.contains($0.id) && seen.insert($0.id).inserted }
            if let song = Self.bestMatch(pool, for: track) {
                let enriched = await enrich(song, track: track)
                storeInCache(enriched, for: track.id)
                lastResolveError = nil
                return enriched
            }
        }
        if sawRateLimit {
            rateLimitAbort = true
            quietUntil = Date().addingTimeInterval(90)
        }
        lastResolveError = sawError
        return nil
    }

    private func storeInCache(_ song: Song, for trackId: String) {
        cache[trackId] = Match(song: song, usedAt: Date())
        index(song, for: trackId)
        if cache.count > 6000 {
            for (id, old) in cache.sorted(by: { $0.value.usedAt < $1.value.usedAt }).prefix(1000) {
                cache[id] = nil
                if reverseCache[old.song.id] == id { reverseCache[old.song.id] = nil }
            }
        }
        saveSoon()
    }

    private func index(_ song: Song, for trackId: String) {
        if let existing = reverseCache[song.id], existing <= trackId { return }
        reverseCache[song.id] = trackId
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
        await restoring?.value
        var window = shuffled ? tracks.shuffled() : Array(tracks.dropFirst(max(0, startIndex)))
        // Barajando da igual cuál abre: una ya conocida suena sin buscar nada.
        if shuffled, let known = window.prefix(40).firstIndex(where: { cache[$0.id] != nil }) { window.swapAt(0, known) }
        return await start(window, player: player, generation: generation)
    }

    /// Suena la primera que se encuentra, con las que ya se conocen detrás; el resto va llegando.
    private func start(_ window: [SpotifyTrack], player: Player, generation: Int) async -> Bool {
        preparing?.cancel()
        guard let (firstIndex, first) = await firstResolved(window, generation: generation),
              playGeneration == generation else { return false }
        var ready = [first]
        var next = firstIndex + 1
        while next < window.count, ready.count < 200, let known = cache[window[next].id] {
            ready.append(known.song)
            next += 1
        }
        willPlay?()
        player.play(ready)
        player.queueReserved = true
        enqueueResolvedInBackground(Array(window[next...]), player: player, generation: generation, playing: Set(ready.map(\.id)))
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
        let window = try await djWindow(shuffled: shuffled)
        guard playGeneration == generation else { throw SpotifyError.cancelled }
        guard !window.isEmpty else { throw SpotifyError.unresolved("la sesión del DJ (vacia)") }
        guard await start(window, player: player, generation: generation) else {
            if playGeneration != generation { throw SpotifyError.cancelled }
            let detail = lastResolveError.map { " (\($0))" } ?? ""
            throw SpotifyError.unresolved("la sesión del DJ en YouTube Music\(detail)")
        }
    }

    /// La lista del DJ oficial; si Spotify no deja leerla a esta app (403/404), una mezcla de Me
    /// gusta, distinta cada vez. Si Me gusta también falla, su error es el que se enseña.
    private func djWindow(shuffled: Bool) async throws -> [SpotifyTrack] {
        if !djListRefused {
            do {
                let tracks = try await djTracks()
                return shuffled ? tracks.shuffled() : tracks
            } catch let error as SpotifyError {
                guard case .http(let code, _) = error, code == 403 || code == 404 else { throw error }
                djListRefused = true
            }
        }
        return try await api.likedTracks(maxPages: 6).shuffled()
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
        var errors = 0
        // Unas pocas: si ninguna sale, el problema no es la canción, y seguir era esperar minutos.
        for (index, track) in window.prefix(10).enumerated() {
            if playGeneration != generation { return nil }
            if let song = await resolve(track) { return (index, song) }
            if lastResolveError != nil { errors += 1 }
            if rateLimitAbort || errors >= 2 { return nil }
        }
        return nil
    }

    /// Resuelve el resto por trozos de 8 y los anade a la cola a medida que
    /// llegan. En cada paso exige: generacion vigente y cola nuestra (la
    /// canción actual o las siguientes son las que puso esta orden). Al
    /// terminar (o al abortar por ajeno) libera la reserva de cola.
    private func enqueueResolvedInBackground(_ rest: [SpotifyTrack], player: Player, generation: Int, playing: Set<String>) {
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
            var expected = playing
            var index = 0
            var failures = 0
            func isOurs() -> Bool {
                self.playGeneration == generation
                    && (player.externalQueue != nil || !player.externalSessionOwnsNowPlaying)
                    && !Set(player.activeSongIDs).isDisjoint(with: expected)
            }
            while index < rest.count {
                // Ritmo de bateria: no resolver todo de golpe. Se continua
                // cuando quedan pocas en espera (minutos de margen, sin huecos).
                while player.activeSongIDs.count > 8 {
                    guard isOurs() else { return }
                    try? await Task.sleep(for: .seconds(3))
                }
                guard isOurs() else { return }
                self.rateLimitAbort = false
                var songs: [Song] = []
                var stuck = false
                let end = min(index + 8, rest.count)
                while index < end {
                    guard self.playGeneration == generation else { return }
                    if let song = await self.resolve(rest[index]) {
                        songs.append(song)
                        failures = 0
                    } else if self.lastResolveError != nil, failures < 4 {
                        // Sin red o con YouTube pidiendo aire no es "sin versión": se espera y
                        // se repite esta misma, en vez de saltarse la lista entera.
                        failures += 1
                        stuck = true
                        break
                    } else {
                        failures = 0
                    }
                    index += 1
                }
                guard isOurs() else { return }
                if !songs.isEmpty {
                    player.addToQueue(songs)
                    expected.formUnion(songs.map(\.id))
                }
                if stuck { try? await Task.sleep(for: .seconds(Double(failures) * 10)) }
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
