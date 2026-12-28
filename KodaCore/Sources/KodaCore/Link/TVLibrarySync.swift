import Foundation
import Observation

/// The listener's library on the TV, so mus there is theirs with the phone out of the house. The
/// phone's is the good one: the TV sends what was changed on it (`lib_ops`), the phone makes those
/// changes here, where they reach the account too, and answers with the whole library.
@MainActor
final class TVLibrarySync {
    private let library: Library
    private let send: ([Data]) -> Void
    /// The last of the TV's changes made here; nil until the TV says it takes a library.
    private var done: Int?
    private var sent: TVLibrarySnapshot?
    private var sentDone = -1
    private var work: Task<Void, Never>?
    private var isWatching = false

    init(library: Library, send: @escaping ([Data]) -> Void) {
        self.library = library
        self.send = send
    }

    func received(_ changes: [TVLibraryChange], last: Int) {
        for change in changes { library.apply(change) }
        done = last
        update(after: .zero)
    }

    /// The connection is over; the next one starts from the TV's word again.
    func stop() {
        done = nil
        sent = nil
        sentDone = -1
        work?.cancel()
    }

    private func update(after delay: Duration) {
        work?.cancel()
        work = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, let done = self.done else { return }
            let snapshot = TVLibrarySnapshot(self.library)
            self.watch()
            guard snapshot != self.sent || done != self.sentDone else { return }
            let lines = await Task.detached(priority: .utility) { snapshot.lines(done: done) }.value
            guard !Task.isCancelled, self.done == done else { return }
            self.sent = snapshot
            self.sentDone = done
            self.send(lines)
        }
    }

    /// A change here goes out once things settle: an account sync touches the library many times.
    private func watch() {
        guard !isWatching else { return }
        isWatching = true
        withObservationTracking {
            _ = (library.liked, library.userPlaylists, library.albums, library.playlists, library.artists, library.notInterested)
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.isWatching = false
                if self.done != nil { self.update(after: .seconds(1.5)) }
            }
        }
    }
}

/// One change made on the TV. The names are those of mus-tv's `library/LibraryChange.kt`.
nonisolated enum TVLibraryChange: Equatable, Sendable {
    case like(Song, Bool)
    case album(AlbumSummary, Bool)
    case playlist(PlaylistSummary, Bool)
    case artist(ArtistSummary, Bool)
    case list(UUID, name: String, Bool)
    case inList(UUID, Song, Bool)

    /// Nil for a kind this version doesn't know.
    init?(_ o: JSONFields) {
        guard let on = o.on else { return nil }
        switch o.op {
        case "like":
            guard let song = o.song?.song else { return nil }
            self = .like(song, on)
        case "save":
            guard let item = o.item, !item.id.isEmpty else { return nil }
            let artwork = URL(string: item.art ?? "").flatMap { $0.scheme == "https" ? Artwork(url: $0) : nil }
            let title = item.title ?? "", subtitle = item.sub ?? ""
            switch item.type {
            case "albums":
                self = .album(AlbumSummary(id: item.id, title: title, artistLine: subtitle, artwork: artwork), on)
            case "playlists":
                self = .playlist(PlaylistSummary(id: TVLibrarySnapshot.bare(item.id), title: title, subtitle: subtitle, artwork: artwork), on)
            case "artists":
                self = .artist(ArtistSummary(id: item.id, name: title, subtitle: subtitle, artwork: artwork), on)
            default: return nil
            }
        case "list":
            guard let id = o.id.flatMap(UUID.init(uuidString:)) else { return nil }
            self = .list(id, name: o.name ?? "", on)
        case "in":
            guard let id = o.id.flatMap(UUID.init(uuidString:)), let song = o.song?.song else { return nil }
            self = .inList(id, song, on)
        default: return nil
        }
    }

    struct JSONFields: Decodable, Sendable {
        var op: String?
        var on: Bool?
        var id: String?
        var name: String?
        var song: Track?
        var item: Item?

        struct Item: Decodable, Sendable {
            var type: String?
            var id: String
            var title: String?
            var sub: String?
            var art: String?
        }

        struct Track: Decodable, Sendable {
            var id: String
            var title: String?
            var artist: String?
            var album: String?
            var ms: Int?
            var art: String?
            var artistId: String?
            var albumId: String?
            var video: Bool?

            var song: Song? {
                let line = artist ?? ""
                let song = Song(id: id, title: title ?? "", artistLine: line,
                                artists: artistId.map { [ArtistRef(id: $0, name: line)] } ?? [],
                                album: albumId.map { AlbumRef(id: $0, title: album ?? "") },
                                duration: ms.flatMap { $0 > 0 ? Double($0) / 1000 : nil },
                                artwork: URL(string: art ?? "").flatMap { $0.scheme == "https" ? Artwork(url: $0) : nil },
                                isVideo: video ?? false)
                return TVWire.isPlayable(song) ? song : nil
            }
        }
    }
}

