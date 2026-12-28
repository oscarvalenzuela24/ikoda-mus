import KodaCore
import MediaPlayer
import SwiftUI

/// mus on the TV as the place where music plays, as choosing an Apple TV does in Music: while it is
/// chosen, every play button in the app plays there, and Now Playing, the mini player and the Lock
/// Screen show and drive it. `TVRemote` holds the connection; this ties it to the app's player.
@MainActor
@Observable
final class TVSession: RemoteSession, ExternalQueue {
    let remote: TVRemote
    let palette = PaletteModel()
    /// The TV is where music plays, whether or not it has a song.
    private(set) var isChosen = false

    private let player: Player
    /// Stops whatever else plays in the phone's name (Spotify's DJ, a Connect speaker).
    @ObservationIgnored var stopOthers: (() -> Void)?
    /// Spotify's DJ plays on this phone, and putting it on here.
    @ObservationIgnored var isDJHere: (() -> Bool)?
    @ObservationIgnored var startDJHere: (() -> Void)?
    /// Signs the TV in to Spotify: its challenge in, the code and Client ID out.
    @ObservationIgnored var authorizeDJ: ((String) async throws -> (code: String, clientId: String))?
    /// A song of ours started on the TV, for the listening history.
    @ObservationIgnored var onSongStarted: ((Song) -> Void)?

    @ObservationIgnored private var lastSongID: String?
    @ObservationIgnored private var artworkFor: URL?
    @ObservationIgnored private var artworkImage: PlatformImage?
    @ObservationIgnored private var published = ""
    @ObservationIgnored private var publishedPosition: TimeInterval = -99
    @ObservationIgnored private var idle: Task<Void, Never>?

    private static let lastKey = "koda.tv.last"

    init(player: Player, name: String) {
        self.player = player
        remote = TVRemote(name: name)
        remote.onConnected = { [weak self] in self?.connected() }
        remote.onChange = { [weak self] in self?.changed() }
        remote.onDisconnected = { [weak self] in self?.release() }
        remote.onDJLogin = { [weak self] in self?.signInDJ($0) }
    }

    // MARK: - What it shows

    var isActive: Bool { isChosen && remote.song != nil }
    var deviceName: String { remote.deviceName }
    var trackId: String { remote.song?.id ?? "" }
    var stateTitle: String { remote.song?.title ?? "" }
    var stateArtist: String { remote.song?.artistLine ?? "" }
    var artwork: Artwork? { remote.song?.artwork }
    var isPaused: Bool { !remote.isPlaying }
    var isLoading: Bool { remote.isLoading && remote.isPlaying }
    var durationSec: Double { remote.song?.duration ?? 0 }
    var volumePercent: Int? { remote.volume.map { Int(($0 * 100).rounded()) } }
    var lyricsSong: Song? { remote.song }
    /// The DJ's sessions on the TV are Spotify's and have no YouTube id.
    var librarySong: Song? { remote.song.flatMap { $0.id.count == 11 ? $0 : nil } }

    func position(at date: Date) -> TimeInterval { remote.position(at: date) }
    func seek(toSeconds seconds: TimeInterval) { remote.seek(to: min(max(0, seconds), max(0, durationSec - 0.5))) }
    func setVolume(_ percent: Int) { remote.setVolume(Double(percent) / 100) }
    func toggleFromUI() { _ = handle(.toggle) }
    func nextFromUI() { _ = handle(.next) }
    func previousFromUI() { _ = handle(.previous) }
    func pauseFromUI() { _ = handle(.pause) }

    // MARK: - Choosing and leaving

    /// Take the TV as the output; what plays here goes on there, where it was.
    func choose(_ id: String) { remote.connect(id) }

    /// Leave the TV as it is and come back to the phone.
    func leave() {
        UserDefaults.standard.removeObject(forKey: Self.lastKey)
        remote.disconnect()
    }

