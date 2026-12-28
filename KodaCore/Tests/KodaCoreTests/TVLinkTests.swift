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

    @Test func theDJOnTheTV() throws {
        #expect(try TVWire.Incoming(line: Data(#"{"t":"dj_login","challenge":"abc"}"#.utf8)) == .djLogin(challenge: "abc"))
        #expect(try TVWire.Incoming(line: Data(#"{"t":"note","text":"Hola"}"#.utf8)) == .note("Hola"))
        guard case .state(let state) = try TVWire.Incoming(line: Data(#"{"t":"state","dj":true,"playing":true,"song":{"id":"sp:4uLU6hMCjMI75M1A2tKUQC","title":"T"}}"#.utf8)) else {
            Issue.record("not a state")
            return
        }
        #expect(state.dj)
        #expect(state.song?.song.id == "sp:4uLU6hMCjMI75M1A2tKUQC")
        let code = try object(.djCode("c", client: "id"))
        #expect(code["t"] as? String == "cmd")
        #expect(code["a"] as? String == "dj_code")
        #expect(code["client"] as? String == "id")
    }

    // MARK: - The library on the TV

    @MainActor @Test func whatChangedOnTheTVChangesHere() throws {
        let line = #"{"t":"lib_ops","last":9,"ops":[{"n":4,"op":"like","on":true,"song":{"id":"dQw4w9WgXcQ","title":"T","artist":"A","album":"B","ms":213000,"art":"https://i.ytimg.com/x.jpg","artistId":"UCa","albumId":"MPREb"}},{"n":5,"op":"save","on":true,"item":{"type":"playlists","id":"VLPL1","title":"Lista","sub":"","art":""}},{"n":6,"op":"later","on":true},{"n":7,"op":"list","on":true,"id":"7C1B3E5A-0D0C-4E83-9B0E-0F6A2D5C1B11","name":"De la tele"},{"n":8,"op":"in","on":true,"id":"7C1B3E5A-0D0C-4E83-9B0E-0F6A2D5C1B11","song":{"id":"dQw4w9WgXcQ","title":"T"}}]}"#
        guard case .libraryChanges(let changes, let last) = try TVWire.Incoming(line: Data(line.utf8)) else {
            Issue.record("not changes")
            return
        }
        #expect(last == 9)
        #expect(changes.count == 4)
        let library = Library(directory: nil)
        // Told twice, as after a connection cut before the answer, they leave the same library.
        for change in changes + changes { library.apply(change) }
        #expect(library.liked.map(\.id) == ["dQw4w9WgXcQ"])
        #expect(library.liked.first?.album?.id == "MPREb")
        #expect(library.playlists.map(\.id) == ["PL1"])
        #expect(library.userPlaylists.map(\.name) == ["De la tele"])
        #expect(library.userPlaylists.first?.songs.count == 1)
    }

    @MainActor @Test func theWholeLibraryGoesInLinesTheTVCanRead() throws {
        let library = Library(directory: nil)
        library.createPlaylist(named: "Larga", songs: (0..<700).map(song))
        library.createPlaylist(named: "Vacía")
        library.setLiked(song(1), true)
        library.toggleSave(PlaylistSummary(id: "PL1", title: "P"))
        library.recordPlay(song(2))
        let lines = TVLibrarySnapshot(library).lines(done: 3)
        let parts = try lines.map { try #require(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
        #expect(lines.allSatisfy { $0.count < 512 * 1024 && $0.filter { $0 == 0x0A }.count == 1 })
        #expect(parts.allSatisfy { $0["t"] as? String == "library" })
        #expect(parts.filter { $0["last"] as? Bool == true }.count == 1)
        #expect(parts.last?["ack"] as? Int == 3)
        let lists = parts.compactMap { ($0["lists"] as? [[String: Any]])?.first }
        #expect(lists.filter { $0["name"] as? String == "Larga" }.compactMap { ($0["songs"] as? [Any])?.count } == [300, 300, 100])
        #expect(lists.contains { $0["name"] as? String == "Vacía" })
        #expect(parts.compactMap { ($0["playlists"] as? [[String: Any]])?.first?["id"] as? String } == ["VLPL1"])
        #expect(parts.compactMap { ($0["heard"] as? [[String: Any]])?.first?["plays"] as? Int } == [1])
    }

    @MainActor @Test func aChangeHereReachesTheTV() async throws {
        let library = Library(directory: nil)
        var answers: [Int] = []
        let sync = TVLibrarySync(library: library) { answers.append($0.count) }
        library.setLiked(song(1), true)
        try await Task.sleep(for: .milliseconds(200))
        #expect(answers.isEmpty)
        sync.received([], last: 0)
        for _ in 0..<50 where answers.count < 1 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(answers == [2])
        library.toggleSave(ArtistSummary(id: "UCa", name: "A"))
        for _ in 0..<50 where answers.count < 2 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(answers == [2, 3])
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
