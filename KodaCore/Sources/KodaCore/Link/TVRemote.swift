import CryptoKit
import Foundation
import Network
import Observation
#if canImport(Security)
import Security
#endif

/// mus on the TV, over the home Wi‑Fi: finds it (Bonjour), pairs with it once, and then holds one
/// connection down which the TV pushes what it plays and the phone sends what to do. Nothing polls.
@MainActor
@Observable
public final class TVRemote {
    public struct Television: Identifiable, Equatable, Sendable {
        public var id: String
        public var name: String
        public var isPaired: Bool
        /// It answers on this network right now.
        public var isNearby: Bool
    }

    public enum Status: Equatable, Sendable {
        case off
        case connecting(String)
        /// The TV shows four digits; `wrong` after a mistake.
        case needsCode(String, wrong: Bool)
        case connected(String)
        /// The connection dropped and is being made again.
        case reconnecting(String)

        public var television: String? {
            switch self {
            case .off: nil
            case .connecting(let id), .needsCode(let id, _), .connected(let id), .reconnecting(let id): id
            }
        }

        public var isWrongCode: Bool {
            if case .needsCode(_, wrong: true) = self { return true }
            return false
        }
    }

    public private(set) var televisions: [Television] = []
    public private(set) var status: Status = .off
    /// Digits were sent and the TV hasn't answered yet.
    public private(set) var isCheckingCode = false
    /// Why the last try ended, or what stops the search, for the page.
    public private(set) var message: String?

    // What the TV plays.
    public private(set) var song: Song?
    public private(set) var queue: [QueueItem] = []
    public private(set) var isPlaying = false
    public private(set) var isLoading = false
    /// Spotify's DJ is what plays there: it picks the songs, and its queue can't be changed.
    public private(set) var isDJ = false
    public private(set) var isShuffled = false
    public private(set) var repeatMode: RepeatMode = .off
    /// 0 to 1; nil while the TV's volume can't be set.
    public private(set) var volume: Double?
    @ObservationIgnored private var anchor = (position: TimeInterval(0), date: Date())

    /// The first word of what the TV plays after a connection the listener asked for.
    @ObservationIgnored public var onConnected: (() -> Void)?
    /// Something above changed.
    @ObservationIgnored public var onChange: (() -> Void)?
    /// The TV needs a Spotify session for the DJ: its challenge.
    @ObservationIgnored public var onDJLogin: ((String) -> Void)?
    /// The connection is over: asked for, or given up on.
    @ObservationIgnored public var onDisconnected: (() -> Void)?

    public var isConnected: Bool {
        switch status {
        case .connected, .reconnecting: true
        default: false
        }
    }
    public var deviceName: String { status.television.flatMap { id in televisions.first { $0.id == id }?.name } ?? "Fire TV" }

    private struct Paired: Codable {
        var id: String
        /// The Bonjour name, enough to reach it again with no search.
        var name: String
        var secret: Data
    }

    private struct Config: Codable {
        var phoneID = UUID().uuidString
        var televisions: [Paired] = []
    }

    /// The library the TV gets a copy of; its own changes are made here.
    @ObservationIgnored public var library: Library? {
        didSet {
            librarySync = library.map { library in
                TVLibrarySync(library: library) { [weak self] lines in
                    guard let self, self.isAuthenticated else { return }
                    for line in lines { self.connection?.send(content: line, completion: .idempotent) }
                }
            }
        }
    }
    @ObservationIgnored private var librarySync: TVLibrarySync?

    private let name: String
    @ObservationIgnored private var config: Config
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var nearby: [String: String] = [:]
    @ObservationIgnored private var searchers = 0

    @ObservationIgnored private var connection: NWConnection?
    /// Tells a callback of an old connection from the current one's.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var buffer = Data()
    @ObservationIgnored private var nonce = Data()
    @ObservationIgnored private var salt = Data()
    @ObservationIgnored private var pairingKey: P256.KeyAgreement.PrivateKey?
    @ObservationIgnored private var secret: SymmetricKey?
    @ObservationIgnored private var isAuthenticated = false
    /// A try the listener didn't ask for (at launch) never puts a code on the TV.
    @ObservationIgnored private var isQuiet = false
    @ObservationIgnored private var hasReported = false
    @ObservationIgnored private var retries = 0
    @ObservationIgnored private var lastHeard = Date()
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var volumeSentAt = Date.distantPast
    @ObservationIgnored private var volumeSend: Task<Void, Never>?
    /// Songs sent from here, whole: the TV gives back only their names, not their album's page.
    @ObservationIgnored private var known: [String: Song] = [:]