    /// Something else plays now: the TV stops too.
    func stop() {
        guard isChosen else { return }
        if remote.isPlaying { remote.setPlaying(false) }
        leave()
    }

    /// The TV's music goes on here, at the same second.
    func bringHere() {
        guard let song = remote.song else { return leave() }
        if remote.isDJ {
            stop()
            startDJHere?()
            return
        }
        let songs = [song] + remote.queue.map(\.song)
        let seconds = remote.position()
        let mode = remote.repeatMode
        stop()
        player.play(songs.filter { $0.id.count == 11 }, from: seconds)
        player.setRepeat(mode)
    }

    /// Opening mus while the TV that was in use still plays shows it again, with nothing to tap.
    func pickUp() {
        if isChosen { return remote.resume() }
        guard !player.wantsToPlay, !player.externalSessionOwnsNowPlaying,
              let last = UserDefaults.standard.string(forKey: Self.lastKey) else { return }
        isPickingUp = true
        remote.reconnectQuietly(last)
    }
    @ObservationIgnored private var isPickingUp = false

    private func connected() {
        let quiet = isPickingUp
        isPickingUp = false
        // Unasked, it only takes over from silence, and only for music that is really playing.
        if quiet, player.wantsToPlay || player.externalSessionOwnsNowPlaying || !remote.isPlaying {
            remote.disconnect()
            return
        }
        // Taken before anything stops: the queue here, for the TV to go on with.
        let carried = player.wantsToPlay ? player.current.map { [$0] + player.upcoming.map(\.song) } : nil
        let seconds = player.position()
        let djWasOn = isDJHere?() ?? false
        stopOthers?()
        if player.wantsToPlay { player.pause(from: "the TV taking over") }
        isChosen = true
        UserDefaults.standard.set(remote.status.television, forKey: Self.lastKey)
        player.externalQueue = self
        player.externalCommandHandler = { [weak self] in self?.handle($0) ?? false }
        if let carried { remote.play(carried, from: seconds) } else if djWasOn { remote.startDJ() }
        changed()
    }

    private func release() {
        isPickingUp = false
        guard isChosen else { return }
        isChosen = false
        idle?.cancel()
        idle = nil
        player.externalQueue = nil
        player.externalCommandHandler = nil
        player.externalSessionOwnsNowPlaying = false
        lastSongID = nil
        artworkFor = nil
        artworkImage = nil
        published = ""
        palette.reset()
    }

    // MARK: - Spotify's DJ

    var isDJ: Bool { isActive && remote.isDJ }

    func startDJ() {
        player.onResume?()
        remote.startDJ()
    }

    /// The first time, the TV has no Spotify: this phone signs it in, and the TV starts the DJ itself.
    private func signInDJ(_ challenge: String) {
        guard isChosen, let authorizeDJ else { return }
        Task {
            do {
                let answer = try await authorizeDJ(challenge)
                guard isChosen else { return }
                remote.sendDJCode(answer.code, clientId: answer.clientId)
            } catch {
                remote.say(error.localizedDescription)
            }
        }
    }

    // MARK: - ExternalQueue

    var songIDs: [String] { ([remote.song?.id].compactMap { $0 }) + remote.queue.map(\.song.id) }

    func play(_ songs: [Song], startAt index: Int, from seconds: TimeInterval, shuffled: Bool) {
        player.onResume?()
        remote.play(songs, startAt: index, from: seconds, shuffled: shuffled)
    }

    func playNext(_ songs: [Song]) { remote.playNext(songs) }
    func add(_ songs: [Song]) { remote.add(songs) }

    // MARK: - Commands

    private func handle(_ command: ExternalPlaybackCommand) -> Bool {
        guard isChosen else { return false }
        guard remote.song != nil else {
            // The TV has nothing: play sends it what the phone holds.
            switch command {
            case .play, .toggle:
                if let song = player.current {
                    remote.play([song] + player.upcoming.map(\.song), from: player.position())
                }
            default: break
            }
            return true
        }
        switch command {
        case .play: remote.setPlaying(true)
        case .pause: remote.setPlaying(false)
        case .toggle: remote.setPlaying(!remote.isPlaying)
        case .next: remote.next()
        case .previous: remote.previous()
        case .seek(let time): remote.seek(to: time)
        case .shuffle(let on): remote.setShuffle(on)
        case .repeatMode(let mode): remote.setRepeat(mode)
        }
        return true
    }

