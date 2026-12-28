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
    /// The mood of the set now playing; `mood` can be changed meanwhile for the next one.
    @ObservationIgnored private var setMood = OfflineDJ.Mood.mix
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
            (song.duration ?? 180) >= 60 && !app.library.isHidden(song)
                && seen.insert((song.title + "\n" + song.artistLine).lowercased()).inserted
        }
    }

    func start(app: AppModel) {
        guard state == .idle else { return }
        let held = playable(app: app)
        guard held.count > 1 else { return }
        app.spotifyDJ?.stop()
        app.spotifyExternal?.stop(pauseDevice: true)
        // Mixed here, from songs held here: it can't be the TV's.
        app.tv?.stop()
        setMood = mood
        let drawn = draw(held, app: app)
        state = .preparing(done: 0, total: drawn.count)
        task = Task {
            let tracks = await measure(drawn, app: app) { done in state = .preparing(done: done, total: drawn.count) }
            if Task.isCancelled { return }
            set = OfflineDJ.sequence(suited(tracks))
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
        remember([song.id], for: setMood)
        if setMood != .mix { remember([song.id], for: .mix) }
        if set.count - i <= 3 { extend(app: app) }
    }

    private func extend(app: AppModel) {
        guard !extending, let last = set.last else { return }
        // What has played leaves the set, so a small library can come round again.
        if let current = app.player.current?.id, let i = set.firstIndex(where: { $0.song.id == current }) {
            set.removeFirst(i)
        }
        let used = Set(set.map(\.song.id))
        let left = playable(app: app).filter { !used.contains($0.id) }
        guard !left.isEmpty else { return }
        extending = true
        let drawn = draw(left, app: app)
        task = Task {
            defer { extending = false }
            let tracks = await measure(drawn, app: app) { _ in }
            guard !Task.isCancelled, state == .playing else { return }
            let more = OfflineDJ.sequence(suited(tracks), after: last)
            set += more
            app.player.addToQueue(more.map(\.song))
        }
    }

    /// The next stretch's candidates, from what this round hasn't played. A calmer or livelier
    /// set needs more to choose from.
    private func draw(_ songs: [Song], app: AppModel) -> [(song: Song, affinity: Double)] {
        let liked = Set(app.library.liked.map(\.id))
        let most = Double(max(1, songs.map { app.library.plays(of: $0) }.max() ?? 1))
        let scores = songs.map { (liked.contains($0.id) ? 0.6 : 0) + 0.4 * Double(app.library.plays(of: $0)) / most }
        let affinities = Dictionary(zip(songs.map(\.id), scores), uniquingKeysWith: { first, _ in first })
        let result = OfflineDJ.draw(songs, heard: heard(for: setMood),
                                    count: setMood == .mix ? Self.setLength : Self.setLength * 2,
                                    affinity: { affinities[$0.id] ?? 0 })
        UserDefaults.standard.set(Array(result.heard), forKey: Self.heardKey(setMood))
        return result.songs.map { (song: $0, affinity: affinities[$0.id] ?? 0) }
    }

    /// The ones that fit the set's mood. The rest sit out the round, or a calm set would end up
    /// made of the loud songs it kept passing over.
    private func suited(_ tracks: [OfflineDJ.Track]) -> [OfflineDJ.Track] {
        let picked = OfflineDJ.pick(tracks, mood: setMood, count: Self.setLength)
        let kept = Set(picked.map(\.song.id))
        remember(tracks.map(\.song.id).filter { !kept.contains($0) }, for: setMood)
        return picked
    }

    private static func heardKey(_ mood: OfflineDJ.Mood) -> String { "koda.offlineDJ.heard.\(mood.rawValue)" }

    private func heard(for mood: OfflineDJ.Mood) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: Self.heardKey(mood)) ?? [])
    }

    private func remember(_ ids: [String], for mood: OfflineDJ.Mood) {
        guard !ids.isEmpty else { return }
        UserDefaults.standard.set(Array(heard(for: mood).union(ids)), forKey: Self.heardKey(mood))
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
