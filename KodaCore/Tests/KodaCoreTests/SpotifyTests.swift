import Foundation
import Testing
@testable import KodaCore

@MainActor
struct SpotifyTests {
    private func track(_ id: String, artist: String = "a") -> SpotifyTrack {
        SpotifyTrack(id: id, title: id, artistLine: artist, artists: [SpotifyRef(id: artist, name: artist)])
    }

    private func json(_ text: String) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    @Test func newLikesGoOnTopOfTheKnownOnes() throws {
        let known = ["1", "2", "3", "4"].map { track($0) }
        let same = try #require(SpotifyCatalogue.merge(["1", "2"].map { track($0) }, into: known))
        #expect(same.added == 0)
        #expect(same.tracks.map(\.id) == ["1", "2", "3", "4"])
        let two = try #require(SpotifyCatalogue.merge(["9", "8", "1"].map { track($0) }, into: known))
        #expect(two.added == 2)
        #expect(two.tracks.map(\.id) == ["9", "8", "1", "2", "3", "4"])
    }

    @Test func likesThatDontLineUpAreReadWhole() {
        let known = ["1", "2", "3"].map { track($0) }
        #expect(SpotifyCatalogue.merge(["1", "3"].map { track($0) }, into: known) == nil)
        #expect(SpotifyCatalogue.merge(["7", "8"].map { track($0) }, into: known) == nil)
    }

    @Test func recentArtistsWeighMore() {
        let top = SpotifyCatalogue.topArtists(recent: [track("1", artist: "new")],
                                              liked: [track("2", artist: "old"), track("3", artist: "old")])
        #expect(top.map(\.id) == ["new", "old"])
    }

    @Test func searchSkipsTheNullsSpotifySendsAmongPlaylists() throws {
        let found = SpotifyAPIClient.parseSearch(try json("""
        {"tracks":{"items":[{"id":"t","name":"Song","type":"track","duration_ms":1000,"artists":[{"id":"ar","name":"Artist"}],
          "album":{"id":"al","name":"Album","images":[{"url":"https://i.scdn.co/image/ab67616d0000b273aa"}]}}]},
         "artists":{"items":[{"id":"ar","name":"Artist","images":[]}]},
         "albums":{"items":[{"id":"al","name":"Album","album_type":"single","release_date":"2024-05-01","artists":[{"id":"ar","name":"Artist"}]}]},
         "playlists":{"items":[null,{"id":"p","name":"Mix","owner":{"display_name":"Me"},"items":{"total":7}}]}}
        """))
        #expect(found.tracks.first?.albumId == "al")
        #expect(found.tracks.first?.artists == [SpotifyRef(id: "ar", name: "Artist")])
        #expect(found.albums.first?.year == "2024")
        #expect(found.playlists.map(\.id) == ["p"])
        #expect(found.playlists.first?.trackCount == 7)
    }

    @Test func albumTracksTakeTheAlbumsCover() throws {
        let album = SpotifyAlbum(id: "al", name: "Album", artworkURL: URL(string: "https://i.scdn.co/image/x"))
        let track = try #require(SpotifyAPIClient.parseTrack(try json(#"{"id":"t","name":"Song","artists":[]}"#), album: album))
        #expect(track.albumTitle == "Album")
        #expect(track.artworkURL == album.artworkURL)
    }

    @Test func coversAreAskedForAtTheSizeDrawn() throws {
        let cover = Artwork(url: try #require(URL(string: "https://i.scdn.co/image/ab67616d0000b273abc")))
        #expect(cover.url(pixels: 144).absoluteString == "https://i.scdn.co/image/ab67616d00001e02abc")
        #expect(cover.url(pixels: 720) == cover.url)
        #expect(Artwork(url: cover.url(pixels: 144)).url(pixels: 720) == cover.url)
        let other = Artwork(url: try #require(URL(string: "https://mosaic.scdn.co/640/abc")))
        #expect(other.url(pixels: 100) == other.url)
    }

    @Test func pagesSurviveOnDisk() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = SpotifyDisk(directory: folder)
        disk.save(SpotifyTrackPage(tracks: [track("1")]), "playlist-x")
        let page = await disk.load(SpotifyTrackPage.self, "playlist-x")
        #expect(page?.tracks.map(\.id) == ["1"])
        let missing = await disk.load(SpotifyTrackPage.self, "playlist-y")
        #expect(missing == nil)
    }
}
