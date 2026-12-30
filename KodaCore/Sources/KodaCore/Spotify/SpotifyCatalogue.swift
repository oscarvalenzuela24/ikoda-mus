import Foundation

/// Las pistas de una playlist o de un álbum, como se guardan para abrir la página al instante.
public struct SpotifyTrackPage: Codable, Sendable {
    public var tracks: [SpotifyTrack]
    public var album: SpotifyAlbum?
    public var savedAt: Date

    public init(tracks: [SpotifyTrack], album: SpotifyAlbum? = nil, savedAt: Date = Date()) {
        self.tracks = tracks
        self.album = album
        self.savedAt = savedAt
    }

    /// Recién traída: volver a entrar no la pide otra vez.
    public var isFresh: Bool { Date().timeIntervalSince(savedAt) < 120 }
}

/// El catálogo de Spotify, compartido por el Home y la pestaña Spotify. Lo último visto se guarda
/// en disco y se enseña al abrir la app; luego se pone al día sin vaciar nada: una sola pasada a
/// la vez, con TTL.
///
/// Cada endpoint carga por su cuenta: si Spotify deniega uno (403 de politica de la app, modo
/// desarrollador...) los demas siguen enseñandose, y el error queda etiquetado en `lastError`.
@MainActor
@Observable
public final class SpotifyCatalogue {
    public private(set) var playlists: [SpotifyPlaylist] = []
    public private(set) var liked: [SpotifyTrack] = []
    public private(set) var recent: [SpotifyTrack] = []
    public private(set) var albums: [SpotifyAlbum] = []
    /// Los artistas que más salen en lo reciente y en Me gusta.
    public private(set) var artists: [SpotifyArtist] = []
    /// Cuántas canciones hay en Me gusta, aunque aquí solo estén las primeras.
    public private(set) var likedTotal: Int?
    /// True en cuanto hay algo que enseñar o el primer intento termina (aunque falle).
    public private(set) var isLoaded = false
    /// Errores de la ultima carga, etiquetados: "Tus playlists: ...".
    public private(set) var lastError: String?

    private struct Saved: Codable, Sendable {
        var playlists: [SpotifyPlaylist]
        var liked: [SpotifyTrack]
        var likedIsFull: Bool
        var likedTotal: Int?
        var recent: [SpotifyTrack]
        var albums: [SpotifyAlbum]
        var artists: [SpotifyArtist]
    }

    private let api: SpotifyAPIClient
    private let disk: SpotifyDisk?
    @ObservationIgnored private var restoring: Task<Void, Never>?
    @ObservationIgnored private var inFlight: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var loadedAt: Date?
    /// `liked` es la lista entera, no solo las primeras.
    @ObservationIgnored private var likedIsFull = false

    /// Lo fresco que se considera un catálogo ya cargado (5 min).
    public static let ttl: TimeInterval = 300

    /// `directory` es donde se guarda lo último visto; nil no guarda nada.
    public init(api: SpotifyAPIClient, directory: URL? = nil) {
        self.api = api
        disk = directory.map { SpotifyDisk(directory: $0) }
        restoring = Task { [weak self] in await self?.restore() }
    }

    private func restore() async {
        guard let disk else { return }
        disk.prune(keeping: 300)
        let generation = loadGeneration
        guard let saved = await disk.load(Saved.self, "catalogue"), loadGeneration == generation, !isLoaded else { return }
        playlists = saved.playlists
        liked = saved.liked
        likedIsFull = saved.likedIsFull
        likedTotal = saved.likedTotal
        recent = saved.recent
        albums = saved.albums
        artists = saved.artists
        isLoaded = !(playlists.isEmpty && liked.isEmpty && recent.isEmpty && albums.isEmpty)
    }

    private func save() {
        disk?.save(Saved(playlists: playlists, liked: liked, likedIsFull: likedIsFull, likedTotal: likedTotal,
                         recent: recent, albums: albums, artists: artists), "catalogue")
    }

