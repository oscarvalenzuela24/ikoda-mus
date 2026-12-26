import Foundation

/// The rules of the device link, with no socket and no player: what this phone knows of the room,
/// what each server message asks of it, and what it should tell the room as its playback changes.
public nonisolated struct LinkState: Sendable {
    /// This phone's player, as the link sees it.
    public struct Local: Sendable, Equatable {
        public var track: LinkWire.Track?
        public var isPlaying: Bool
        public var positionMs: Int
        public var upcoming: [LinkWire.Track]
        public var shuffle: Bool
        public var repeatMode: String

        public init(track: LinkWire.Track? = nil, isPlaying: Bool = false, positionMs: Int = 0,
                    upcoming: [LinkWire.Track] = [], shuffle: Bool = false, repeatMode: String = "off") {
            self.track = track
            self.isPlaying = isPlaying
            self.positionMs = positionMs
            self.upcoming = upcoming
            self.shuffle = shuffle
            self.repeatMode = repeatMode
        }
    }

    public enum Effect: Sendable, Equatable {
        /// Another device started playing: stop here.
        case pause
        /// A control to run on this phone.
        case run(LinkWire.Action)
        /// Unlinked from the other side.
        case forget
    }

    public let deviceID: String
    public private(set) var room = LinkWire.Room()
    public private(set) var joined = false
    /// What was last looked at here, to tell what changed.
    private var seen: (local: Local, atMs: Int)?

    public init(deviceID: String) {
        self.deviceID = deviceID
    }

    public var isPlayer: Bool { !room.hostID.isEmpty && room.hostID == deviceID }
    public var others: [LinkWire.User] { room.users.filter { $0.id != deviceID } }

    /// The other device that holds the playback, while it can be reached.
    public var remotePlayer: LinkWire.User? {
        guard joined, !isPlayer else { return nil }
        return others.first { $0.id == room.hostID && $0.isConnected }
    }

    /// A play or pause just sent to the other device, shown before it answers.
    public mutating func assume(playing: Bool, nowMs: Int) {
        room.positionMs = room.position(atMs: nowMs)
        room.lastUpdateMs = nowMs
        room.isPlaying = playing
    }

    public mutating func disconnected() {
        joined = false
    }

    public mutating func receive(_ message: LinkWire.Incoming, local: Local, nowMs: Int) -> [Effect] {
        switch message {
        case .joined(var state):
            // The server's clock is not ours: it sends the position as of now.
            state.lastUpdateMs = nowMs
            room = state
            joined = true
            // Whatever is playing here is news to the room; `changes` sends it.
            seen = nil
            // Someone else started while we were away: two players would sound at once.
            if !isPlayer, !room.hostID.isEmpty, room.isPlaying, local.isPlaying { return [.pause] }
        case .userJoined(let user):
            room.users.removeAll { $0.id == user.id }
            room.users.append(user)
        case .userLeft(let id):
            room.users.removeAll { $0.id == id }
            if room.hostID == id {
                room.hostID = ""
                room.isPlaying = false
            }
        case .userOnline(let id, let online):
            if let i = room.users.firstIndex(where: { $0.id == id }) { room.users[i].isConnected = online }
        case .hostChanged(let id):
            room.hostID = id
            if !id.isEmpty, id != deviceID, local.isPlaying { return [.pause] }
        case .playback(let playback):
            apply(playback, nowMs: nowMs)
        case .remote(_, let action):
            if action.kind.hasPrefix("sync_") { return [] }
            // Taking over is for a device that isn't playing; everything else is for the player.
            if (action.kind == "take_over") != isPlayer { return [.run(action)] }
        case .kicked:
            return [.forget]
        case .paired, .error, .other:
            break
        }
        return []
    }

    /// What to tell the room, given this phone's player now. Call it about once a second.
    public mutating func changes(_ local: Local, nowMs: Int) -> [LinkWire.Outgoing] {
        guard joined else { return [] }
        let before = seen
        seen = (local, nowMs)
        guard let track = local.track, track.isPlayable else { return [] }
        let newTrack = before?.local.track?.id != track.id
        let started = local.isPlaying && before?.local.isPlaying != true

        // Not the player: only starting something here takes the room over.
        if !isPlayer {
            guard local.isPlaying, started || newTrack else { return [] }
            return takeOver(local, track: track, nowMs: nowMs)
        }

        var out: [LinkWire.Outgoing] = []
        if newTrack {
            out.append(send(LinkWire.Playback(.changeTrack, positionMs: local.positionMs, track: track,
                                          queue: local.upcoming, playing: local.isPlaying), nowMs: nowMs))
        } else if let before {
            if before.local.isPlaying != local.isPlaying {
                out.append(send(LinkWire.Playback(local.isPlaying ? .play : .pause, positionMs: local.positionMs), nowMs: nowMs))
            } else {
                let expected = before.local.positionMs + (local.isPlaying ? nowMs - before.atMs : 0)
                if abs(local.positionMs - expected) > 2500 {
                    out.append(send(LinkWire.Playback(.seek, positionMs: local.positionMs), nowMs: nowMs))
                }
            }
            if before.local.upcoming != local.upcoming {
                out.append(send(LinkWire.Playback(.syncQueue, queue: local.upcoming), nowMs: nowMs))
            }
        }
        let queueChanged = before.map {
            $0.local.upcoming != local.upcoming || $0.local.shuffle != local.shuffle || $0.local.repeatMode != local.repeatMode
        } ?? true
        if newTrack || queueChanged {
            out.append(.status(LinkWire.Status(items: [track] + local.upcoming, shuffle: local.shuffle,
                                           repeatMode: local.repeatMode)))
        }
        return out
    }

    private mutating func takeOver(_ local: Local, track: LinkWire.Track, nowMs: Int) -> [LinkWire.Outgoing] {
        room.hostID = deviceID
        let change = send(LinkWire.Playback(.changeTrack, positionMs: local.positionMs, track: track,
                                        queue: local.upcoming, playing: true), nowMs: nowMs)
        let status = LinkWire.Status(items: [track] + local.upcoming, shuffle: local.shuffle, repeatMode: local.repeatMode)
        return [change, .status(status)]
    }

    private mutating func send(_ playback: LinkWire.Playback, nowMs: Int) -> LinkWire.Outgoing {
        apply(playback, nowMs: nowMs)
        return .playback(playback)
    }

    /// One playback change folded into the room, as the server does.
    private mutating func apply(_ p: LinkWire.Playback, nowMs: Int) {
        switch p.kind {
        case .play, .pause:
            room.isPlaying = p.kind == .play
            room.positionMs = p.positionMs ?? 0
            room.lastUpdateMs = nowMs
        case .seek:
            room.positionMs = p.positionMs ?? 0
            room.lastUpdateMs = nowMs
        case .changeTrack:
            room.track = p.track
            room.positionMs = p.positionMs ?? 0
            room.isPlaying = p.playing ?? false
            room.lastUpdateMs = nowMs
            if let queue = p.queue { room.queue = queue }
        case .syncQueue:
            if let queue = p.queue { room.queue = queue }
        case .setVolume:
            break
        }
    }
}