    private static let retryDelays: [Double] = [0.3, 1, 2, 4, 8, 8, 8]

    public init(name: String) {
        self.name = name
        config = Self.load() ?? Config()
        rebuild()
    }

    // MARK: - Finding TVs

    /// Look for TVs while a page that lists them is open. The first time, iOS asks for the local network.
    public func startSearching() {
        searchers += 1
        guard browser == nil else { return }
        message = nil
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: TVWire.service, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap { result -> (String, String)? in
                guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                var id = name
                if case .bonjour(let record) = result.metadata, let value = record["id"], !value.isEmpty { id = value }
                return (id, name)
            }
            MainActor.assumeIsolated {
                self?.nearby = Dictionary(found, uniquingKeysWith: { first, _ in first })
                self?.rebuild()
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .waiting, .failed:
                    self?.message = "mus no puede buscar en tu red. Permite «Red local» para mus en Ajustes › Privacidad y seguridad."
                case .ready:
                    self?.message = nil
                default: break
                }
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    public func stopSearching() {
        searchers = max(0, searchers - 1)
        guard searchers == 0 else { return }
        browser?.cancel()
        browser = nil
    }

    private func rebuild() {
        var list = config.televisions.map {
            Television(id: $0.id, name: nearby[$0.id] ?? $0.name, isPaired: true, isNearby: nearby[$0.id] != nil)
        }
        let paired = Set(list.map(\.id))
        list += nearby.filter { !paired.contains($0.key) }
            .map { Television(id: $0.key, name: $0.value, isPaired: false, isNearby: true) }
            .sorted { $0.name < $1.name }
        if list != televisions { televisions = list }
    }

    // MARK: - Connecting

    public func connect(_ id: String) { begin(id, quiet: false) }

    /// Back to the TV that was in use when mus was last open; nothing is said if it is off.
    public func reconnectQuietly(_ id: String) {
        guard status == .off, config.televisions.contains(where: { $0.id == id }) else { return }
        begin(id, quiet: true)
    }

    private func begin(_ id: String, quiet: Bool) {
        close()
        clear()
        message = nil
        isQuiet = quiet
        hasReported = false
        retries = 0
        status = .connecting(id)
        open(id)
    }

    /// Leave the TV; it goes on as it is.
    public func disconnect() {
        guard status != .off else { return }
        end(nil)
    }

    public func forget(_ id: String) {
        config.televisions.removeAll { $0.id == id }
        Self.save(config)
        if status.television == id { end(nil) }
        rebuild()
    }

    /// The four digits on the TV.
    public func submit(code: String) {
        guard case .needsCode(let id, _) = status, let secret else { return }
        send(.code(mac: TVCrypto.mac(secret, "code:" + code, salt: salt)))
        status = .needsCode(id, wrong: false)
        isCheckingCode = true
    }

    /// Back on screen: a socket left in the background may be dead with nobody having said so.
    public func resume() {
        switch status {
        case .reconnecting(let id):
            retries = 0
            retry?.cancel()
            open(id)
        case .connected(let id):
            send(.ping)
            let asked = Date()
            let token = generation
            Task {
                try? await Task.sleep(for: .seconds(3))
                guard token == generation, status == .connected(id), lastHeard < asked else { return }
                lost()
            }
        default: break
        }
    }

    private func open(_ id: String) {
        close()
        generation += 1
        let token = generation
        guard let service = nearby[id] ?? config.televisions.first(where: { $0.id == id })?.name else {
            end("Esa tele ya no está en la red.")
            return
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 6
        let made = NWConnection(to: .service(name: service, type: TVWire.service, domain: "local.", interface: nil),
                                using: NWParameters(tls: nil, tcp: tcp))
        made.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, token == self.generation else { return }
                switch state {
                case .ready: self.greet()
                case .failed: self.lost()
                default: break
                }
            }
        }
        connection = made
        lastHeard = Date()
        made.start(queue: .main)
        receive(made, token: token)
        timer = Task { [weak self] in
            // The TV or the way to it can go with no word: seven seconds to be let in, then a
            // ping every fifteen, whose answer has to come.
            try? await Task.sleep(for: .seconds(7))
            guard !Task.isCancelled, let self, token == self.generation else { return }
            if self.salt.isEmpty { return self.lost() }
            while !Task.isCancelled, token == self.generation {
                // Never while pairing: there the TV reads whatever comes as a try at the code.
                if self.isAuthenticated { self.send(.ping) }
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, token == self.generation else { return }
                if self.isAuthenticated, Date().timeIntervalSince(self.lastHeard) > 35 { return self.lost() }
            }
        }
    }

