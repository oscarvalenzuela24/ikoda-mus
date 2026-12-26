import Foundation
import KodaCore
import Observation

/// The offline DJ: a set made from the songs held on the device, mixed by AutoMix, with no
/// voice and no network. While it plays, AutoMix is on; the listener's own transition setting
/// comes back when they stop it or play something else.
@MainActor
@Observable
final class OfflineDJSession {
    enum State: Equatable {
        case idle
        /// Listening through songs not measured yet, so they can be ordered.
        case preparing(done: Int, total: Int)
        case playing
    }

    private(set) var state = State.idle
    /// What kind of set the next start makes.
    var mood = OfflineDJ.Mood.mix
    @ObservationIgnored private var set: [OfflineDJ.Track] = []
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var extending = false
    /// Set once the app is built: the player reports songs before that can be passed in.
    @ObservationIgnored weak var app: AppModel?

    private static let previousKey = "koda.offlineDJ.previousTransitions"
    /// Long enough for over an hour, short enough to be ready in seconds.
    private static let setLength = 25

    /// What the DJ says about the way into the song after `id`.
    func note(after id: String) -> String? {
        guard let i = set.firstIndex(where: { $0.song.id == id }), i + 1 < set.count else { return nil }
        return OfflineDJ.note(from: set[i].analysis, to: set[i + 1].analysis)
    }

    /// What can go in a set: whole songs on the device, once each, long enough to mix.
    func playable(app: AppModel) -> [Song] {
        var seen = Set<String>()
        return (app.player.audioStore?.completeSongs ?? []).filter { song in
            !song.isVideo && (song.duration ?? 180) >= 60 && !app.library.isHidden(song)
                && seen.insert((song.title + "\n" + song.artistLine).lowercased()).inserted
        }
    }

    func start(app: AppModel) {
        guard state == .idle else { return }
        let held = playable(app: app)
        guard held.count > 1 else { return }
        app.spotifyDJ?.stop()
        app.spotifyExternal?.stop(pauseDevice: true)
        let mood = mood
        // A calmer or livelier set needs more to choose from.
        let drawn = draw(held, app: app, count: mood == .mix ? Self.setLength : Self.setLength * 2)
        state = .preparing(done: 0, total: drawn.count)
        task = Task {
            let tracks = await measure(drawn, app: app) { done in state = .preparing(done: done, total: drawn.count) }
            if Task.isCancelled { return }
            set = OfflineDJ.sequence(OfflineDJ.pick(tracks, mood: mood, count: Self.setLength))
            rememberTransitions(app.player.transitions)
            app.player.transitions = .autoMix
            state = .playing
            app.player.play(set.map(\.song))
        }
    }

    func stop(app: AppModel) {
        if state == .playing { app.player.pause(from: "the offline DJ stopping") }
        finish(player: app.player)
    }

    /// Something else was played, while preparing or mid-set: the DJ steps aside. Near the
    /// end of its own set it adds more, so it carries on as a DJ would.
    func songStarted(_ song: Song) {
        guard state != .idle, let app else { return }
        guard state == .playing, let i = set.firstIndex(where: { $0.song.id == song.id }) else {
            finish(player: app.player)
            return
        }
        if set.count - i <= 3 { extend(app: app) }
    }

    private func extend(app: AppModel) {
        guard !extending else { return }
        let used = Set(set.map(\.song.id))
        let left = playable(app: app).filter { !used.contains($0.id) }
        guard !left.isEmpty else { return }
        extending = true
        let drawn = draw(left, app: app, count: Self.setLength)
        task = Task {
            defer { extending = false }
            let tracks = await measure(drawn, app: app) { _ in }
            guard !Task.isCancelled, state == .playing else { return }
            let more = OfflineDJ.sequence(tracks, after: set.last)
            set += more
            app.player.addToQueue(more.map(\.song))
        }
    }

    /// Favourites are likelier to be drawn, but everything held has a chance.
    private func draw(_ songs: [Song], app: AppModel, count: Int) -> [(song: Song, affinity: Double)] {
        let liked = Set(app.library.liked.map(\.id))
        let plays = songs.map { app.library.plays(of: $0) }
        let most = Double(max(1, plays.max() ?? 1))
        return zip(songs, plays)
            .map { song, played in
                let affinity = (liked.contains(song.id) ? 0.6 : 0) + 0.4 * Double(played) / most
                return (song: song, affinity: affinity, order: affinity + .random(in: 0..<1))
            }
            .sorted { $0.order > $1.order }
            .prefix(count)
            .map { (song: $0.song, affinity: $0.affinity) }
    }

    /// Three at a time: most were measured when downloaded, and decoding the rest is heavy.
    private func measure(_ songs: [(song: Song, affinity: Double)], app: AppModel,
                         progress: (Int) -> Void) async -> [OfflineDJ.Track] {
        var tracks: [OfflineDJ.Track] = []
        var start = 0
        while start < songs.count, !Task.isCancelled {
            let batch = songs[start..<min(start + 3, songs.count)]
            let running = batch.map { entry in
                (entry, Task { await app.player.analysis(of: entry.song) })
            }
            for (entry, analysis) in running {
                tracks.append(.init(song: entry.song, analysis: await analysis.value, affinity: entry.affinity))
                progress(tracks.count)
            }
            start += 3
        }
        return tracks
    }

    private func finish(player: Player) {
        task?.cancel()
        task = nil
        extending = false
        state = .idle
        set = []
        restoreTransitions(player)
    }

    private func rememberTransitions(_ value: Player.Transitions) {
        UserDefaults.standard.set(value.rawValue, forKey: Self.previousKey)
    }

    /// Also at launch: the app may have been closed in the middle of a set.
    func restoreTransitions(_ player: Player) {
        guard let raw = UserDefaults.standard.string(forKey: Self.previousKey) else { return }
        UserDefaults.standard.removeObject(forKey: Self.previousKey)
        // A choice the listener made during the set stays.
        guard player.transitions == .autoMix, let previous = Player.Transitions(rawValue: raw) else { return }
        player.transitions = previous
    }
}