extension Library {
    /// Every one of these can be told twice and leaves the library the same.
    func apply(_ change: TVLibraryChange) {
        switch change {
        case .like(let song, let on): if isLiked(song) != on { setLiked(song, on) }
        case .album(let album, let on): if isSaved(album: album.id) != on { toggleSave(album) }
        case .playlist(let playlist, let on): if isSaved(playlist: playlist.id) != on { toggleSave(playlist) }
        case .artist(let artist, let on): if isSaved(artist: artist.id) != on { toggleSave(artist) }
        case .list(let id, let name, true): if userPlaylist(id) == nil { createPlaylist(named: name, id: id) }
        case .list(let id, _, false): if userPlaylist(id) != nil { deletePlaylist(id) }
        case .inList(let id, let song, true): _ = add([song], toPlaylist: id)
        case .inList(let id, let song, false): _ = remove([song], fromPlaylist: id)
        }
    }
}

/// What the TV gets: all of the library it has a place for.
nonisolated struct TVLibrarySnapshot: Equatable, Sendable {
    var liked: [Song] = []
    var lists: [UserPlaylist] = []
    var albums: [AlbumSummary] = []
    var playlists: [PlaylistSummary] = []
    var artists: [ArtistSummary] = []
    var hidden: [String] = []
    /// Newest first. It rides along with the rest and is no reason to send by itself.
    var heard: [SongStats] = []

    private static let heardKept = 300
    /// The TV reads lines of at most 512 KB; a song takes some 400 bytes.
    static let perLine = 300

    @MainActor init(_ library: Library) {
        liked = library.liked
        lists = library.userPlaylists
        albums = library.albums
        playlists = library.playlists
        artists = library.artists
        hidden = library.notInterested.songs.map(\.id) + library.notInterested.artists.compactMap(\.id)
        heard = Array(library.songStats.values.sorted { $0.lastPlayed > $1.lastPlayed }.prefix(Self.heardKept))
    }

    static func == (a: Self, b: Self) -> Bool {
        a.liked == b.liked && a.lists == b.lists && a.albums == b.albums && a.playlists == b.playlists
            && a.artists == b.artists && a.hidden == b.hidden
    }

    /// The TV names a playlist by its page, `VL` and all; the library here, without it.
    static func bare(_ id: String) -> String { id.hasPrefix("VL") ? String(id.dropFirst(2)) : id }

    /// The library as messages. A key met again goes on where the last left off, and so does a list
    /// with the same id; the TV takes it all at the one marked `last`.
    func lines(done: Int) -> [Data] {
        var parts: [[String: Any]] = []
        func add(_ key: String, _ items: [[String: Any]]) {
            for piece in Self.pieces(items) { parts.append([key: piece]) }
        }
        add("liked", Self.songs(liked))
        for list in lists {
            let songs = Self.pieces(Self.songs(list.songs))
            for piece in songs.isEmpty ? [[]] : songs {
                parts.append(["lists": [["id": list.id.uuidString, "name": list.name, "summary": list.summary ?? "", "songs": piece]]])
            }
        }
        add("albums", albums.map { Self.card($0.id, $0.title, $0.artistLine, $0.artwork) })
        add("playlists", playlists.map { Self.card("VL" + Self.bare($0.id), $0.title, $0.subtitle, $0.artwork) })
        add("artists", artists.map { Self.card($0.id, $0.name, $0.subtitle, $0.artwork) })
        add("heard", heard.filter { TVWire.isPlayable($0.song) }.map { stats in
            Self.song(stats.song).merging(["at": Int(stats.lastPlayed.timeIntervalSince1970 * 1000), "plays": stats.plays]) { $1 }
        })
        parts.append(["hidden": hidden, "last": true, "ack": done])
        return parts.map { TVWire.encoded($0.merging(["t": "library"]) { $1 }) }
    }

    private static func pieces(_ items: [[String: Any]]) -> [[[String: Any]]] {
        stride(from: 0, to: items.count, by: perLine).map { Array(items[$0..<min($0 + perLine, items.count)]) }
    }

    private static func songs(_ songs: [Song]) -> [[String: Any]] { songs.filter(TVWire.isPlayable).map(song) }

    private static func song(_ song: Song) -> [String: Any] {
        var o: [String: Any] = ["id": song.id, "title": song.title, "artist": song.artistLine, "album": song.album?.title ?? "",
                                "ms": Int((song.duration ?? 0) * 1000), "art": art(song.artwork)]
        if let artist = song.artists.lazy.compactMap(\.id).first { o["artistId"] = artist }
        if let album = song.album?.id { o["albumId"] = album }
        if song.isVideo { o["video"] = true }
        return o
    }

    private static func card(_ id: String, _ title: String, _ subtitle: String?, _ artwork: Artwork?) -> [String: Any] {
        ["id": id, "title": title, "sub": subtitle ?? "", "art": art(artwork)]
    }

    private static func art(_ artwork: Artwork?) -> String { artwork?.url(pixels: 800).absoluteString ?? "" }
}
