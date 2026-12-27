import Foundation

/// Orders songs held on the device the way a DJ builds a set: each one follows on in tempo
/// and key, the energy climbs through the middle and eases at the end, and an artist isn't
/// repeated straight away. Pure, so it can be tested without audio.
public nonisolated enum OfflineDJ {
    public struct Track: Sendable {
        public var song: Song
        public var analysis: TrackAnalysis?
        /// How much the listener likes it, 0 to 1.
        public var affinity: Double

        public init(song: Song, analysis: TrackAnalysis?, affinity: Double) {
            self.song = song
            self.analysis = analysis
            self.affinity = affinity
        }
    }

    /// The kind of set the listener asked for.
    public enum Mood: String, CaseIterable, Sendable {
        case mix, calm, energetic
    }

    /// `count` songs from the ones not heard this round, so every held song plays before one
    /// comes back. Favourites only lean towards the front of a round. When too few are left the
    /// draw is completed from those already heard and a new round begins.
    public static func draw(_ songs: [Song], heard: Set<String>, count: Int, affinity: (Song) -> Double,
                            jitter: () -> Double = { .random(in: 0..<1) }) -> (songs: [Song], heard: Set<String>) {
        func shuffled(_ pool: [Song]) -> [Song] {
            let keyed = pool.map { (song: $0, order: affinity($0) * 0.3 + jitter()) }
            return keyed.sorted { $0.order > $1.order }.map(\.song)
        }
        var drawn = Array(shuffled(songs.filter { !heard.contains($0.id) }).prefix(count))
        guard drawn.count < count else { return (drawn, heard) }
        drawn += shuffled(songs.filter { heard.contains($0.id) }).prefix(count - drawn.count)
        return (drawn, [])
    }

    /// The `count` tracks that suit the mood: the quietest and slowest, or the other end.
    public static func pick(_ tracks: [Track], mood: Mood, count: Int) -> [Track] {
        guard mood != .mix, tracks.count > count else { return Array(tracks.prefix(count)) }
        let ordered = tracks.sorted { drive($0) < drive($1) }
        return Array(mood == .calm ? ordered.prefix(count) : ordered.suffix(count))
    }

    private static func drive(_ track: Track) -> Double {
        (track.analysis?.bodyDb ?? -18) + (track.analysis?.bpm ?? 110) / 12
    }

    /// The set, best follower first. `jitter` (0 to 1 for each call) makes two sets differ;
    /// `previous` is the song the set carries on from.
    public static func sequence(_ tracks: [Track], after previous: Track? = nil,
                                jitter: () -> Double = { .random(in: 0..<1) }) -> [Track] {
        guard tracks.count > 1 else { return tracks }
        // Energy as a rank within what is held: loudness and pace, not absolute numbers.
        let drive = tracks.map(Self.drive)
        let sorted = drive.sorted()
        func energy(_ i: Int) -> Double {
            Double(sorted.firstIndex(of: drive[i]) ?? 0) / Double(sorted.count - 1)
        }
        var left = Array(tracks.indices)
        var set: [Int] = []
        while !left.isEmpty {
            let position = Double(set.count) / Double(tracks.count - 1)
            // Starts easy, peaks two thirds in, comes down a little.
            let target = position < 0.66 ? 0.25 + position : 0.91 - (position - 0.66) * 1.2
            var before = set.suffix(2).map { tracks[$0] }
            if set.isEmpty, let previous { before = [previous] }
            let recent = before.map { $0.song.artists.first?.name ?? $0.song.artistLine }
            func score(_ i: Int) -> Double {
                let track = tracks[i]
                var total = track.affinity * 0.3 + jitter() * 0.5 - abs(energy(i) - target)
                if recent.contains(track.song.artists.first?.name ?? track.song.artistLine) { total -= 1 }
                if let last = before.last.map(\.analysis) {
                    if let gap = tempoGap(last?.bpm, track.analysis?.bpm) { total += 0.8 - min(0.8, gap * 8) }
                    if TrackAnalysis.keysClash(last?.key, track.analysis?.key) { total -= 0.6 }
                }
                return total
            }
            let scored = left.map { (index: $0, score: score($0)) }
            guard let next = scored.max(by: { $0.score < $1.score })?.index else { break }
            set.append(next)
            left.removeAll { $0 == next }
        }
        return set.map { tracks[$0] }
    }

    /// How far apart two tempos are as a fraction, hearing double and half time as the same pulse.
    static func tempoGap(_ a: Double?, _ b: Double?) -> Double? {
        guard let a, let b, a > 0, b > 0 else { return nil }
        return [0.5, 1, 2].map { abs(b * $0 / a - 1) }.min()
    }

    /// What the DJ says on screen about going from one song into the next.
    public static func note(from a: TrackAnalysis?, to b: TrackAnalysis?) -> String {
        guard let a, let b else { return "Mezcla suave" }
        var parts: [String] = []
        if let gap = tempoGap(a.bpm, b.bpm), gap <= 0.03 { parts.append("ritmo parecido") }
        if a.key != nil, b.key != nil, !TrackAnalysis.keysClash(a.key, b.key) { parts.append("tonalidad afín") }
        if parts.isEmpty { return b.bodyDb > a.bodyDb + 2 ? "Sube la energía" : "Cambio de ambiente" }
        let text = parts.joined(separator: " y ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}
