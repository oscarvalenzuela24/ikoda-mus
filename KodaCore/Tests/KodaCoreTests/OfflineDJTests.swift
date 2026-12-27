import Foundation
import Testing
@testable import KodaCore

struct OfflineDJTests {
    private func analysis(bpm: Double, key: Int) -> TrackAnalysis {
        var made = TrackAnalysis(duration: 200, musicStart: 0, musicEnd: 200, bodyDb: -14, ending: .hard,
                                 outroStart: nil, fadeCue: nil, introEnd: 0, bpm: bpm, tempoConfidence: 0.3)
        made.key = key
        return made
    }

    private func track(_ id: String, bpm: Double, key: Int, affinity: Double = 0) -> OfflineDJ.Track {
        OfflineDJ.Track(song: Song(id: id, title: id, artistLine: id), analysis: analysis(bpm: bpm, key: key), affinity: affinity)
    }

    @Test func neighbouringKeysAgreeAndDistantOnesClash() {
        #expect(!TrackAnalysis.keysClash(0, 7))    // C and G
        #expect(!TrackAnalysis.keysClash(0, 21))   // C and A minor
        #expect(TrackAnalysis.keysClash(0, 6))     // C and F sharp
        #expect(!TrackAnalysis.keysClash(nil, 6))
    }

    @Test func followsWithTheSongThatFits() {
        let set = OfflineDJ.sequence([track("start", bpm: 100, key: 0, affinity: 1),
                                      track("far", bpm: 143, key: 6),
                                      track("near", bpm: 101, key: 7)], jitter: { 0 })
        #expect(set.map(\.song.id) == ["start", "near", "far"])
    }

    @Test func moodKeepsOneEndOfTheEnergy() {
        let held = [track("fast", bpm: 170, key: 0), track("slow", bpm: 70, key: 0), track("mid", bpm: 110, key: 0)]
        #expect(OfflineDJ.pick(held, mood: .calm, count: 2).map(\.song.id) == ["slow", "mid"])
        #expect(OfflineDJ.pick(held, mood: .energetic, count: 1).map(\.song.id) == ["fast"])
    }

    @Test func everyHeldSongPlaysBeforeOneComesBack() {
        let songs = (0..<7).map { Song(id: "\($0)", title: "\($0)", artistLine: "a") }
        var heard: Set<String> = []
        var played: [String] = []
        for _ in 0..<3 {
            // The first song is the favourite: it may lead a round, never crowd the others out.
            let drawn = OfflineDJ.draw(songs, heard: heard, count: 3, affinity: { $0.id == "0" ? 1 : 0 })
            heard = drawn.heard.union(drawn.songs.map(\.id))
            played += drawn.songs.map(\.id)
        }
        #expect(Set(played.prefix(7)).count == 7)
    }

    @Test func findsTheKeyOfAChordProgression() {
        let rate = TrackAnalyzer.sampleRate
        // C, F, G, C: two seconds each.
        let chords: [[Double]] = [[261.63, 329.63, 392.0], [349.23, 440.0, 523.25], [392.0, 493.88, 587.33], [261.63, 329.63, 392.0]]
        var samples: [Float] = []
        for chord in chords {
            for i in 0..<Int(rate * 2) {
                let t = Double(i) / rate
                samples.append(Float(chord.reduce(0) { $0 + sin(2 * .pi * $1 * t) } / 6))
            }
        }
        #expect(TrackAnalyzer.key(samples, sampleRate: rate) == 0)
    }
}