    // MARK: - Following the TV

    private func changed() {
        guard isChosen else { return }
        let song = remote.song
        if remote.isPlaying, let song, song.id != lastSongID {
            lastSongID = song.id
            if let ours = librarySong { onSongStarted?(ours) }
        }
        loadArtwork(song?.artwork)
        holdLockScreen()
        publish()
    }

    /// The Lock Screen is kept by a silent player (see Player.externalSessionOwnsNowPlaying), which
    /// also keeps the connection alive with the phone locked. Ten minutes paused is long enough:
    /// after that iOS may put mus to sleep, and opening it connects again.
    private func holdLockScreen() {
        guard remote.song != nil else {
            if player.externalSessionOwnsNowPlaying { player.externalSessionOwnsNowPlaying = false }
            return
        }
        if remote.isPlaying {
            idle?.cancel()
            idle = nil
            if !player.externalSessionOwnsNowPlaying {
                published = ""
                player.externalSessionOwnsNowPlaying = true
            }
        } else if idle == nil, player.externalSessionOwnsNowPlaying {
            idle = Task { [weak self] in
                try? await Task.sleep(for: .seconds(600))
                guard !Task.isCancelled, let self, self.isChosen, !self.remote.isPlaying else { return }
                self.player.externalSessionOwnsNowPlaying = false
            }
        }
    }

    private func loadArtwork(_ artwork: Artwork?) {
        guard let url = artwork?.url(pixels: 600), url != artworkFor else { return }
        artworkFor = url
        artworkImage = nil
        Task {
            await palette.load(artwork)
            guard let image = await ImagePipeline.shared.image(url, pixels: 600), artworkFor == url, isChosen else { return }
            artworkImage = image
            published = ""
            publish()
        }
    }

    private func publish() {
        guard isActive, player.externalSessionOwnsNowPlaying, let song = remote.song else { return }
        let now = [song.id, song.title, String(durationSec), isPaused ? "1" : "0", isLoading ? "1" : "0",
                     remote.isShuffled ? "1" : "0", remote.repeatMode.rawValue].joined(separator: "|")
        // Told again only when something changed or the clock drifted: each write is a trip to the system.
        let expected = publishedPosition + (isPaused ? 0 : Date().timeIntervalSince(publishedAt))
        if now == published, abs(position() - expected) < 2 { return }
        published = now
        publishedPosition = position()
        publishedAt = Date()
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: song.title,
            MPMediaItemPropertyArtist: song.artistLine,
            MPNowPlayingInfoPropertyExternalContentIdentifier: song.id,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position(),
            MPNowPlayingInfoPropertyPlaybackRate: isPaused || isLoading ? 0.0 : 1.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let album = song.album?.title { info[MPMediaItemPropertyAlbumTitle] = album }
        if durationSec > 0 { info[MPMediaItemPropertyPlaybackDuration] = durationSec }
        if let artworkImage { info[MPMediaItemPropertyArtwork] = ImagePipeline.nowPlayingArtwork(artworkImage) }
        let commands = player.externalRemoteCommandCenter
        commands.changeShuffleModeCommand.currentShuffleType = remote.isShuffled ? .items : .off
        commands.changeRepeatModeCommand.currentRepeatType = remote.repeatMode == .one ? .one : remote.repeatMode == .all ? .all : .off
        for center in player.externalNowPlayingCenters {
            center.nowPlayingInfo = info
            center.playbackState = isPaused ? .paused : .playing
        }
    }
    @ObservationIgnored private var publishedAt = Date.distantPast
}
