import Foundation
import Testing
@testable import KodaCore

/// Títulos, artistas y duraciones como los dan Spotify y YouTube Music para las mismas canciones.
struct SpotifyMatcherTests {
    private func track(_ title: String, _ artist: String, album: String? = nil, _ seconds: Double) -> SpotifyTrack {
        SpotifyTrack(id: title, title: title, artistLine: artist, albumTitle: album, durationMs: seconds * 1000)
    }

    private func song(_ title: String, _ artist: String, album: String? = nil, _ seconds: Double?, isVideo: Bool = false) -> Song {
        Song(id: "\(title)|\(artist)|\(album ?? "")", title: title, artistLine: artist, album: album.map { AlbumRef(id: $0, title: $0) },
             duration: seconds, isVideo: isVideo)
    }

    @Test func sameTitleByAnotherArtistIsNotTheSong() {
        #expect(SpotifyMatcher.best([song("IDOL", "BTS", album: "Answer", 223)], for: track("Idol", "YOASOBI", album: "Idol", 213)) == nil)
        // Un sencillo de versiones se llama igual, dura igual y su álbum también.
        #expect(SpotifyMatcher.best([song("IDOL", "Trickle", album: "IDOL", 213)], for: track("Idol", "YOASOBI", album: "Idol - Single", 213)) == nil)
        #expect(SpotifyMatcher.best([song("Creep (Acoustic)", "The Macarons Project", 270)], for: track("Creep", "TLC", 268)) == nil)
    }

    @Test func otherVersionsAreNotTheSong() {
        let wanted = track("Blinding Lights", "The Weeknd", album: "After Hours", 200)
        for title in ["Blinding Lights (Live)", "Blinding Lights (Remix)", "Blinding Lights - Karaoke Version", "Blinding Lights (Sped Up)",
                      "Blinding Lights (Slowed + Reverb)", "Blinding Lights (Instrumental)", "Blinding Lights (En Vivo)", "Blinding Lights (French version)"] {
            #expect(SpotifyMatcher.best([song(title, "The Weeknd", 201)], for: wanted) == nil, "\(title)")
        }
        #expect(SpotifyMatcher.best([song("Style", "Taylor Swift", album: "1989", 231)], for: track("Style (Taylor's Version)", "Taylor Swift", 231)) == nil)
        #expect(SpotifyMatcher.best([song("Another Brick in the Wall, Pt. 1", "Pink Floyd", 193)], for: track("Another Brick in the Wall, Pt. 2", "Pink Floyd", 239)) == nil)
    }

    @Test func theSameRecordingWrittenAnotherWayIsTheSong() {
        #expect(SpotifyMatcher.best([song("Alone (Remastered 2000)", "Heart", 220)], for: track("Alone", "Heart", 219)) != nil)
        #expect(SpotifyMatcher.best([song("Get Lucky (feat. Pharrell Williams and Nile Rodgers)", "Daft Punk, Pharrell Williams & Nile Rodgers", 370)],
                                    for: track("Get Lucky", "Daft Punk", 369)) != nil)
        #expect(SpotifyMatcher.best([song("Zombie", "The Cranberries", 307)], for: track("Zombie - 2025 Remastered", "The Cranberries", 305)) != nil)
        #expect(SpotifyMatcher.best([song("Dynamite (Holiday Remix)", "BTS (방탄소년단)", 214)], for: track("Dynamite - Holiday Remix", "BTS", 213)) != nil)
        // El directo lo dice el título en un sitio y el álbum en el otro.
        #expect(SpotifyMatcher.best([song("About A Girl (Live)", "Nirvana", 218)],
                                    for: track("About a Girl", "Nirvana", album: "MTV Unplugged In New York", 218)) != nil)
    }

    @Test func theStudioSongWinsOverTheVideoAndTheLongEdit() {
        let wanted = track("Runaway", "AURORA", album: "All My Demons", 248)
        let found = SpotifyMatcher.best([song("Runaway", "AURORA", 249, isVideo: true), song("Runaway", "AURORA", 262),
                                         song("Runaway", "AURORA", album: "All My Demons", 249)], for: wanted)
        #expect(found?.album?.title == "All My Demons")
    }

    @Test func anArtistInAnotherAlphabetNeedsEverythingElseToAgree() {
        let wanted = track("Pretender", "Official髭男dism", album: "Traveler", 326)
        #expect(SpotifyMatcher.best([song("Pretender", "Otro", album: "Traveler", 326)], for: wanted) == nil)
        let native = track("Lemon", "米津玄師", album: "STRAY SHEEP", 255)
        #expect(SpotifyMatcher.best([song("Lemon", "Kenshi Yonezu", album: "STRAY SHEEP", 256)], for: native) != nil)
        #expect(SpotifyMatcher.best([song("Lemon", "Kenshi Yonezu", album: "Lemon", 256)], for: native) == nil)
    }
}
