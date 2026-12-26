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
    @ObservationIgnored private var set: [OfflineDJ.Track] = []
    @ObservationIgnored private var task: Task<Void, Never>?

    private static let previousKey = "koda.offlineDJ.previousTransitions"
    /// Long enough for over an hour, short enough to be ready in seconds.
    private static let setLength = 25

    /// What the DJ says about the way into the song after `id`.
    func note(after id: String) -> String? {
        guard let i = set.firstIndex(where: { $0.song.id == id }), i + 1 < set.count else { return nil }
        return OfflineDJ.note(from: set[i].analysis, to: set[i + 1].analysis)
    }

    func start(app: AppModel) {
        guard state == .idle else { return }
        let held = app.player.audioStore?.completeSongs.filter { !$0.isVideo && !app.library.isHidden($0) } ?? []
        guard held.count > 1 else { return }
        state = .preparing(done: 0, total: min(held.count, Self.setLength))
        let liked = Set(app.library.liked.map(\.id))
        let plays = held.map { app.library.plays(of: $0) }
        let most = Double(max(1, plays.max() ?? 1))
        // Favourites are likelier to be drawn, but everything held has a chance.
        let pool = zip(held, plays)
            .map { song, count in
                let affinity = (liked.contains(song.id) ? 0.6 : 0) + 0.4 * Double(count) / most
                return (song: song, affinity: affinity, draw: affinity + .random(in: 0..<1))
            }
            .sorted { $0.draw > $1.draw }
            .prefix(Self.setLength)
        task = Task {
            var tracks: [OfflineDJ.Track] = []
            for entry in pool {
                // One at a time: decoding is heavy, and most were measured when downloaded.
                let analysis = await app.player.analysis(of: entry.song)
                if Task.isCancelled { return }
                tracks.append(.init(song: entry.song, analysis: analysis, affinity: entry.affinity))
                state = .preparing(done: tracks.count, total: pool.count)
            }
            set = OfflineDJ.sequence(tracks)
            rememberTransitions(app.player.transitions)
            app.player.transitions = .autoMix
            state = .playing
            app.player.play(set.map(\.song))
        }
    }

    func stop(app: AppModel) {
        task?.cancel()
        task = nil
        if state == .playing { app.player.pause(from: "the offline DJ stopping") }
        finish(player: app.player)
    }

    /// The listener played something that isn't part of the set: the DJ steps aside.
    func songStarted(_ song: Song, player: Player) {
        guard state == .playing, !set.contains(where: { $0.song.id == song.id }) else { return }
        finish(player: player)
    }

    private func finish(player: Player) {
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
        if let previous = Player.Transitions(rawValue: raw) { player.transitions = previous }
    }
}
