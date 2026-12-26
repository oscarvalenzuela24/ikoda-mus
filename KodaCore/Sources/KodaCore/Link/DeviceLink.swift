import Foundation
import Observation
#if canImport(Security)
import Security
#endif

/// This phone's side of Limusic's device link: the socket, the pairing, and the player behind
/// `LinkState`'s rules. It works while the app runs: iOS suspends a silent app, socket and all.
@MainActor
@Observable
public final class DeviceLink {
    public enum Status: Equatable {
        case off, connecting, connected
    }

    public private(set) var status = Status.off
    public private(set) var state = LinkState(deviceID: "")
    public private(set) var error: String?
    public private(set) var isPairing = false
    public private(set) var server = LinkWire.defaultServer

    private struct Config: Codable {
        var secret: String
        var server: String
        var deviceID: String
    }

    @ObservationIgnored private let player: Player
    @ObservationIgnored private let name: String
    @ObservationIgnored private var config: Config?
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var loop: Task<Void, Never>?

    public init(player: Player, name: String) {
        self.player = player
        self.name = name
        config = Self.load()
        if let config {
            server = config.server
            connect()
        }
    }

    public var isLinked: Bool { config != nil }

    private static func nowMs() -> Int { Int(Date().timeIntervalSince1970 * 1000) }

    // MARK: Pairing

    /// Trade the 6-letter code the desktop shows ("Link a phone") for the link's secret.
    public func pair(code: String, server: String) async {
        let code = code.trimmingCharacters(in: .whitespaces).uppercased()
        let typed = server.trimmingCharacters(in: .whitespaces)
        let server = typed.isEmpty ? LinkWire.defaultServer : typed
        guard !code.isEmpty, !isPairing else { return }
        guard let url = URL(string: server), url.scheme == "wss" || url.scheme == "ws" else {
            error = "La dirección del servidor no es válida."
            return
        }
        isPairing = true
        error = nil
        defer { isPairing = false }
        let socket = URLSession.shared.webSocketTask(with: url)
        socket.resume()
        let timeout = Task {
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { socket.cancel() }
        }
        defer {
            timeout.cancel()
            socket.cancel(with: .normalClosure, reason: nil)
        }
        do {
            try await socket.send(.string(LinkWire.Outgoing.pairClaim(code: code).json))
            guard case .string(let text) = try await socket.receive() else { throw URLError(.badServerResponse) }
            switch try LinkWire.Incoming(json: text) {
            case .paired(let secret):
                let made = Config(secret: secret, server: server, deviceID: UUID().uuidString.lowercased())
                config = made
                self.server = server
                Self.save(made)
                connect()
            case .error:
                error = "Código incorrecto o caducado."
            default:
                error = "El servidor no respondió como se esperaba."
            }
        } catch {
            self.error = "No se pudo llegar al servidor."
        }
    }

    public func unlink() {
        let socket = socket
        config = nil
        loop?.cancel()
        loop = nil
        self.socket = nil
        status = .off
        state = LinkState(deviceID: "")
        Self.delete()
        Task {
            try? await socket?.send(.string(LinkWire.Outgoing.leaveRoom.json))
            socket?.cancel(with: .normalClosure, reason: nil)
        }
    }

    // MARK: Connection

    /// Back on screen. A socket that slept can look alive and be dead, so it is made again unless
    /// this phone has been playing, which kept it awake.
    public func resume() {
        if status != .connected || !player.wantsToPlay { connect() }
    }

    /// Also on coming back to the screen: a socket left in the background is usually dead.
    public func connect() {
        guard let config, let url = URL(string: config.server) else { return }
        loop?.cancel()
        socket?.cancel()
        state = LinkState(deviceID: config.deviceID)
        status = .connecting
        error = nil
        loop = Task { await run(url: url, config: config) }
    }

