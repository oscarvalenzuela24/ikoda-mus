import CryptoKit
import Foundation
import Testing
@testable import KodaCore

struct TVLinkTests {
    private func object(_ message: TVWire.Outgoing) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: message.line) as? [String: Any])
    }

    private func song(_ n: Int) -> Song {
        Song(id: "song" + String(1_000_000 + n), title: "Song \(n)", artistLine: "Artist", duration: 200)
    }

    /// Worked out with another implementation (Python's cryptography): the TV derives the same key.
    @Test func bothSidesAgreeOnTheSecretAndTheCode() throws {
        let mine = try P256.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 0x11, count: 32))
        let theirs = try #require(Data(base64Encoded: "BNZak5d8qj0bCBhS/1ennkZfFmBXcwS66tUF3TpIWJzzUBheiVNy32Ih6joTdVfkc/3bZ1XwW9UHw8Uz/OnJEoU="))
        let salt = Data(0..<32)
        let secret = try TVCrypto.secret(mine, theirs: theirs, salt: salt)
        #expect(secret.withUnsafeBytes { Data($0) }.base64EncodedString() == "iwVNbGxuod5lGXYAGS4+c70CjYX4/p3FmPzZ/HdHijM=")
        #expect(TVCrypto.mac(secret, "code:0427", salt: salt).base64EncodedString() == "34/zMM0EcS1+fO0oPHBbm0vydlQ6rPlO1/QJzFkuq9E=")
        #expect(TVCrypto.verify(TVCrypto.mac(secret, "tv", salt: salt), secret, "tv", salt: salt))
        #expect(!TVCrypto.verify(TVCrypto.mac(secret, "phone", salt: salt), secret, "tv", salt: salt))
    }

    @Test func messagesAreOneLineEach() throws {
        let songs = [Song(id: "dQw4w9WgXcQ", title: "Line\nbreak", artistLine: "A", duration: 200)]
        let message = TVWire.Outgoing.playSongs(songs.map(TVWire.Track.init), start: 0, ms: 60_000, shuffle: false)
        #expect(message.line.filter { $0 == 0x0A }.count == 1)
        #expect(message.line.last == 0x0A)
        let sent = try object(message)
        #expect(sent["t"] as? String == "cmd")
        #expect(sent["a"] as? String == "play_songs")
        #expect(sent["ms"] as? Int == 60_000)
        #expect((sent["songs"] as? [[String: Any]])?.first?["ms"] as? Int == 200_000)
        #expect(try object(.ping)["t"] as? String == "ping")
    }

    @Test func readsWhatTheTVSends() throws {
        let hello = try TVWire.Incoming(line: Data(#"{"t":"hello","v":1,"id":"tv","name":"Sala","nonce":"AAECAwQFBgcICQoLDA0ODw==","paired":true}"#.utf8))
        #expect(hello == .hello(id: "tv", name: "Sala", nonce: Data(0..<16), paired: true))
        let line = #"{"t":"state","song":{"id":"dQw4w9WgXcQ","title":"T","artist":"A","album":"","ms":213000,"art":"https://i.ytimg.com/x.jpg"},"playing":true,"loading":false,"pos":60546,"shuffle":false,"repeat":"one","live":false}"#
        guard case .state(let state) = try TVWire.Incoming(line: Data(line.utf8)) else {
            Issue.record("not a state")
            return
        }
        #expect(state.song?.song.duration == 213)
        #expect(state.repeatMode == "one")
        #expect(state.volume == nil)
        #expect(try TVWire.Incoming(line: Data(#"{"t":"later"}"#.utf8)) == .other)
    }

    @Test func aListTooLongKeepsTheSongAskedForAndWhatFollows() throws {
        let songs = (0..<900).map(song)
        let ordered = try #require(TVWire.window(songs, startAt: 700, shuffled: false))
        #expect(ordered.songs.count == TVWire.maxSongs)
        #expect(ordered.songs[ordered.start] == songs[700])
        #expect(ordered.songs.last == songs[899])
        let shuffled = try #require(TVWire.window(songs, startAt: 700, shuffled: true))
        #expect(shuffled.songs.count == TVWire.maxSongs)
        #expect(shuffled.songs[shuffled.start] == songs[700])
        #expect(Set(shuffled.songs.map(\.id)).count == TVWire.maxSongs)
    }

    @Test func songsTheTVCannotFindAreLeftOut() throws {
        var local = song(1)
        local.id = "local:1"
        let chosen = try #require(TVWire.window([song(0), local, song(2)], startAt: 1, shuffled: false))
        #expect(chosen.songs == [song(0), song(2)])
        #expect(chosen.start == 1)
        #expect(TVWire.window([local], startAt: 0, shuffled: false) == nil)
    }

    @MainActor private final class Elsewhere: ExternalQueue {
        var held: [Song] = []
        var startedAt: TimeInterval = 0
        var songIDs: [String] { held.map(\.id) }
        func play(_ songs: [Song], startAt index: Int, from seconds: TimeInterval, shuffled: Bool) { held = songs; startedAt = seconds }
        func playNext(_ songs: [Song]) { held.insert(contentsOf: songs, at: min(1, held.count)) }
        func add(_ songs: [Song]) { held += songs }
    }

    @MainActor @Test func songsGoToTheTVWhileItIsChosen() {
        let player = Player(music: YouTubeMusic(defaultsSuite: "koda.tvlinktests"))
        let tv = Elsewhere()
        player.externalQueue = tv
        player.play([song(1), song(2)], from: 30)
        player.addToQueue([song(3)])
        player.playNext([song(4)])
        #expect(tv.songIDs == [song(1), song(4), song(2), song(3)].map(\.id))
        #expect(player.activeSongIDs == tv.songIDs)
        #expect(tv.startedAt == 30)
        #expect(player.current == nil)
        #expect(!player.wantsToPlay)
    }
}