    /// Cuenta cambiada (desconectar/conectar): fuera lo anterior, también del disco.
    public func invalidate() {
        loadGeneration += 1
        inFlight?.cancel()
        inFlight = nil
        playlists = []
        liked = []
        recent = []
        albums = []
        artists = []
        likedTotal = nil
        isLoaded = false
        loadedAt = nil
        likedIsFull = false
        lastError = nil
        disk?.removeAll()
    }

    /// Pone el catálogo al día. Sin `force`, no repite lo cargado hace poco.
    /// Llamadas simultaneas comparten una misma pasada.
    public func refresh(force: Bool = false) async {
        await restoring?.value
        if let inFlight { return await inFlight.value }
        if !force, let loadedAt {
            // Con error reciente no se machaca la radio en cada aparicion: 60 s de respiro.
            let freshness: TimeInterval = lastError == nil ? Self.ttl : 60
            if Date().timeIntervalSince(loadedAt) < freshness { return }
        }
        let generation = loadGeneration
        let task = Task { await load(generation) }
        inFlight = task
        await task.value
    }

    /// En paralelo, y cada parte se enseña en cuanto llega.
    private func load(_ generation: Int) async {
        async let playlistsError = part("Tus playlists", generation) { [api] in
            let new = try await api.myPlaylists()
            return { if $0.playlists != new { $0.playlists = new } }
        }
        async let recentError = part("Escuchado reciente", generation) { [api] in
            let new = try await api.recentlyPlayed()
            return { if $0.recent != new { $0.recent = new } }
        }
        async let albumsError = part("Tus álbumes", generation) { [api] in
            let new = try await api.savedAlbums()
            return { if $0.albums != new { $0.albums = new } }
        }
        async let likedError = likedPart(generation)
        let errors = [await playlistsError, await likedError, await recentError, await albumsError].compactMap { $0 }
        guard loadGeneration == generation else { return }
        lastError = errors.isEmpty ? nil : errors.joined(separator: "; ")
        isLoaded = true
        loadedAt = Date()
        inFlight = nil
        save()
        await loadArtists(generation)
    }

    private func part(_ name: String, _ generation: Int, _ fetch: @MainActor () async throws -> @MainActor (SpotifyCatalogue) -> Void) async -> String? {
        do {
            let apply = try await fetch()
            if loadGeneration == generation { apply(self) }
            return nil
        } catch {
            return "\(name): \(error.localizedDescription)"
        }
    }

    private func likedPart(_ generation: Int) async -> String? {
        do {
            try await updateLiked(generation, whole: false)
            return nil
        } catch {
            return "Me gusta: \(error.localizedDescription)"
        }
    }

    // MARK: Me gusta

    /// La lista entera, al abrir su página. Si lo único nuevo está arriba, basta una petición.
    public func loadAllLiked() async throws {
        await restoring?.value
        try await updateLiked(loadGeneration, whole: true)
        save()
    }

    private func updateLiked(_ generation: Int, whole: Bool) async throws {
        let first = try await api.likedPage(offset: 0)
        guard loadGeneration == generation else { return }
        let merged = Self.merge(first.tracks, into: liked)
        if likedIsFull, let merged, let likedTotal, likedTotal + merged.added == first.total {
            if merged.added > 0 { liked = merged.tracks }
            self.likedTotal = first.total
            return
        }
        if !whole, !liked.isEmpty {
            // Algo se quitó o cambió más abajo: la lista entera se repasa al abrir su página.
            if let merged, merged.added > 0 { liked = merged.tracks }
            likedTotal = first.total
            likedIsFull = false
            return
        }
        var tracks = first.tracks
        var offset = first.next
        var pages = 1
        while let next = offset, whole || pages < 4 {
            let page = try await api.likedPage(offset: next)
            guard loadGeneration == generation else { return }
            tracks += page.tracks
            offset = page.next
            pages += 1
        }
        if liked != tracks { liked = tracks }
        likedTotal = first.total
        likedIsFull = offset == nil
    }

