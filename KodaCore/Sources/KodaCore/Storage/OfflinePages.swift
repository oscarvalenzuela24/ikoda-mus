import Foundation

/// Album and playlist track lists kept on disk, so a page that has been opened once still
/// opens, and plays its downloaded songs, with no connection.
public struct OfflinePages: Sendable {
    private let directory: URL
    /// Each file is a few kilobytes; past this the least recently used go.
    private let limit: Int

    public init(directory: URL, limit: Int = 1000) {
        self.directory = directory
        self.limit = limit
    }

    public func save(_ page: AlbumPage) {
        guard !page.songs.isEmpty else { return }
        write(page, to: "album-\(page.album.id)")
    }

    public func save(_ page: PlaylistPage) {
        guard !page.songs.isEmpty else { return }
        // A long playlist arrives a page at a time: reopening it must not cut the list
        // already kept back to its first page.
        if page.continuation != nil, let kept = playlist(page.playlist.id),
           kept.songs.count > page.songs.count, kept.songs.starts(with: page.songs) { return }
        write(page, to: "playlist-\(page.playlist.id)")
    }

    /// The saved page; without one, the album rebuilt from the songs held on the device
    /// (downloads made before pages were kept). Nil when the device has nothing of it.
    public func album(_ summary: AlbumSummary, held: [Song]) -> AlbumPage? {
        if let page: AlbumPage = read("album-\(summary.id)") { return page }
        let songs = held.filter { $0.album?.id == summary.id }
        guard !songs.isEmpty else { return nil }
        return AlbumPage(album: summary, description: nil, detailLine: nil, songs: songs, otherVersions: [], audioPlaylistId: nil)
    }

    public func playlist(_ id: String) -> PlaylistPage? {
        guard var page: PlaylistPage = read("playlist-\(id)") else { return nil }
        // There is no next page to ask for without a connection.
        page.continuation = nil
        return page
    }

    private func url(_ name: String) -> URL {
        directory.appending(path: name.replacingOccurrences(of: "/", with: "_") + ".json")
    }

    private func write(_ page: some Encodable, to name: String) {
        guard let data = try? JSONEncoder().encode(page) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url(name), options: .atomic)
        prune()
    }

    private func read<T: Decodable>(_ name: String) -> T? {
        let file = url(name)
        guard let data = try? Data(contentsOf: file), let page = try? JSONDecoder().decode(T.self, from: data) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return page
    }

    private func prune() {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys),
              files.count > limit else { return }
        func used(_ file: URL) -> Date {
            (try? file.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? .distantPast
        }
        for file in files.sorted(by: { used($0) < used($1) }).prefix(files.count - limit) {
            try? FileManager.default.removeItem(at: file)
        }
    }
}
