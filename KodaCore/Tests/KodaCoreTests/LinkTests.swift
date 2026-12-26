import Foundation
import Testing
@testable import KodaCore

struct LinkTests {
    private let track = LinkWire.Track(id: "dQw4w9WgXcQ", title: "Song", artist: "Artist", durationMs: 200_000)

    private func object(_ message: LinkWire.Outgoing) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(message.json.utf8)) as? [String: Any])
    }

    /// A phone joined to a room where a desktop is playing.
    private func joined(playing: Bool = true) throws -> LinkState {
        var state = LinkState(deviceID: "phone")
        let json = """
        {"type":"link_joined","state":{"room_code":"","host_id":"pc","volume":1,"position_ms":1000,"last_update_ms":5,
         "is_playing":\(playing),"queue":[],
         "users":[{"user_id":"pc","username":"PC","is_host":true,"is_connected":true}],
         "current_track":{"id":"dQw4w9WgXcQ","title":"Song","artist":"Artist","thumbnail":null,"duration_ms":200000}}}
        """
        _ = state.receive(try LinkWire.Incoming(json: json), local: .init(), nowMs: 10_000)
        return state
    }

    @Test func messagesAreTaggedAndFlatAsTheServerReadsThem() throws {
        let play = try object(.playback(LinkWire.Playback(.changeTrack, positionMs: 5, track: track, playing: true)))
        #expect(play["type"] as? String == "playback")
        #expect(play["kind"] as? String == "change_track")
        #expect((play["track"] as? [String: Any])?["duration_ms"] as? Int == 200_000)
        let remote = try object(.remote(LinkWire.Action("seek", positionMs: 7), to: nil))
        #expect((remote["action"] as? [String: Any])?["position_ms"] as? Int == 7)
        #expect(remote["to"] == nil)
    }

    @Test func seesWhatAnotherDevicePlays() throws {
        let state = try joined()
        #expect(state.remotePlayer?.name == "PC")
        #expect(state.room.position(atMs: 12_000) == 3000)
    }

    @Test func aPauseSentShowsAtOnceAndKeepsItsPlace() throws {
        var state = try joined()
        state.assume(playing: false, nowMs: 12_000)
        #expect(!state.room.isPlaying)
        #expect(state.room.position(atMs: 60_000) == 3000)
    }

    @Test func playingHereTakesTheRoomOverOnce() throws {
        var state = try joined(playing: false)
        #expect(state.changes(.init(track: track), nowMs: 10_000).isEmpty)
        let local = LinkState.Local(track: track, isPlaying: true, positionMs: 1000)
        let out = state.changes(local, nowMs: 11_000)
        #expect(out.first == .playback(LinkWire.Playback(.changeTrack, positionMs: 1000, track: track, queue: [], playing: true)))
        #expect(state.isPlayer)
        #expect(state.changes(.init(track: track, isPlaying: true, positionMs: 2000), nowMs: 12_000).isEmpty)
        #expect(state.changes(.init(track: track, isPlaying: true, positionMs: 90_000), nowMs: 13_000)
            == [.playback(LinkWire.Playback(.seek, positionMs: 90_000))])
    }

    @Test func pausesWhenAnotherDeviceStarts() throws {
        var state = try joined(playing: false)
        let playing = LinkState.Local(track: track, isPlaying: true)
        _ = state.changes(playing, nowMs: 11_000)
        #expect(state.receive(.hostChanged("pc"), local: playing, nowMs: 12_000) == [.pause])
    }

    @Test func runsControlsOnlyAsThePlayer() throws {
        var state = try joined(playing: false)
        let pause = LinkWire.Action("pause")
        #expect(state.receive(.remote(from: "pc", pause), local: .init(), nowMs: 1).isEmpty)
        _ = state.changes(.init(track: track, isPlaying: true), nowMs: 2)
        #expect(state.receive(.remote(from: "pc", pause), local: .init(), nowMs: 3) == [.run(pause)])
        #expect(state.receive(.remote(from: "pc", LinkWire.Action("take_over")), local: .init(), nowMs: 4).isEmpty)
    }

    @Test func readsActionsItDoesNotKnow() throws {
        let message = try LinkWire.Incoming(json: #"{"type":"remote","from":"pc","action":{"kind":"play_next","tracks":[],"from":"Mix"}}"#)
        guard case .remote(_, let action) = message else { Issue.record("not a remote"); return }
        #expect(action.kind == "play_next")
        #expect(action.from == nil)
    }
}
