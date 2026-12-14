import KodaCore
import SwiftUI

/// Lyrics for the playing song: synced ones follow the song (word by word when the
/// provider has word timing) and a tap on a line seeks to it. During an external
/// Spotify session the lookup keys on the external track (a carrier Song used
/// only as the lyrics query — it never reaches Player/Library/LikeButton).
struct LyricsPanel: View {
    @Environment(AppModel.self) private var app
    @Environment(Player.self) private var player
    @State private var state: LoadState<Lyrics?> = .loading
    @State private var reloadTick = 0

    private var external: SpotifyExternalSessionController? {
        app.spotifyExternal?.isActive == true ? app.spotifyExternal : nil
    }

    /// DJ web de Spotify: su cancion tambien lleva letra portadora (nunca llega
    /// a Player/Library/LikeButton, igual que la externa).
    private var dj: SpotifyWebDJController? {
        app.spotifyDJ?.isActive == true ? app.spotifyDJ : nil
    }

    /// La cancion efectiva: la externa (portadora) o la local.
    private var effectiveSong: Song? {
        if let ext = external {
            guard !ext.trackId.isEmpty else { return nil }
            return Song(id: "spotify:\(ext.trackId)", title: ext.stateTitle, artistLine: ext.stateArtist,
                        artists: [], album: ext.albumTitle.map { AlbumRef(id: "", title: $0) },
                        duration: ext.durationSec > 0 ? ext.durationSec : nil, artwork: ext.artwork)
        }
        if let dj {
            guard !dj.trackId.isEmpty else { return nil }
            return Song(id: "spotify:\(dj.trackId)", title: dj.stateTitle, artistLine: dj.stateArtist,
                        artists: [], album: dj.albumTitle.map { AlbumRef(id: "", title: $0) },
                        duration: dj.durationSec > 0 ? dj.durationSec : nil, artwork: dj.artwork)
        }
        return player.current
    }

    var body: some View {
        Group {
            switch state {
            case .loading:
                LyricsLoading()
            case .failed, .loaded(nil):
                VStack(spacing: 12) {
                    ContentUnavailableView("No Lyrics", systemImage: "quote.bubble", description: Text("Lyrics for this song aren't available."))
                        .foregroundStyle(Color.primary)
                    Button("Try Again") {
                        state = .loading
                        reloadTick += 1
                    }
                    .font(.scaled(.subheadline.weight(.semibold)))
                }
            case .loaded(.plain(let text)?):
                ScrollView {
                    Text(text)
                        .font(.scaled(.title3).weight(.semibold))
                        .lineSpacing(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 12)
                }
                .scrollIndicators(.hidden)
            case .loaded(.synced(let lines)?):
                SyncedLyrics(lines: lines, external: external, dj: dj, song: effectiveSong)
            }
        }
        .frame(maxHeight: .infinity)
        .task(id: LyricsRequest(songId: effectiveSong?.id, sources: app.settings.lyricsSources, reloadTick: reloadTick)) {
            guard let song = effectiveSong else {
                if external == nil && dj == nil { state = .loaded(nil) }
                return
            }
            let wantedId = song.id
            state = .loading
            let found = await app.lyrics.lyrics(for: song, sources: app.settings.lyricsSources)
            guard !Task.isCancelled, effectiveSong?.id == wantedId else { return }
            state = .loaded(found)
        }
    }
}

/// What the panel looks lyrics up for; a change of song or of sources looks again.
private struct LyricsRequest: Equatable {
    var songId: String?
    var sources: [LyricsSource]
    var reloadTick: Int = 0
}
