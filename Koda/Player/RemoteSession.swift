import Foundation
import KodaCore

/// Music sounding on another device and shown in this app's player: a Spotify speaker, or mus on
/// the TV. Now Playing, the mini player, the lyrics and the Lock Screen read whichever is on.
@MainActor
protocol RemoteSession: AnyObject {
    var isActive: Bool { get }
    var deviceName: String { get }
    var trackId: String { get }
    var stateTitle: String { get }
    var stateArtist: String { get }
    var artwork: Artwork? { get }
    var isPaused: Bool { get }
    var isLoading: Bool { get }
    var durationSec: Double { get }
    /// 0 to 100; nil when the device doesn't say, or can't be set.
    var volumePercent: Int? { get }
    var palette: PaletteModel { get }
    /// The song as the lyrics sources want it.
    var lyricsSong: Song? { get }
    /// The song itself when it is one of YouTube Music's, for the heart and the song's menu.
    var librarySong: Song? { get }

    func position(at date: Date) -> TimeInterval
    func seek(toSeconds seconds: TimeInterval)
    func setVolume(_ percent: Int)
    func toggleFromUI()
    func nextFromUI()
    func previousFromUI()
    func pauseFromUI()
    /// Stop showing it here; the device goes on as it is.
    func leave()
}

extension RemoteSession {
    func position() -> TimeInterval { position(at: Date()) }
}

extension SpotifyExternalSessionController: RemoteSession {
    var isLoading: Bool { false }
    var librarySong: Song? { nil }
    var lyricsSong: Song? {
        guard !trackId.isEmpty else { return nil }
        return Song(id: "spotify:\(trackId)", title: stateTitle, artistLine: stateArtist,
                    artists: [], album: albumTitle.map { AlbumRef(id: "", title: $0) },
                    duration: durationSec > 0 ? durationSec : nil, artwork: artwork)
    }
    func leave() { stop() }
}
