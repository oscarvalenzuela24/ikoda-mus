import KodaCore
import SwiftUI

extension AppModel {
    /// Si la pista es lo que suena ahora, aquí o en otro dispositivo.
    func isPlaying(_ track: SpotifyTrack) -> Bool {
        if let device = spotifyExternal, device.isActive { return device.trackId == track.id }
        if let dj = spotifyDJ, dj.isActive { return dj.trackId == track.id }
        guard let current = player.current else { return false }
        return spotifyPlayback.knownSong(for: track)?.id == current.id
    }

    /// Suena de verdad, no en pausa: para las barras de la fila.
    var isSpotifySounding: Bool {
        if let device = spotifyExternal, device.isActive { return !device.isPaused }
        if let dj = spotifyDJ, dj.isActive { return !dj.isPaused }
        return player.wantsToPlay
    }
}

/// Una canción de Spotify en una lista, con el aspecto de `SongRow`.
struct SpotifyRow: View {
    let track: SpotifyTrack
    /// En un álbum, su número en vez de la portada, que sería la misma en todas.
    var number: Int?
    let action: () -> Void

    @Environment(AppModel.self) private var app

    var body: some View {
        let isCurrent = app.isPlaying(track)
        let isStarting = app.spotify.startingID == track.id && !isCurrent
        Button(action: action) {
            HStack(spacing: 12) {
                leading(isCurrent: isCurrent, isStarting: isStarting)
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.scaled(.body))
                        .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                        .lineLimit(1)
                    Text(track.artistLine)
                        .font(.scaled(.subheadline))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if let song = app.spotifyPlayback.knownSong(for: track) { DownloadIndicator(song: song) }
            }
            .padding(.vertical, 6)
            .contentShape(.rect)
        }
        .buttonStyle(RowButtonStyle())
        .padding(.trailing, 32)
        .overlay(alignment: .trailing) {
            Menu {
                SpotifyTrackMenu(track: track)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.scaled(.body).weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Más")
            .offset(x: 6)
        }
        .contextMenu { SpotifyTrackMenu(track: track) }
    }

    @ViewBuilder
    private func leading(isCurrent: Bool, isStarting: Bool) -> some View {
        if let number {
            ZStack {
                if isStarting {
                    ProgressView().controlSize(.small)
                } else if isCurrent {
                    NowPlayingBars(isPlaying: app.isSpotifySounding)
                } else {
                    Text("\(number)")
                        .font(.scaled(.body).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 28)
        } else {
            ArtworkView(artwork: track.artwork, size: 48, cornerRadius: 6)
                .overlay {
                    if isCurrent || isStarting {
                        RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.black.opacity(0.45))
                        if isStarting {
                            ProgressView().controlSize(.small).tint(.white)
                        } else {
                            NowPlayingBars(isPlaying: app.isSpotifySounding).foregroundStyle(.white)
                        }
                    }
                }
        }
    }
}

/// Lo que se puede hacer con una canción de Spotify.
struct SpotifyTrackMenu: View {
    let track: SpotifyTrack
    @Environment(AppModel.self) private var app

