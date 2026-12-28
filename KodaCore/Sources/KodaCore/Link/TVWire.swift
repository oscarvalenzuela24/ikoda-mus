import CryptoKit
import Foundation

/// What the phone and mus on the TV (mus-tv, `link/TvLink.kt`) say to each other: one JSON object
/// per line over TCP. The field names are the contract.
public nonisolated enum TVWire {
    public static let service = "_mustv._tcp"
    static let version = 1
    /// The TV takes no more songs than this in one message.
    static let maxSongs = 500

    struct Track: Codable, Equatable, Sendable {
        var id: String
        var title = ""
        var artist = ""
        var album = ""
        var ms = 0
        var art = ""

        init(_ song: Song) {
            id = song.id
            title = song.title
            artist = song.artistLine
            album = song.album?.title ?? ""
            ms = Int((song.duration ?? 0) * 1000)
            // Big enough for the cover on a 1080p TV, and no more: a Fire TV Stick decodes it.
            art = song.artwork?.url(pixels: 800).absoluteString ?? ""
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
            artist = try c.decodeIfPresent(String.self, forKey: .artist) ?? ""
            album = try c.decodeIfPresent(String.self, forKey: .album) ?? ""
            ms = try c.decodeIfPresent(Int.self, forKey: .ms) ?? 0
            art = try c.decodeIfPresent(String.self, forKey: .art) ?? ""
        }

        /// The TV names an album but not its page, so the song carries none: a link to nowhere is worse.
        var song: Song {
            Song(id: id, title: title, artistLine: artist, duration: ms > 0 ? Double(ms) / 1000 : nil,
                 artwork: URL(string: art).flatMap { $0.scheme == "https" ? Artwork(url: $0) : nil })
        }
    }

    struct State: Decodable, Equatable, Sendable {
        var song: Track?
        var playing = false
        var loading = false
        /// Spotify's DJ is what plays; its songs have Spotify ids (`sp:…`).
        var dj = false
        var pos = 0
        var shuffle = false
        var repeatMode = "off"
        /// 0 to 1; nil when the TV's volume can't be set (a fixed HDMI output).
        var volume: Double?

        private enum CodingKeys: String, CodingKey {
            case song, playing, loading, dj, pos, shuffle, volume
            case repeatMode = "repeat"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            song = try c.decodeIfPresent(Track.self, forKey: .song)
            playing = try c.decodeIfPresent(Bool.self, forKey: .playing) ?? false
            loading = try c.decodeIfPresent(Bool.self, forKey: .loading) ?? false
            dj = try c.decodeIfPresent(Bool.self, forKey: .dj) ?? false
            pos = try c.decodeIfPresent(Int.self, forKey: .pos) ?? 0
            shuffle = try c.decodeIfPresent(Bool.self, forKey: .shuffle) ?? false
            repeatMode = try c.decodeIfPresent(String.self, forKey: .repeatMode) ?? "off"
            volume = try c.decodeIfPresent(Double.self, forKey: .volume)
        }
    }

    enum Incoming: Equatable, Sendable {
        case hello(id: String, name: String, nonce: Data, paired: Bool)
        case pair(publicKey: Data)
        case ready(mac: Data)
        case error(String)
        case state(State)
        case queue([Track])
        /// What was changed in the TV's library, oldest first, up to its change number `last`.
        case libraryChanges([TVLibraryChange], last: Int)
        /// The DJ was asked for and the TV has no Spotify: authorize it against this PKCE challenge.
        case djLogin(challenge: String)
        /// Something for the listener to read.
        case note(String)
        case other

        init(line: Data) throws {
            struct Head: Decodable {
                var t: String
                var id: String?
                var name: String?
                var nonce: Data?
                var paired: Bool?
                var pub: Data?
                var mac: Data?
                var code: String?
                var items: [Track]?
                var ops: [TVLibraryChange.JSONFields]?
                var last: Int?
                var challenge: String?
                var text: String?
            }
            let decoder = JSONDecoder()
            let head = try decoder.decode(Head.self, from: line)
            switch head.t {
            case "hello": self = .hello(id: head.id ?? "", name: head.name ?? "", nonce: head.nonce ?? Data(), paired: head.paired ?? false)
            case "pair": self = .pair(publicKey: head.pub ?? Data())
            case "ready": self = .ready(mac: head.mac ?? Data())
            case "error": self = .error(head.code ?? "")
            case "state": self = .state(try decoder.decode(State.self, from: line))
            case "queue": self = .queue(head.items ?? [])
            case "lib_ops": self = .libraryChanges((head.ops ?? []).compactMap(TVLibraryChange.init), last: head.last ?? 0)
            case "dj_login": self = .djLogin(challenge: head.challenge ?? "")
            case "note": self = .note(head.text ?? "")
            default: self = .other
            }
        }
    }

    enum Outgoing: Sendable {
        case hello(id: String, name: String, nonce: Data)
        case auth(mac: Data)
        case pair(publicKey: Data)
        case code(mac: Data)
        case ping
        case play, pause, next, previous, clear
        case seek(ms: Int)
        case shuffle(Bool)
        case repeatMode(String)
        case volume(Double)
        case playSongs([Track], start: Int, ms: Int, shuffle: Bool)
        case playNext([Track])
        case add([Track])
        case jump(Int, id: String)
        case remove(Int, id: String)
        case move(Int, id: String, to: Int)
        case dj
        /// Spotify's answer to the TV's challenge; worth nothing without the TV's half.
        case djCode(String, client: String)

        /// The message and its line end, ready for the socket.
        var line: Data {
            var o: [String: Any]
            switch self {
            case .hello(let id, let name, let nonce):
                o = ["t": "hello", "v": TVWire.version, "id": id, "name": name, "nonce": nonce.base64EncodedString()]
            case .auth(let mac): o = ["t": "auth", "mac": mac.base64EncodedString()]
            case .pair(let key): o = ["t": "pair", "pub": key.base64EncodedString()]
            case .code(let mac): o = ["t": "code", "mac": mac.base64EncodedString()]
            case .ping: o = ["t": "ping"]
            case .play: o = ["a": "play"]
            case .pause: o = ["a": "pause"]
            case .next: o = ["a": "next"]
            case .previous: o = ["a": "previous"]
            case .clear: o = ["a": "clear"]
            case .seek(let ms): o = ["a": "seek", "ms": ms]
            case .shuffle(let on): o = ["a": "shuffle", "on": on]
            case .repeatMode(let mode): o = ["a": "repeat", "mode": mode]
            case .volume(let level): o = ["a": "volume", "level": level]
            case .playSongs(let songs, let start, let ms, let shuffle):
                o = ["a": "play_songs", "songs": songs.map(\.object), "start": start, "ms": ms, "shuffle": shuffle]
            case .playNext(let songs): o = ["a": "play_next", "songs": songs.map(\.object)]
            case .add(let songs): o = ["a": "add", "songs": songs.map(\.object)]
            case .jump(let i, let id): o = ["a": "jump", "i": i, "id": id]
            case .remove(let i, let id): o = ["a": "remove", "i": i, "id": id]
            case .dj: o = ["a": "dj"]
            case .djCode(let code, let client): o = ["a": "dj_code", "code": code, "client": client]
            case .move(let i, let id, let to): o = ["a": "move", "i": i, "id": id, "to": to]
            }
            if o["t"] == nil { o["t"] = "cmd" }
            return TVWire.encoded(o)
        }
    }

    /// One message and its line end.
    static func encoded(_ object: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
        data.append(0x0A)
        return data
    }

    /// The songs the TV can play (it finds them by their YouTube id), at most what one message
    /// holds, with the one to start on. Shuffled, a long list is thinned at random rather than cut
    /// at the end, so every song has its chance.
    static func window(_ songs: [Song], startAt index: Int, shuffled: Bool) -> (songs: [Song], start: Int)? {
        guard songs.indices.contains(index) else { return nil }
        let first = songs[index]
        guard isPlayable(first) else {
            guard let next = songs[index...].firstIndex(where: isPlayable) else { return nil }
            return window(songs, startAt: next, shuffled: shuffled)
        }
        var before = songs[..<index].filter(isPlayable)
        var after = songs[(index + 1)...].filter(isPlayable)
        let room = maxSongs - 1
        if before.count + after.count > room {
            if shuffled {
                return ([first] + (before + after).shuffled().prefix(room), 0)
            }
            after = Array(after.prefix(room))
            before = Array(before.suffix(room - after.count))
        }
        return (before + [first] + after, before.count)
    }

    static func isPlayable(_ song: Song) -> Bool {
        song.id.utf8.count == 11 && song.id.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45 || byte == 95
        }
    }
}

private extension TVWire.Track {
    nonisolated var object: [String: Any] {
        ["id": id, "title": title, "artist": artist, "album": album, "ms": ms, "art": art]
    }
}

/// How the phone and the TV prove who they are. The first time, a key agreed over P-256 and the
/// four digits on the TV's screen; afterwards, each shows it holds that key over both sides' nonces.
nonisolated enum TVCrypto {
    static func secret(_ mine: P256.KeyAgreement.PrivateKey, theirs: Data, salt: Data) throws -> SymmetricKey {
        let key = try P256.KeyAgreement.PublicKey(x963Representation: theirs)
        return try mine.sharedSecretFromKeyAgreement(with: key)
            .hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: Data("mus-tv-link".utf8), outputByteCount: 32)
    }

    static func mac(_ secret: SymmetricKey, _ label: String, salt: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(label.utf8) + salt, using: secret))
    }

    static func verify(_ mac: Data, _ secret: SymmetricKey, _ label: String, salt: Data) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: Data(label.utf8) + salt, using: secret)
    }
}
