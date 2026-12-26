import Foundation
import Testing
@testable import KodaCore

struct OfflinePagesTests {
    private func pages() -> OfflinePages {
        OfflinePages(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
    }

    private let summary = AlbumSummary(id: "MPREb_a", title: "Record", artistLine: "Band")

    private func song(_ id: String, album: String) -> Song {
        var song = Song(id: id, title: id, artistLine: "Band")
        song.album = AlbumRef(id: album, title: "Record")
        return song
    }

    @Test func savedAlbumOpensInItsOwnOrder() {
        let store = pages()
        let songs = [song("one", album: summary.id), song("two", album: summary.id)]
        store.save(AlbumPage(album: summary, description: nil, detailLine: "2 songs", songs: songs, otherVersions: [], audioPlaylistId: nil))
        let page = store.album(summary, held: [])
        #expect(page?.songs.map(\.id) == ["one", "two"])
        #expect(page?.detailLine == "2 songs")
    }

    @Test func albumWithoutASavedPageIsBuiltFromHeldSongs() {
        let held = [song("mine", album: summary.id), song("other", album: "MPREb_b")]
        #expect(pages().album(summary, held: held)?.songs.map(\.id) == ["mine"])
        #expect(pages().album(summary, held: []) == nil)
    }

    @Test func reopeningALongPlaylistKeepsTheSongsAlreadyLoaded() {
        let store = pages()
        let list = PlaylistSummary(id: "VLPL1", title: "Mix", subtitle: "")
        let first = [song("one", album: "x")]
        var page = PlaylistPage(playlist: list, author: nil, detailLine: nil, description: nil,
                                songs: first + [song("two", album: "x")], continuation: "next")
        store.save(page)
        page.songs = first
        store.save(page)
        #expect(store.playlist(list.id)?.songs.map(\.id) == ["one", "two"])
        #expect(store.playlist(list.id)?.continuation == nil)
    }
}