    /// Pone delante de `known` lo nuevo de `first`, su primera página recién leída. Nil cuando no
    /// encajan, y entonces hay que leerla entera.
    nonisolated static func merge(_ first: [SpotifyTrack], into known: [SpotifyTrack]) -> (tracks: [SpotifyTrack], added: Int)? {
        let ids = known.prefix(first.count).map(\.id)
        for added in first.indices {
            let tail = first[added...].map(\.id)
            if ids.count >= tail.count, Array(ids.prefix(tail.count)) == tail {
                return (Array(first[..<added]) + known, added)
            }
        }
        return nil
    }

    /// Un Me gusta puesto o quitado desde mus, para que las listas lo digan al momento.
    public func noteLiked(_ track: SpotifyTrack, _ isLiked: Bool) {
        let known = liked.contains { $0.id == track.id }
        guard known != isLiked else { return }
        if isLiked { liked.insert(track, at: 0) } else { liked.removeAll { $0.id == track.id } }
        likedTotal = likedTotal.map { max(0, $0 + (isLiked ? 1 : -1)) }
        save()
    }

    /// Si está en Me gusta, por lo que se sabe aquí.
    public func isLiked(_ id: String) -> Bool { liked.contains { $0.id == id } }

    // MARK: Artistas

    private func loadArtists(_ generation: Int) async {
        let top = Self.topArtists(recent: recent, liked: liked)
        guard !top.isEmpty else { return }
        var known: [String: SpotifyArtist] = [:]
        for artist in artists where artist.artworkURL != nil { known[artist.id] = artist }
        var out: [SpotifyArtist] = []
        for ref in top {
            if let artist = known[ref.id] {
                out.append(artist)
            } else {
                // La foto solo viene en la página de cada uno: se pide una vez y queda guardada.
                out.append((try? await api.artist(id: ref.id)) ?? SpotifyArtist(id: ref.id, name: ref.name))
            }
            guard loadGeneration == generation else { return }
        }
        guard out != artists else { return }
        artists = out
        save()
    }

    /// Lo reciente pesa más que un Me gusta antiguo.
    nonisolated static func topArtists(recent: [SpotifyTrack], liked: [SpotifyTrack], limit: Int = 12) -> [SpotifyRef] {
        var score: [String: Int] = [:]
        var order: [SpotifyRef] = []
        for (tracks, weight) in [(recent, 3), (Array(liked.prefix(300)), 1)] {
            for track in tracks {
                guard let ref = track.artists.first else { continue }
                if score[ref.id] == nil { order.append(ref) }
                score[ref.id, default: 0] += weight
            }
        }
        let ranked = order.enumerated().sorted { a, b in
            let left = score[a.element.id] ?? 0, right = score[b.element.id] ?? 0
            return left == right ? a.offset < b.offset : left > right
        }
        return ranked.prefix(limit).map(\.element)
    }

    // MARK: Páginas

    public func savedTracks(playlist id: String) async -> SpotifyTrackPage? {
        await disk?.load(SpotifyTrackPage.self, "playlist-\(id)")
    }

    public func loadTracks(playlist id: String) async throws -> SpotifyTrackPage {
        let generation = loadGeneration
        let (tracks, isComplete) = try await api.playlistPage(id: id)
        let page = SpotifyTrackPage(tracks: tracks)
        // Una lista a medias por un fallo de red no pisa la entera que ya había.
        if isComplete, loadGeneration == generation { disk?.save(page, "playlist-\(id)") }
        return page
    }

    public func savedAlbum(_ id: String) async -> SpotifyTrackPage? {
        await disk?.load(SpotifyTrackPage.self, "album-\(id)")
    }

    public func loadAlbum(_ id: String) async throws -> SpotifyTrackPage {
        let generation = loadGeneration
        let (album, tracks) = try await api.album(id: id)
        let page = SpotifyTrackPage(tracks: tracks, album: album)
        if loadGeneration == generation { disk?.save(page, "album-\(id)") }
        return page
    }

    public func savedArtist(_ id: String) async -> SpotifyArtistPage? {
        await disk?.load(SpotifyArtistPage.self, "artist-\(id)")
    }

    public func loadArtist(_ id: String, name: String) async throws -> SpotifyArtistPage {
        let generation = loadGeneration
        let page = try await api.artistPage(id: id, name: name)
        if loadGeneration == generation { disk?.save(page, "artist-\(id)") }
        return page
    }
}
