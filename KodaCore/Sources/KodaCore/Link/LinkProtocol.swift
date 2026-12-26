import Foundation

/// The wire format of Limusic's device link (github.com/SimoHypers/limusic,
/// `crates/listen-protocol`): JSON over a WebSocket, so a phone and a desktop can control each
/// other and carry on where the other left off.
public nonisolated enum LinkWire {
    public static let defaultServer = "wss://sync.limusic.app/ws"

    public struct Track: Codable, Equatable, Sendable {
        public var id: String
        public var title: String
        public var artist: String
        public var thumbnail: String?
        public var durationMs: Int

        enum CodingKeys: String, CodingKey {
            case id, title, artist, thumbnail
            case durationMs = "duration_ms"
        }

        public init(id: String, title: String, artist: String, thumbnail: String? = nil, durationMs: Int = 0) {
            self.id = id
            self.title = title
            self.artist = artist
            self.thumbnail = thumbnail
            self.durationMs = durationMs
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
            artist = try c.decodeIfPresent(String.self, forKey: .artist) ?? ""
            thumbnail = try c.decodeIfPresent(String.self, forKey: .thumbnail)
            durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs) ?? 0
        }

        public init(_ song: Song) {
            self.init(id: song.id, title: song.title, artist: song.artistLine,
                      thumbnail: song.artwork?.url.absoluteString, durationMs: Int((song.duration ?? 0) * 1000))
        }

        /// A YouTube video id. Anything else (a desktop's local file) can't be played here.
        public var isPlayable: Bool {
            id.utf8.count == 11 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }

        public var song: Song {
            Song(id: id, title: title, artistLine: artist,
                 duration: durationMs > 0 ? Double(durationMs) / 1000 : nil,
                 artwork: thumbnail.flatMap(URL.init(string:)).map { Artwork(url: $0) })
        }
    }

    public struct User: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public var isConnected: Bool

        enum CodingKeys: String, CodingKey {
            case id = "user_id"
            case name = "username"
            case isConnected = "is_connected"
        }
    }

    public struct Room: Codable, Equatable, Sendable {
        public var hostID = ""
        public var users: [User] = []
        public var track: Track?
        public var isPlaying = false
        public var positionMs = 0
        public var lastUpdateMs = 0
        public var queue: [Track] = []

        enum CodingKeys: String, CodingKey {
            case hostID = "host_id"
            case users
            case track = "current_track"
            case isPlaying = "is_playing"
            case positionMs = "position_ms"
            case lastUpdateMs = "last_update_ms"
            case queue
        }

        public init() {}

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hostID = try c.decodeIfPresent(String.self, forKey: .hostID) ?? ""
            users = try c.decodeIfPresent([User].self, forKey: .users) ?? []
            track = try c.decodeIfPresent(Track.self, forKey: .track)
            isPlaying = try c.decodeIfPresent(Bool.self, forKey: .isPlaying) ?? false
            positionMs = try c.decodeIfPresent(Int.self, forKey: .positionMs) ?? 0
            lastUpdateMs = try c.decodeIfPresent(Int.self, forKey: .lastUpdateMs) ?? 0
            queue = try c.decodeIfPresent([Track].self, forKey: .queue) ?? []
        }

        /// Where the song is now, from the last report.
        public func position(atMs now: Int) -> Int {
            let elapsed = isPlaying && lastUpdateMs > 0 ? max(0, now - lastUpdateMs) : 0
            return max(0, positionMs + elapsed)
        }
    }

    public struct Playback: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable {
            case play, pause, seek
            case changeTrack = "change_track"
            case syncQueue = "sync_queue"
            case setVolume = "set_volume"
        }

        public var kind: Kind
        public var positionMs: Int?
        public var track: Track?
        public var queue: [Track]?
        public var playing: Bool?

        enum CodingKeys: String, CodingKey {
            case kind, track, queue, playing
            case positionMs = "position_ms"
        }

        public init(_ kind: Kind, positionMs: Int? = nil, track: Track? = nil, queue: [Track]? = nil, playing: Bool? = nil) {
            self.kind = kind
            self.positionMs = positionMs
            self.track = track
            self.queue = queue
            self.playing = playing
        }
    }

    /// A control from one device to another. Unknown kinds (a newer version's) decode as nil.
    public struct Action: Codable, Equatable, Sendable {
        public var kind: String
        public var positionMs: Int?
        public var track: Track?
        public var tracks: [Track]?
        public var start: Int?
        public var shuffle: Bool?
        public var index: Int?
        public var id: String?
        public var from: Int?
        public var to: Int?
        public var on: Bool?
        public var mode: String?

        enum CodingKeys: String, CodingKey {
            case kind, track, tracks, start, shuffle, index, id, from, to, on, mode
            case positionMs = "position_ms"
        }

        public init(_ kind: String, positionMs: Int? = nil) {
            self.kind = kind
            self.positionMs = positionMs
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            kind = try c.decode(String.self, forKey: .kind)
            positionMs = try c.decodeIfPresent(Int.self, forKey: .positionMs)
            track = try c.decodeIfPresent(Track.self, forKey: .track)
            tracks = try c.decodeIfPresent([Track].self, forKey: .tracks)
            start = try c.decodeIfPresent(Int.self, forKey: .start)
            shuffle = try c.decodeIfPresent(Bool.self, forKey: .shuffle)
            index = try c.decodeIfPresent(Int.self, forKey: .index)
            id = try c.decodeIfPresent(String.self, forKey: .id)
            // `from` is a row for `move`, and a name (ignored here) for `play_next`.
            from = try? c.decodeIfPresent(Int.self, forKey: .from)
            to = try c.decodeIfPresent(Int.self, forKey: .to)
            on = try c.decodeIfPresent(Bool.self, forKey: .on)
            mode = try c.decodeIfPresent(String.self, forKey: .mode)
        }
    }

    /// The player's queue, for the other devices' player views.
    public struct Status: Codable, Equatable, Sendable {
        public var items: [Track]
        public var offset = 0
        public var current = 0
        public var shuffle: Bool
        public var repeatMode: String

        enum CodingKeys: String, CodingKey {
            case items, offset, current, shuffle
            case repeatMode = "repeat"
        }

        public init(items: [Track], shuffle: Bool, repeatMode: String) {
            self.items = items
            self.shuffle = shuffle
            self.repeatMode = repeatMode
        }
    }

    public enum Outgoing: Sendable, Equatable {
        case joinLink(secret: String, deviceID: String, name: String)
        case pairClaim(code: String)
        case playback(Playback)
        case remote(Action, to: String?)
        case status(Status)
        case leaveRoom
        case ping

        public var json: String {
            struct Join: Encodable { let secret: String; let device_id: String; let name: String }
            struct Claim: Encodable { let code: String }
            struct Remote: Encodable { let action: Action; let to: String? }
            struct Report: Encodable { let status: Status }
            struct Empty: Encodable {}
            switch self {
            case .joinLink(let secret, let deviceID, let name):
                return LinkWire.encoded("join_link", Join(secret: secret, device_id: deviceID, name: name))
            case .pairClaim(let code): return LinkWire.encoded("pair_claim", Claim(code: code))
            case .playback(let playback): return LinkWire.encoded("playback", playback)
            case .remote(let action, let to): return LinkWire.encoded("remote", Remote(action: action, to: to))
            case .status(let status): return LinkWire.encoded("link_status", Report(status: status))
            case .leaveRoom: return LinkWire.encoded("leave_room", Empty())
            case .ping: return LinkWire.encoded("ping", Empty())
            }
        }
    }

    public enum Incoming: Sendable, Equatable {
        case joined(Room)
        case paired(secret: String)
        case userJoined(User)
        case userLeft(String)
        case userOnline(String, Bool)
        case hostChanged(String)
        case playback(Playback)
        case remote(from: String, Action)
        case kicked
        case error(code: String, message: String)
        case other

        public init(json: String) throws {
            struct Raw: Decodable {
                let type: String
                let state: Room?
                let secret: String?
                let user: User?
                let user_id: String?
                let host_id: String?
                let code: String?
                let message: String?
                let from: String?
            }
            let data = Data(json.utf8)
            let decoder = JSONDecoder()
            let raw = try decoder.decode(Raw.self, from: data)
            switch raw.type {
            case "link_joined", "sync_state": self = raw.state.map(Incoming.joined) ?? .other
            case "paired": self = raw.secret.map(Incoming.paired) ?? .other
            case "user_joined": self = raw.user.map(Incoming.userJoined) ?? .other
            case "user_left": self = raw.user_id.map(Incoming.userLeft) ?? .other
            case "user_disconnected": self = raw.user_id.map { .userOnline($0, false) } ?? .other
            case "user_reconnected": self = raw.user_id.map { .userOnline($0, true) } ?? .other
            case "host_changed": self = raw.host_id.map(Incoming.hostChanged) ?? .other
            case "sync_playback": self = .playback(try decoder.decode(Playback.self, from: data))
            case "remote":
                // The desktop also shares history over `remote` (`sync_*`): not ours to run.
                struct Body: Decodable { let action: Action }
                let action = try decoder.decode(Body.self, from: data).action
                self = .remote(from: raw.from ?? "", action)
            case "kicked": self = .kicked
            case "error": self = .error(code: raw.code ?? "", message: raw.message ?? "")
            default: self = .other
            }
        }
    }
}

/// `{"type": …}` beside the body's own fields, which is how the server tags messages.
private nonisolated struct Tagged<Body: Encodable>: Encodable {
    let type: String
    let body: Body

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ string: String) { stringValue = string }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(type, forKey: Key("type"))
        try body.encode(to: encoder)
    }
}

extension LinkWire {
    fileprivate nonisolated static func encoded(_ type: String, _ body: some Encodable) -> String {
        (try? JSONEncoder().encode(Tagged(type: type, body: body))).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