    private func receive(_ from: NWConnection, token: Int) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, token == self.generation else { return }
                if let data, !data.isEmpty { self.heard(data, token: token) }
                guard token == self.generation else { return }
                if isComplete || error != nil { self.lost() } else { self.receive(from, token: token) }
            }
        }
    }

    private func heard(_ data: Data, token: Int) {
        lastHeard = Date()
        buffer.append(data)
        while token == generation, let end = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[buffer.startIndex..<end])
            buffer = Data(buffer[buffer.index(after: end)...])
            if let message = try? TVWire.Incoming(line: line) { handle(message) }
        }
        if buffer.count > 2_000_000 { lost() }
    }

    private func greet() {
        nonce = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
        send(.hello(id: config.phoneID, name: name, nonce: nonce))
    }

    private func handle(_ message: TVWire.Incoming) {
        guard let id = status.television else { return }
        switch message {
        case .hello(_, _, let theirs, let paired):
            guard theirs.count == 16 else { return end("Esa tele usa otra versión de mus.") }
            salt = nonce + theirs
            if paired, let held = config.televisions.first(where: { $0.id == id }) {
                let key = SymmetricKey(data: held.secret)
                secret = key
                send(.auth(mac: TVCrypto.mac(key, "phone", salt: salt)))
            } else {
                pair()
            }
        case .pair(let publicKey):
            guard let pairingKey, let key = try? TVCrypto.secret(pairingKey, theirs: publicKey, salt: salt) else {
                return end("No se pudo emparejar con la tele.")
            }
            secret = key
            status = .needsCode(id, wrong: false)
        case .ready(let mac):
            // The TV proves itself too: another device under its name doesn't get the queue.
            guard let secret, TVCrypto.verify(mac, secret, "tv", salt: salt) else {
                return end("Esa tele no es la que emparejaste. Olvídala y vuelve a emparejarla.")
            }
            isAuthenticated = true
            isCheckingCode = false
            retries = 0
            let service = nearby[id] ?? televisions.first { $0.id == id }?.name ?? id
            config.televisions.removeAll { $0.id == id }
            config.televisions.insert(Paired(id: id, name: service, secret: secret.withUnsafeBytes { Data($0) }), at: 0)
            Self.save(config)
            rebuild()
            status = .connected(id)
        case .error(let code):
            switch code {
            case "code":
                status = .needsCode(id, wrong: true)
                isCheckingCode = false
            case "secret":
                // Forgotten on the TV, or mus was reinstalled there: pair again, on a new greeting.
                config.televisions.removeAll { $0.id == id }
                Self.save(config)
                guard !isQuiet, hasReported == false, nearby[id] != nil else { return end("La tele ha olvidado este iPhone. Vuelve a emparejarla.") }
                rebuild()
                status = .connecting(id)
                open(id)
            case "tries": end("Demasiados intentos. Elige la tele otra vez para ver un código nuevo.")
            case "busy": end("La tele se está emparejando con otro teléfono.")
            default: end("La tele rechazó la conexión.")
            }
        case .state(let state):
            guard isAuthenticated else { return }
            apply(state)
            if !hasReported {
                hasReported = true
                onConnected?()
            }
            onChange?()
        case .queue(let items):
            guard isAuthenticated else { return }
            setQueue(items.map(song(of:)))
            onChange?()
        case .libraryChanges(let changes, let last):
            guard isAuthenticated else { return }
            librarySync?.received(changes, last: last)
        case .djLogin(let challenge):
            guard isAuthenticated, !challenge.isEmpty else { return }
            onDJLogin?(challenge)
        case .note(let text):
            guard isAuthenticated, !text.isEmpty else { return }
            self.message = text
        case .other: break
        }
    }

    private func pair() {
        guard !isQuiet, !hasReported else { return end(isQuiet ? nil : "La tele ha olvidado este iPhone. Vuelve a emparejarla.") }
        let key = P256.KeyAgreement.PrivateKey()
        pairingKey = key
        send(.pair(publicKey: key.publicKey.x963Representation))
    }

    private func lost() {
        guard let id = status.television else { return }
        close()
        // Only a connection that had worked is worth making again by itself.
        guard hasReported, retries < Self.retryDelays.count else {
            return end(hasReported ? "Se perdió la conexión con la tele." : "La tele no responde. Abre mus en ella y comprueba que está en la misma Wi‑Fi.")
        }
        status = .reconnecting(id)
        let delay = Self.retryDelays[retries]
        retries += 1
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.status == .reconnecting(id) else { return }
            self.open(id)
        }
    }

    private func close() {
        generation += 1
        librarySync?.stop()
        timer?.cancel()
        retry?.cancel()
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        buffer = Data()
        salt = Data()
        secret = nil
        pairingKey = nil
        isAuthenticated = false
        isCheckingCode = false
    }

    private func end(_ why: String?) {
        close()
        status = .off
        message = isQuiet && !hasReported ? nil : why
        clear()
        onDisconnected?()
    }

    private func clear() {
        song = nil
        queue = []
        isPlaying = false
        isLoading = false
        isDJ = false
        volume = nil
        anchor = (0, Date())
    }

    private func send(_ message: TVWire.Outgoing) {
        connection?.send(content: message.line, completion: .idempotent)
    }

    // MARK: - What it plays

    /// The playhead at `date`, run forward from the TV's last word.
    public func position(at date: Date = Date()) -> TimeInterval {
        let value = anchor.position + (isPlaying && !isLoading ? max(0, date.timeIntervalSince(anchor.date)) : 0)
        guard let duration = song?.duration, duration > 0 else { return value }
        return min(value, duration)
    }

    private func apply(_ state: TVWire.State) {
        let next = state.song.map(song(of:))
        if song != next { song = next }
        if isPlaying != state.playing { isPlaying = state.playing }
        if isLoading != state.loading { isLoading = state.loading }
        if isDJ != state.dj { isDJ = state.dj }
        if isShuffled != state.shuffle { isShuffled = state.shuffle }
        let mode = RepeatMode(rawValue: state.repeatMode) ?? .off
        if repeatMode != mode { repeatMode = mode }
        // While the listener drags, the TV's echo of an older level would pull the bar back.
        if Date().timeIntervalSince(volumeSentAt) > 1, volume != state.volume { volume = state.volume }
        anchor = (Double(state.pos) / 1000, Date())
    }

    private func song(of track: TVWire.Track) -> Song {
        guard var song = known[track.id] else { return track.song }
        if track.ms > 0 { song.duration = Double(track.ms) / 1000 }
        return song
    }

    /// Rows keep their identity from one list to the next, so a list redrawn moves only what moved.
    private func setQueue(_ songs: [Song]) {
        var held = Dictionary(grouping: queue, by: \.song.id)
        let next = songs.map { song -> QueueItem in
            guard var same = held[song.id], !same.isEmpty else { return QueueItem(song: song) }
            let item = same.removeFirst()
            held[song.id] = same
            return item
        }
        if next != queue { queue = next }
    }

    private func remember(_ songs: [Song]) {
        if known.count > 3000 { known = [:] }
        for song in songs { known[song.id] = song }
    }

    // MARK: - Controls. Each shows at once; the TV's answer puts right what it didn't do.

    public func setPlaying(_ on: Bool) {
        anchor = (position(), Date())
        isPlaying = on
        send(on ? .play : .pause)
        onChange?()
    }

    /// Spotify's DJ, on the TV with the TV's own session. Without one it answers with `onDJLogin`.
    public func startDJ() {
        message = nil
        send(.dj)
    }

    public func sendDJCode(_ code: String, clientId: String) { send(.djCode(code, client: clientId)) }

    /// Why the DJ couldn't start, where the page shows such things.
    public func say(_ text: String?) { message = text }

    public func next() { send(.next) }
    public func previous() { send(.previous) }

    public func seek(to seconds: TimeInterval) {
        anchor = (max(0, seconds), Date())
        send(.seek(ms: Int(max(0, seconds) * 1000)))
        onChange?()
    }

    public func setShuffle(_ on: Bool) {
        isShuffled = on
        send(.shuffle(on))
        onChange?()
    }

    public func setRepeat(_ mode: RepeatMode) {
        repeatMode = mode
        send(.repeatMode(mode.rawValue))
        onChange?()
    }

    /// At most ten levels a second while dragging, and always the last one.
    public func setVolume(_ level: Double) {
        let level = min(1, max(0, level))
        volume = level
        let wait = 0.1 - Date().timeIntervalSince(volumeSentAt)
        volumeSentAt = Date()
        volumeSend?.cancel()
        if wait <= 0 { return send(.volume(level)) }
        volumeSend = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.send(.volume(level))
        }
    }

    /// False when none of `songs` can play on the TV.
    @discardableResult
    public func play(_ songs: [Song], startAt index: Int = 0, from seconds: TimeInterval = 0, shuffled: Bool = false) -> Bool {
        guard let chosen = TVWire.window(songs, startAt: index, shuffled: shuffled) else { return false }
        remember(chosen.songs)
        song = chosen.songs[chosen.start]
        setQueue(Array(chosen.songs.dropFirst(chosen.start + 1)))
        isPlaying = true
        isLoading = true
        anchor = (max(0, seconds), Date())
        send(.playSongs(chosen.songs.map(TVWire.Track.init), start: chosen.start, ms: Int(max(0, seconds) * 1000), shuffle: shuffled))
        onChange?()
        return true
    }

    public func playNext(_ songs: [Song]) {
        let songs = Array(songs.filter(TVWire.isPlayable).prefix(TVWire.maxSongs))
        guard !songs.isEmpty else { return }
        remember(songs)
        send(.playNext(songs.map(TVWire.Track.init)))
    }

    public func add(_ songs: [Song]) {
        let songs = Array(songs.filter(TVWire.isPlayable).prefix(TVWire.maxSongs))
        guard !songs.isEmpty else { return }
        remember(songs)
        setQueue(queue.map(\.song) + songs)
        send(.add(songs.map(TVWire.Track.init)))
    }

    public func jump(to item: QueueItem) {
        guard let index = queue.firstIndex(where: { $0.id == item.id }) else { return }
        send(.jump(index, id: item.song.id))
    }

    public func remove(_ item: QueueItem) {
        guard let index = queue.firstIndex(where: { $0.id == item.id }) else { return }
        queue.remove(at: index)
        send(.remove(index, id: item.song.id))
    }

    /// `destination` as `onMove` gives it: before the row that stands there now.
    public func move(_ item: QueueItem, to destination: Int) {
        guard let index = queue.firstIndex(where: { $0.id == item.id }) else { return }
        let target = min(max(0, destination > index ? destination - 1 : destination), queue.count - 1)
        guard target != index else { return }
        queue.insert(queue.remove(at: index), at: target)
        send(.move(index, id: item.song.id, to: target))
    }

    public func clearQueue() {
        queue = []
        send(.clear)
    }

    // MARK: - Keeping the pairing (as DeviceLink keeps its own)

    private static let keychainService = "ivors.Koda.tvlink"

    private static var fallbackFile: URL { URL.applicationSupportDirectory.appending(path: "tv-link.json") }

    private static var query: [String: Any] {
        #if canImport(Security)
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService,
         kSecAttrAccount as String: "televisions"]
        #else
        [:]
        #endif
    }

    private static func load() -> Config? {
        var data: Data?
        #if canImport(Security)
        var find = query
        find[kSecReturnData as String] = true
        var result: CFTypeRef?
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
        try? data.write(to: fallbackFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