    var body: some View {
        let onDevice = app.spotifyExternal?.isActive == true
        Section {
            if !onDevice {
                Button("Reproducir a continuación", systemImage: "text.line.first.and.arrowtriangle.forward") {
                    app.spotify.addToQueue(track, next: true)
                }
            }
            Button("Añadir a la cola", systemImage: "text.line.last.and.arrowtriangle.forward") { app.spotify.addToQueue(track) }
            Button("Iniciar radio", systemImage: "dot.radiowaves.left.and.right") { app.spotify.startRadio(track) }
        }
        Section {
            let liked = app.spotifyCatalogue.isLiked(track.id)
            Button(liked ? "Quitar de Me gusta" : "Me gusta", systemImage: liked ? "heart.slash" : "heart") {
                app.spotify.toggleLike(track)
            }
            Button("Añadir a una playlist de mus", systemImage: "text.badge.plus") { app.spotify.addToPlaylist(track) }
            if let song = app.spotifyPlayback.knownSong(for: track) {
                DownloadMenuItem(song: song)
            } else {
                Button("Descargar", systemImage: "arrow.down.circle") { app.spotify.download(track) }
            }
        }
        Section {
            if let id = track.albumId {
                Button("Ir al álbum", systemImage: "square.stack") {
                    app.open(.spotifyAlbum(SpotifyAlbum(id: id, name: track.albumTitle ?? "", artistLine: track.artistLine,
                                                        artists: track.artists, artworkURL: track.artworkURL)))
                }
            }
            ForEach(track.artists.prefix(3), id: \.id) { artist in
                Button("Ir a \(artist.name)", systemImage: "music.mic") {
                    app.open(.spotifyArtist(SpotifyArtist(id: artist.id, name: artist.name)))
                }
            }
            if let url = URL(string: "https://open.spotify.com/track/\(track.id)") {
                ShareLink(item: url) { Label("Compartir", systemImage: "square.and.arrow.up") }
            }
        }
    }
}

/// La portada de Me gusta, que Spotify no manda.
struct SpotifyLikedCover: View {
    var size: CGFloat
    var cornerRadius: CGFloat = 10

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(LinearGradient(colors: [.indigo, .purple.opacity(0.7), .mint.opacity(0.8)], startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: "heart.fill")
                    .font(.system(size: size * 0.36))
                    .foregroundStyle(.white)
            }
            .accessibilityHidden(true)
    }
}

/// Canciones de Spotify en columnas de cuatro, como Quick picks.
struct SpotifyColumnsShelf: View {
    let title: String
    let tracks: [SpotifyTrack]
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: title)
                .padding(.horizontal, 20)
            ScrollView(.horizontal) {
                LazyHGrid(rows: Array(repeating: GridItem(.fixed(60), spacing: 0), count: min(4, max(1, tracks.count))), spacing: 20) {
                    ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                        SpotifyRow(track: track) { app.spotify.play(tracks, at: index) }
                            .containerRelativeFrame(.horizontal) { width, _ in width - 64 }
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.viewAligned)
            .contentMargins(.horizontal, 20, for: .scrollContent)
        }
    }
}

struct SpotifyPlaylistCard: View {
    let playlist: SpotifyPlaylist
    var width: CGFloat = 148

    var body: some View {
        NavigationLink(value: Route.spotifyPlaylist(playlist)) {
            CoverCard(artwork: playlist.artwork, title: playlist.name, subtitle: playlist.detail, width: width, zoom: .spotifyPlaylist(playlist))
        }
        .buttonStyle(.plain)
    }
}

struct SpotifyAlbumCard: View {
    let album: SpotifyAlbum
    /// En la página de un artista sobra su nombre.
    var showsArtist = true
    var width: CGFloat = 148

    var body: some View {
        NavigationLink(value: Route.spotifyAlbum(album)) {
            CoverCard(artwork: album.artwork, title: album.name, subtitle: showsArtist ? album.artistLine : album.year,
                      width: width, zoom: .spotifyAlbum(album))
        }
        .buttonStyle(.plain)
    }
}

struct SpotifyArtistCard: View {
    let artist: SpotifyArtist
    var width: CGFloat = 112

    var body: some View {
        NavigationLink(value: Route.spotifyArtist(artist)) {
            VStack(spacing: 8) {
                ArtworkView(artwork: artist.artwork, size: width, circle: true)
                    .zoomSource(.spotifyArtist(artist), shape: RoundedRectangle(cornerRadius: width / 2))
                Text(artist.name)
                    .font(.scaled(.subheadline).weight(.medium))
                    .lineLimit(1)
            }
            .frame(width: width)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

extension View {
    /// El aviso breve de `SpotifyActions`, sobre el mini reproductor.
    func spotifyNotice() -> some View { modifier(SpotifyNotice()) }
}

private struct SpotifyNotice: ViewModifier {
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let notice = app.spotify.notice {
                Text(notice)
                    .font(.scaled(.subheadline))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .glassEffect(in: .rect(cornerRadius: 20))
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
    }
}
