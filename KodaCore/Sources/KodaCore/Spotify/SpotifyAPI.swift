import Foundation

/// Cliente Web API de Spotify sobre la sesion de SpotifyAuth: dispositivos
/// (Connect/Alexa), transporte, cola, estado y catalogo (playlists, Me gusta,
/// escuchado reciente, busqueda). El audio en este equipo NO va por aqui: lo
/// resuelve el motor de YouTube de Koda (SpotifyPlayback); esto manda las
/// ordenes a los dispositivos del ecosistema y lee el catalogo.
///
/// Reintentos: un 401 fuerza un refresco de token y reintenta una vez; un
/// 429/5xx en un GET reintenta una vez tras 1 s.
@MainActor
public final class SpotifyAPIClient {
    public let auth: SpotifyAuth

    public init(auth: SpotifyAuth) {
        self.auth = auth
    }

    private func encode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: SpotifyAuth.strictAllowed) ?? s
    }

    /// Una pasada con token por llamada: 401 fuerza un refresco y reintenta una
    /// vez; 429/5xx en GET reintenta una vez tras 1 s. Devuelve codigo y cuerpo.
    private func perform(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> (code: Int, data: Data) {
        guard let url = URL(string: "https://api.spotify.com/v1" + path) else {
            throw SpotifyError.http(-1, "URL invalida")
        }
        var didForceRefresh = false
        var forceNext = false
        var retriedTransient = false
        while true {
            // El forzado es de un solo uso: si no, cada reintento posterior
            // (p. ej. el del 429) volvia a rotar el token sin necesidad.
            let force = forceNext
            forceNext = false
            let token = try await auth.accessToken(forceRefresh: force)
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401, !didForceRefresh {
                didForceRefresh = true
                forceNext = true
                continue
            }
            // §83: un 429 no aplicó la orden, así que también se reintenta en POST/PUT
            // (antes solo GET: next/pause del DJ se perdían en silencio al agotarse el cupo).
            if (code == 429 || (code >= 500 && method == "GET")), !retriedTransient {
                retriedTransient = true
                var delay: TimeInterval = 1
                if let header = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After"),
                   let secs = TimeInterval(header) {
                    delay = min(max(secs, 0), 10)
                }
                try? await Task.sleep(for: .seconds(delay))
                if Task.isCancelled { throw CancellationError() }
                continue
            }
            return (code, data)
        }
    }

    private func httpError(_ code: Int, _ data: Data, method: String, path: String) -> SpotifyError {
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let msg = ((obj["error"] as? [String: Any])?["message"] as? String) ?? "HTTP \(code)"
        let tag = path.split(separator: "?").first.map(String.init) ?? path
        return .http(code, "\(method) \(tag): \(msg)")
    }

    private func request(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> [String: Any] {
        let (code, data) = try await perform(path, method: method, body: body)
        if code == 204 { return [:] }
        guard (200..<300).contains(code) else { throw httpError(code, data, method: method, path: path) }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    /// Como `request` pero para respuestas array (p. ej. contains -> [Bool]).
    private func requestArray(_ path: String, method: String = "GET") async throws -> [Any] {
        let (code, data) = try await perform(path, method: method)
        if code == 204 { return [] }
        guard (200..<300).contains(code) else { throw httpError(code, data, method: method, path: path) }
        return (try? JSONSerialization.jsonObject(with: data)) as? [Any] ?? []
    }

    // MARK: Dispositivos y transporte

    public func devices() async throws -> [SpotifyDevice] {
        let obj = try await request("/me/player/devices")
        let list = (obj["devices"] as? [[String: Any]]) ?? []
        return list.compactMap { d in
            guard let id = d["id"] as? String else { return nil }
            return SpotifyDevice(id: id, name: d["name"] as? String ?? "Dispositivo", type: d["type"] as? String ?? "", isActive: d["is_active"] as? Bool ?? false)
        }
    }

    /// Una orden a un dispositivo. Si Spotify ya no lo encuentra (los altavoces dormidos cambian de
    /// id) se busca otra vez por su nombre y se repite. Devuelve el id que valió. `repeatable`:
    /// repetirla no hace daño, así que también se reintenta un fallo de sus servidores.
    @discardableResult
    public func onDevice(_ id: String, name: String, repeatable: Bool = false, _ order: (String) async throws -> Void) async throws -> String {
        do {
            try await order(id)
            return id
        } catch let error as SpotifyError {
            guard case .http(let code, _) = error, code == 404 || (repeatable && code >= 500) else { throw error }
            try await Task.sleep(for: .seconds(1))
            let found = try await devices()
            guard let device = found.first(where: { $0.id == id }) ?? found.first(where: { !name.isEmpty && $0.name == name }) else {
                throw SpotifyError.deviceGone(name)
            }
            try await order(device.id)
            return device.id
        }
    }

    public func play(deviceId: String?, uris: [String]? = nil, contextUri: String? = nil, offsetUri: String? = nil, positionMs: Int? = nil) async throws {
        var body: [String: Any] = [:]
        if let contextUri {
            body["context_uri"] = contextUri
            if let offsetUri { body["offset"] = ["uri": offsetUri] }
        } else if let uris {
            body["uris"] = uris
        }
        if let positionMs { body["position_ms"] = positionMs }
        _ = try await request("/me/player/play" + queryDevice(deviceId), method: "PUT", body: body.isEmpty ? nil : body)
    }

    public func pause(deviceId: String?) async throws {
        _ = try await request("/me/player/pause" + queryDevice(deviceId), method: "PUT")
    }

    public func resume(deviceId: String?) async throws {
        _ = try await request("/me/player/play" + queryDevice(deviceId), method: "PUT")
    }

    public func next(deviceId: String?) async throws {
        _ = try await request("/me/player/next" + queryDevice(deviceId), method: "POST")
    }

    public func previous(deviceId: String?) async throws {
        _ = try await request("/me/player/previous" + queryDevice(deviceId), method: "POST")
    }

    public func seek(deviceId: String?, positionMs: Int) async throws {
        _ = try await request("/me/player/seek?position_ms=\(positionMs)" + queryDevice(deviceId, prefix: "&"), method: "PUT")
    }

    public func setShuffle(deviceId: String?, on: Bool) async throws {
        _ = try await request("/me/player/shuffle?state=\(on)" + queryDevice(deviceId, prefix: "&"), method: "PUT")
    }

    public func setRepeat(deviceId: String?, mode: String) async throws {
        _ = try await request("/me/player/repeat?state=\(mode)" + queryDevice(deviceId, prefix: "&"), method: "PUT")
    }

    public func addToQueue(deviceId: String?, uri: String) async throws {
        var path = "/me/player/queue?uri=" + encode(uri)
        path += queryDevice(deviceId, prefix: "&")
        _ = try await request(path, method: "POST")
    }

    public func currentlyPlaying() async throws -> SpotifyPlaybackState? {
        let obj = try await request("/me/player?additional_types=track,episode")
        guard let item = obj["item"] as? [String: Any], let id = item["id"] as? String else { return nil }
        var artists = ((item["artists"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
        let album = item["album"] as? [String: Any]
        let show = item["show"] as? [String: Any]
        if artists.isEmpty, let showName = show?["name"] as? String { artists = [showName] }
        let images = ((album?["images"] ?? show?["images"]) as? [[String: Any]]) ?? []
        let artworkURL = Self.firstArtworkURL(images)
        let device = obj["device"] as? [String: Any]
        return SpotifyPlaybackState(
            trackId: id,
            title: item["name"] as? String ?? "",
            artistLine: artists.joined(separator: ", "),
            durationMs: (item["duration_ms"] as? Double) ?? Double((item["duration_ms"] as? Int) ?? 0),
            progressMs: (obj["progress_ms"] as? Double) ?? Double((obj["progress_ms"] as? Int) ?? 0),
            isPlaying: obj["is_playing"] as? Bool ?? false,
            deviceId: device?["id"] as? String ?? "",
            deviceName: device?["name"] as? String ?? "",
            artworkURL: artworkURL,
            albumTitle: (album?["name"] as? String) ?? (show?["name"] as? String),
            shuffleState: obj["shuffle_state"] as? Bool ?? false,
            repeatState: obj["repeat_state"] as? String ?? "off",
            contextUri: (obj["context"] as? [String: Any])?["uri"] as? String,
            deviceVolumePercent: device?["volume_percent"] as? Int)
    }

    /// Transfiere la sesion de Spotify a otro dispositivo (mus: PUT /me/player
    /// {device_ids, play}) — la sesion continua donde estaba, sin uri nueva.
    public func transfer(deviceIds: [String], play: Bool = true) async throws {
        _ = try await request("/me/player", method: "PUT", body: ["device_ids": deviceIds, "play": play])
    }

    /// La cola del dispositivo (mus: GET /me/player/queue). Episodios/locales
    /// se filtran con el mismo parseo que el resto del catalogo.
    public func queue(deviceId: String?) async throws -> SpotifyQueueState {
        let obj = try await request("/me/player/queue" + queryDevice(deviceId))
        let currentlyRaw = obj["currently_playing"] as? [String: Any]
        let currently = Self.parseTrack(currentlyRaw.flatMap { ($0["item"] as? [String: Any]) ?? $0 })
        let rawQueue = (obj["queue"] as? [[String: Any]]) ?? []
        let tracks = rawQueue.compactMap { Self.parseTrack(($0["item"] as? [String: Any]) ?? ($0["track"] as? [String: Any]) ?? $0) }
        return SpotifyQueueState(currentlyPlaying: currently, queue: tracks)
    }

    /// Volumen del dispositivo (mus: PUT /me/player/volume, con debounce en el llamante).
    public func setVolume(deviceId: String?, percent: Int) async throws {
        let clamped = max(0, min(100, percent))
        _ = try await request("/me/player/volume?volume_percent=\(clamped)" + queryDevice(deviceId, prefix: "&"), method: "PUT")
    }

    /// ¿Guardada en Me gusta? Ruta nueva /me/library con respaldo a /me/tracks
    /// ante 404, como en mus (su cuenta devolvia 403 en la vieja).
    public func trackLiked(_ trackId: String) async throws -> Bool {
        do {
            let arr = try await requestArray("/me/library/contains?uris=\(encode("spotify:track:\(trackId)"))")
            return arr.first as? Bool ?? false
        } catch let error as SpotifyError {
            if case .http(404, _) = error {
                let arr = try await requestArray("/me/tracks/contains?ids=\(encode(trackId))")
                return arr.first as? Bool ?? false
            }
            throw error
        }
    }

    /// Guarda/quita de Me gusta (misma doble ruta que `trackLiked`).
    public func setTrackLiked(_ trackId: String, liked: Bool) async throws {
        do {
            _ = try await request("/me/library?uris=\(encode("spotify:track:\(trackId)"))", method: liked ? "PUT" : "DELETE")
        } catch let error as SpotifyError {
            if case .http(404, _) = error {
                _ = try await request("/me/tracks?ids=\(encode(trackId))", method: liked ? "PUT" : "DELETE")
            } else {
                throw error
            }
        }
    }

    // MARK: Catalogo

    public func myPlaylists(maxPages: Int = 20) async throws -> [SpotifyPlaylist] {
        var out: [SpotifyPlaylist] = []
        var seenIDs = Set<String>()
        var offset = 0
        var pages = 0
        let pageLimit = maxPages <= 0 ? 1000 : maxPages
        while pages < pageLimit {
            pages += 1
            let obj = try await request("/me/playlists?limit=50&offset=\(offset)")
            let items = (obj["items"] as? [[String: Any]]) ?? []
            // Paginacion por offset sobre lista cambiante puede repetir: sin duplicar en la rejilla.
            out += items.compactMap { Self.parsePlaylist($0) }.filter { seenIDs.insert($0.id).inserted }
            if items.isEmpty || obj["next"] as? String == nil || obj["next"] is NSNull { break }
            offset += items.count
        }
        return out
    }

    /// Una página de Me gusta: sus canciones, dónde empieza la siguiente y cuántas hay en total.
    func likedPage(offset: Int) async throws -> (tracks: [SpotifyTrack], next: Int?, total: Int) {
        let obj = try await request("/me/tracks?limit=50&offset=\(offset)")
        let items = (obj["items"] as? [[String: Any]]) ?? []
        let tracks = items.compactMap { Self.parseTrack($0["track"] as? [String: Any]) ?? Self.parseTrack($0["item"] as? [String: Any]) }
        let more = !items.isEmpty && obj["next"] as? String != nil
        return (tracks, more ? offset + items.count : nil, obj["total"] as? Int ?? offset + items.count)
    }

    /// `maxPages <= 0` = todos los Me gusta.
    public func likedTracks(maxPages: Int = 4) async throws -> [SpotifyTrack] {
        var tracks: [SpotifyTrack] = []
        var offset: Int? = 0
        var pages = 0
        while let start = offset, maxPages <= 0 || pages < maxPages {
            let page = try await likedPage(offset: start)
            tracks += page.tracks
            offset = page.next
            pages += 1
        }
        return tracks
    }

    /// Lo escuchado ultimamente en Spotify (este equipo y dispositivos externos).
    public func recentlyPlayed(limit: Int = 24) async throws -> [SpotifyTrack] {
        let obj = try await request("/me/player/recently-played?limit=\(limit)")
        let items = (obj["items"] as? [[String: Any]]) ?? []
        return items.compactMap { Self.parseTrack($0["track"] as? [String: Any]) }
    }

    /// `maxPages <= 0` = todas las paginas (la lista completa, no 400).
    public func playlistTracks(id: String, maxPages: Int = 0) async throws -> [SpotifyTrack] {
        try await playlistPage(id: id, maxPages: maxPages).tracks
    }

    /// Las pistas y si están todas: un fallo a mitad de una lista larga deja las ya traídas.
    func playlistPage(id: String, maxPages: Int = 0) async throws -> (tracks: [SpotifyTrack], isComplete: Bool) {
        var tracks: [SpotifyTrack] = []
        var offset = 0
        var pages = 0
        let pageLimit = maxPages <= 0 ? 1000 : maxPages
        while pages < pageLimit {
            pages += 1
            // Feb-2026: /playlists/{id}/tracks fue ELIMINADO (devuelve 403 pelado);
            // el sucesor es /items y el campo paso de track a item. Se aceptan
            // ambos nombres por si la API vieja responde en cuentas antiguas.
            let obj: [String: Any]
            do {
                obj = try await request("/playlists/\(encode(id))/items?limit=100&offset=\(offset)")
            } catch {
                // Las paginas ya traidas se conservan (el pie "X de Y" lo enseña):
                // un fallo en la ultima pagina no tira una playlist larga a cero.
                if tracks.isEmpty { throw error }
                return (tracks, false)
            }
            let items = (obj["items"] as? [[String: Any]]) ?? []
            for it in items {
                let raw = (it["item"] as? [String: Any]) ?? (it["track"] as? [String: Any])
                if let t = Self.parseTrack(raw) { tracks.append(t) }
            }
            if items.isEmpty || obj["next"] as? String == nil || obj["next"] is NSNull { break }
            offset += items.count
        }
        return (tracks, true)
    }

    /// Los álbumes guardados en la biblioteca de Spotify, del más reciente al más antiguo.
    public func savedAlbums(maxPages: Int = 4) async throws -> [SpotifyAlbum] {
        var out: [SpotifyAlbum] = []
        var offset = 0
        for _ in 0..<max(1, maxPages) {
            let obj = try await request("/me/albums?limit=50&offset=\(offset)")
            let items = (obj["items"] as? [[String: Any]]) ?? []
            out += items.compactMap { Self.parseAlbum($0["album"] as? [String: Any]) }
            if items.isEmpty || obj["next"] as? String == nil { break }
            offset += items.count
        }
        return out
    }

    /// Un álbum con sus pistas. Las pistas de un álbum llegan sin álbum ni portada: los ponen aquí.
    public func album(id: String) async throws -> (album: SpotifyAlbum, tracks: [SpotifyTrack]) {
        let obj = try await request("/albums/\(encode(id))")
        guard let album = Self.parseAlbum(obj) else { throw SpotifyError.http(-1, "Respuesta de álbum inesperada") }
        var page = (obj["tracks"] as? [String: Any]) ?? [:]
        var tracks: [SpotifyTrack] = []
        var offset = 0
        while true {
            let items = (page["items"] as? [[String: Any]]) ?? []
            tracks += items.compactMap { Self.parseTrack($0, album: album) }
            offset += items.count
            guard !items.isEmpty, page["next"] as? String != nil else { break }
            page = try await request("/albums/\(encode(id))/tracks?limit=50&offset=\(offset)")
        }
        return (album, tracks)
    }

    public func artist(id: String) async throws -> SpotifyArtist {
        let obj = try await request("/artists/\(encode(id))")
        guard let artist = Self.parseArtist(obj) else { throw SpotifyError.http(-1, "Respuesta de artista inesperada") }
        return artist
    }

    /// La página de un artista. Sus más escuchadas ya no existen en la API (feb-2026), así que
    /// las canciones salen de la búsqueda, que las da por popularidad, quedándose solo con las suyas.
    public func artistPage(id: String, name: String) async throws -> SpotifyArtistPage {
        async let profile = artist(id: id)
        async let found = try? searchTracks("artist:\"\(name)\"")
        async let releases = try? artistAlbums(id: id)
        let artist = try await profile
        let songs = (await found ?? []).filter { track in track.artists.contains { $0.id == id } }
        return SpotifyArtistPage(artist: artist, songs: songs, albums: await releases ?? [])
    }

    /// De diez en diez: es el máximo que acepta hoy esta ruta para una app en modo desarrollador.
    func artistAlbums(id: String, maxPages: Int = 3) async throws -> [SpotifyAlbum] {
        var out: [SpotifyAlbum] = []
        var seen = Set<String>()
        var offset = 0
        for _ in 0..<maxPages {
            let obj: [String: Any]
            do {
                obj = try await request("/artists/\(encode(id))/albums?include_groups=album,single&limit=10&offset=\(offset)")
            } catch {
                if out.isEmpty { throw error }
                break
            }
            let items = (obj["items"] as? [[String: Any]]) ?? []
            out += items.compactMap { Self.parseAlbum($0) }.filter { seen.insert($0.id).inserted }
            if items.isEmpty || obj["next"] as? String == nil { break }
            offset += items.count
        }
        return out
    }

    public func searchTracks(_ query: String, limit: Int = 10) async throws -> [SpotifyTrack] {
        // Feb-2026: el maximo de busqueda bajo de 50 a 10.
        let obj = try await request("/search?q=\(encode(query))&type=track&limit=\(min(limit, 10))")
        return Self.parseSearch(obj).tracks
    }

    /// Canciones, artistas, álbumes y playlists de una vez.
    public func search(_ query: String) async throws -> SpotifySearchResults {
        Self.parseSearch(try await request("/search?q=\(encode(query))&type=track,artist,album,playlist&limit=10"))
    }

    // MARK: Parseo

    static func parseSearch(_ obj: [String: Any]) -> SpotifySearchResults {
        // La busqueda de playlists mete nulos entre los resultados: fila a fila, no de golpe.
        func items(_ key: String) -> [[String: Any]] {
            (((obj[key] as? [String: Any])?["items"] as? [Any]) ?? []).compactMap { $0 as? [String: Any] }
        }
        var out = SpotifySearchResults()
        out.tracks = items("tracks").compactMap { parseTrack($0) }
        out.artists = items("artists").compactMap { parseArtist($0) }
        out.albums = items("albums").compactMap { parseAlbum($0) }
        out.playlists = items("playlists").compactMap { parsePlaylist($0) }
        return out
    }

    /// `album` pone lo que falta en las pistas que llegan dentro de su propio álbum.
    static func parseTrack(_ t: [String: Any]?, album parent: SpotifyAlbum? = nil) -> SpotifyTrack? {
        guard let t, let id = t["id"] as? String, let name = t["name"] as? String else { return nil }
        // Episodios y locales no son canciones: su uri/duracion mentirian al resolver.
        if let type = t["type"] as? String, type != "track" { return nil }
        if (t["is_local"] as? Bool) == true { return nil }
        let artists = (t["artists"] as? [[String: Any]]) ?? []
        let album = t["album"] as? [String: Any]
        let images = (album?["images"] as? [[String: Any]]) ?? []
        let durMs = (t["duration_ms"] as? Double) ?? Double((t["duration_ms"] as? Int) ?? 0)
        return SpotifyTrack(id: id, title: name, artistLine: artists.compactMap { $0["name"] as? String }.joined(separator: ", "),
                            artists: parseRefs(artists),
                            albumTitle: album?["name"] as? String ?? parent?.name, albumId: album?["id"] as? String ?? parent?.id,
                            durationMs: durMs, artworkURL: Self.firstArtworkURL(images) ?? parent?.artworkURL)
    }

    static func parseAlbum(_ a: [String: Any]?) -> SpotifyAlbum? {
        guard let a, let id = a["id"] as? String, let name = a["name"] as? String else { return nil }
        let artists = (a["artists"] as? [[String: Any]]) ?? []
        return SpotifyAlbum(id: id, name: name, artistLine: artists.compactMap { $0["name"] as? String }.joined(separator: ", "),
                            artists: parseRefs(artists), kind: a["album_type"] as? String ?? "album",
                            year: (a["release_date"] as? String).map { String($0.prefix(4)) },
                            artworkURL: firstArtworkURL((a["images"] as? [[String: Any]]) ?? []))
    }

    static func parseArtist(_ a: [String: Any]?) -> SpotifyArtist? {
        guard let a, let id = a["id"] as? String, let name = a["name"] as? String else { return nil }
        return SpotifyArtist(id: id, name: name, artworkURL: firstArtworkURL((a["images"] as? [[String: Any]]) ?? []))
    }

    static func parsePlaylist(_ p: [String: Any]?) -> SpotifyPlaylist? {
        guard let p, let id = p["id"] as? String, let name = p["name"] as? String else { return nil }
        let owner = ((p["owner"] as? [String: Any])?["display_name"] as? String) ?? ""
        return SpotifyPlaylist(id: id, name: name, detail: owner.isEmpty ? nil : owner,
                               trackCount: ((p["items"] as? [String: Any])?["total"] as? Int) ?? ((p["tracks"] as? [String: Any])?["total"] as? Int),
                               artworkURL: firstArtworkURL((p["images"] as? [[String: Any]]) ?? []))
    }

    private static func parseRefs(_ artists: [[String: Any]]) -> [SpotifyRef] {
        artists.compactMap { artist in
            guard let id = artist["id"] as? String, let name = artist["name"] as? String else { return nil }
            return SpotifyRef(id: id, name: name)
        }
    }

    /// La primera imagen con URL valida (si la primera entrada viene rota, no se pierde la portada).
    private static func firstArtworkURL(_ images: [[String: Any]]) -> URL? {
        for image in images {
            if let raw = image["url"] as? String, let url = URL(string: raw) { return url }
        }
        return nil
    }

    private func queryDevice(_ deviceId: String?, prefix: String = "?") -> String {
        guard let deviceId, !deviceId.isEmpty else { return "" }
        return "\(prefix)device_id=\(encode(deviceId))"
    }
}