    private func run(url: URL, config: Config) async {
        var attempt = 0
        while !Task.isCancelled {
            status = .connecting
            let socket = URLSession.shared.webSocketTask(with: url)
            self.socket = socket
            socket.resume()
            // Twice a second: tell the room what changed here. Every 25 s: keep the socket alive.
            let ticking = Task {
                var ticks = 0
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(500))
                    if Task.isCancelled { return }
                    ticks += 1
                    await publish(on: socket)
                    if ticks % 50 == 0 {
                        do {
                            try await socket.send(.string(LinkWire.Outgoing.ping.json))
                        } catch {
                            socket.cancel()
                        }
                    }
                }
            }
            do {
                try await socket.send(.string(LinkWire.Outgoing.joinLink(secret: config.secret, deviceID: config.deviceID, name: name).json))
                while !Task.isCancelled {
                    guard case .string(let text) = try await socket.receive() else { continue }
                    guard !Task.isCancelled, let message = try? LinkWire.Incoming(json: text) else { continue }
                    if case .error(let code, let reason) = message, ["bad_secret", "room_full", "server_full"].contains(code) {
                        ticking.cancel()
                        error = reason
                        status = .off
                        return
                    }
                    let effects = state.receive(message, local: local(), nowMs: Self.nowMs())
                    if state.joined {
                        status = .connected
                        attempt = 0
                    }
                    for effect in effects { apply(effect) }
                    // What the computer just asked for goes straight back to it.
                    if !effects.isEmpty { await publish(on: socket) }
                }
            } catch {
                // Dropped: try again below.
            }
            ticking.cancel()
            if Task.isCancelled { return }
            state.disconnected()
            status = .connecting
            attempt += 1
            try? await Task.sleep(for: .seconds(min(30, 1 << min(attempt, 5))))
        }
    }

    private func publish(on socket: URLSessionWebSocketTask) async {
        for message in state.changes(local(), nowMs: Self.nowMs()) {
            try? await socket.send(.string(message.json))
        }
    }

    private func send(_ message: LinkWire.Outgoing) {
        let socket = socket
        Task { try? await socket?.send(.string(message.json)) }
    }

    // MARK: The other device

    /// A control for the device that plays.
    public func control(_ action: LinkWire.Action) {
        // The button answers at once; the computer's next report confirms it.
        if action.kind == "play" || action.kind == "pause" {
            state.assume(playing: action.kind == "play", nowMs: Self.nowMs())
        }
        send(.remote(action, to: nil))
    }

    /// Ask another device to carry on with what is playing here.
    public func handOff(to deviceID: String) {
        send(.remote(LinkWire.Action("take_over"), to: deviceID))
    }

    /// Carry on here with what the other device plays, from where it is.
    public func continueHere() {
        let room = state.room
        guard let track = room.track, track.isPlayable else { return }
        let songs = ([track] + room.queue).filter(\.isPlayable).map(\.song)
        player.play(songs, from: Double(room.position(atMs: Self.nowMs())) / 1000)
    }

    // MARK: This phone's player

    private func local() -> LinkState.Local {
        LinkState.Local(
            track: player.current.map { LinkWire.Track($0) },
            isPlaying: player.wantsToPlay,
            positionMs: Int(player.position() * 1000),
            upcoming: player.upcoming.prefix(50).map { LinkWire.Track($0.song) },
            shuffle: player.isShuffled,
            repeatMode: player.repeatMode.rawValue)
    }

    private func apply(_ effect: LinkState.Effect) {
        switch effect {
        case .pause: player.pause(from: "another linked device starting")
        case .forget: unlink()
        case .run(let action): run(action)
        }
    }

    private func run(_ action: LinkWire.Action) {
        let songs = (action.tracks ?? []).filter(\.isPlayable).map(\.song)
        switch action.kind {
        case "play": if !player.wantsToPlay { player.resume() }
        case "pause": player.pause(from: "a linked device")
        case "next": player.next()
        case "previous": player.previous()
        case "seek": if let ms = action.positionMs { player.seek(to: Double(ms) / 1000) }
        case "play_track": if let track = action.track, track.isPlayable { player.startRadio(from: track.song) }
        case "play_tracks":
            if !songs.isEmpty {
                player.play(songs, startAt: min(max(0, action.start ?? 0), songs.count - 1), shuffled: action.shuffle ?? false)
            }
        case "play_index": if let item = row(action) { player.jump(to: item.id) }
        case "remove": if let item = row(action) { player.remove(item.id) }
        case "move":
            // Queue rows: 0 is the playing song, so upcoming starts at 1.
            if let from = action.from, let to = action.to, from > 0, to > 0, from <= player.upcoming.count {
                player.moveUpcoming(fromOffsets: [from - 1], toOffset: min(to > from ? to : to - 1, player.upcoming.count))
            }
        case "play_next": if !songs.isEmpty { player.playNext(songs) }
        case "add_to_queue": if !songs.isEmpty { player.addToQueue(songs) }
        case "set_shuffle": if let on = action.on { player.setShuffle(on) }
        case "set_repeat":
            for _ in 0..<2 where player.repeatMode.rawValue != action.mode { player.cycleRepeat() }
        case "set_autoplay": if let on = action.on { player.autoplay = on }
        case "take_over": continueHere()
        default: break
        }
    }

    /// The upcoming row a remote named, found by its song if the queue moved meanwhile.
    private func row(_ action: LinkWire.Action) -> QueueItem? {
        guard let index = action.index else { return nil }
        let upcoming = player.upcoming
        if index > 0, index <= upcoming.count, upcoming[index - 1].song.id == action.id { return upcoming[index - 1] }
        return upcoming.first { $0.song.id == action.id }
    }

    // MARK: The secret

    private static let service = "ivors.Koda.devicelink"
    /// For builds with no Keychain, as the Spotify tokens keep one.
    private static var fallbackFile: URL {
        URL.applicationSupportDirectory.appending(path: "device-link.json")
    }

    private static var query: [String: Any] {
        #if canImport(Security)
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: "link"]
        #else
        [:]
        #endif
    }

    private static func load() -> Config? {
        var data: Data?
        #if canImport(Security)
        var find = query
        find[kSecReturnData as String] = true
        var result: AnyObject?
        if SecItemCopyMatching(find as CFDictionary, &result) == errSecSuccess { data = result as? Data }
        #endif
        data = data ?? (try? Data(contentsOf: fallbackFile))
        return data.flatMap { try? JSONDecoder().decode(Config.self, from: $0) }
    }

    private static func save(_ config: Config) {
        guard let data = try? JSONEncoder().encode(config) else { return }
        #if canImport(Security)
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        if SecItemAdd(add as CFDictionary, nil) == errSecSuccess { return }
        #endif
        try? FileManager.default.createDirectory(at: fallbackFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fallbackFile, options: [.atomic])
    }

    private static func delete() {
        #if canImport(Security)
        SecItemDelete(query as CFDictionary)
        #endif
        try? FileManager.default.removeItem(at: fallbackFile)
    }
}
