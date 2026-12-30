import KodaCore
import SwiftUI

/// Una playlist, un álbum o Me gusta de Spotify, con el aspecto de las páginas de mus: se abre
/// con lo último guardado y se pone al día sin vaciarse.
struct SpotifyCollectionView: View {
    enum Source: Hashable {
        case playlist(SpotifyPlaylist)
        case album(SpotifyAlbum)
        case liked
    }

    let source: Source

    @Environment(AppModel.self) private var app
    @Environment(Downloads.self) private var downloads
    @State private var page: SpotifyTrackPage?
    @State private var failure: String?
    /// Spotify no deja leer esta lista a otras apps: solo la toca su reproductor.
    @State private var isRestricted = false
    @State private var palette = PaletteModel()

    private var tracks: [SpotifyTrack] {
        if case .liked = source { return app.spotifyCatalogue.liked }
        return page?.tracks ?? []
    }

    private var title: String {
        switch source {
        case .playlist(let playlist): playlist.name
        case .album(let album): page?.album?.name ?? album.name
        case .liked: "Canciones que te gustan"
        }
    }

    private var artwork: Artwork? {
        switch source {
        case .playlist(let playlist): playlist.artwork
        case .album(let album): album.artwork ?? page?.album?.artwork
        case .liked: nil
        }
    }

    private var byline: String? {
        switch source {
        case .playlist(let playlist): playlist.detail
        case .album(let album): album.artistLine.isEmpty ? page?.album?.artistLine : album.artistLine
        case .liked: app.spotifyAuth.accountName.isEmpty ? nil : app.spotifyAuth.accountName
        }
    }

    private var uri: String? {
        switch source {
        case .playlist(let playlist): playlist.uri
        case .album(let album): album.uri
        case .liked: nil
        }
    }

    private var isAlbum: Bool { if case .album = source { true } else { false } }
    private var isLiked: Bool { if case .liked = source { true } else { false } }

    private var detail: String? {
        guard !tracks.isEmpty else { return nil }
        let count = isLiked ? max(tracks.count, app.spotifyCatalogue.likedTotal ?? 0) : tracks.count
        var parts = [count == 1 ? "1 canción" : "\(count) canciones"]
        // Me gusta puede no estar entera todavía: su duración diría menos de la que es.
        if !isLiked {
            let minutes = Int(tracks.reduce(0) { $0 + $1.duration } / 60)
            parts.append(minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min")
        }
        if isAlbum, let year = page?.album?.year { parts.insert(year, at: 0) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 14) {
                    if isLiked {
                        SpotifyLikedCover(size: 220, cornerRadius: 14)
                            .shadow(color: .black.opacity(0.25), radius: 24, y: 12)
                            .padding(.top, 8)
                    }
                    CollectionHeader(artwork: artwork, title: title, byline: byline, detail: detail,
                                     accent: palette.palette.accent, showsArtwork: !isLiked,
                                     play: { play(shuffled: false) }, shuffle: { play(shuffled: true) })
                        .disabled(tracks.isEmpty && !isRestricted)
                }
                songs
            }
            .padding(.bottom, 32)
        }
        .background { ArtworkGlow(palette: palette.palette) }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .revealsTitle(title, after: 320)
        #if os(iOS)
        .toolbar { toolbar }
        #endif
        .spotifyNotice()
        .refreshable { await load(force: true) }
        .task { await palette.load(artwork) }
        .task { await load() }
    }

    @ViewBuilder
    private var songs: some View {
        if !tracks.isEmpty {
            LazyVStack(spacing: 0) {
                ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                    SpotifyRow(track: track, number: isAlbum ? index + 1 : nil) {
                        app.spotify.play(tracks, at: index, context: uri)
                    }
                }
            }
            .padding(.horizontal, 20)
        } else if isRestricted {
            ContentUnavailableView("Solo en el reproductor de Spotify", systemImage: "waveform",
                                   description: Text("Spotify no deja que otras apps vean las canciones de esta playlist. Pulsa Play y sonará con su reproductor."))
        } else if let failure {
            ContentUnavailableView {
                Label("No se pudo cargar", systemImage: "wifi.exclamationmark")
            } description: {
                Text(failure)
            } actions: {
                Button("Reintentar") { Task { await load(force: true) } }
                    .buttonStyle(.borderedProminent)
            }
        } else if page == nil && !(isLiked && app.spotifyCatalogue.isLoaded) {
            SongListSkeleton()
        } else {
            ContentUnavailableView("Sin canciones", systemImage: "music.note")
        }
    }

    #if os(iOS)
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if !tracks.isEmpty {
            ToolbarItem(placement: .topBarTrailing) { downloadButton }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu("Más", systemImage: "ellipsis") {
                if let artists = page?.album?.artists {
                    ForEach(artists, id: \.id) { artist in
                        Button("Ir a \(artist.name)", systemImage: "music.mic") {
                            app.open(.spotifyArtist(SpotifyArtist(id: artist.id, name: artist.name)))
                        }
                    }
                }
                if let uri, app.spotifyDJ != nil, app.remoteSession == nil {
                    Button("Reproducir con Spotify", systemImage: "waveform") {
                        app.spotify.playInSpotify(context: uri, title: title)
                    }
                }
                if let link {
                    ShareLink(item: link) { Label("Compartir", systemImage: "square.and.arrow.up") }
                }
            }
        }
    }
    #endif

    private var link: URL? {
        guard let uri else { return URL(string: "https://open.spotify.com/collection/tracks") }
        return URL(string: "https://open.spotify.com/" + uri.replacingOccurrences(of: "spotify:", with: "").replacingOccurrences(of: ":", with: "/"))
    }

    @ViewBuilder
    private var downloadButton: some View {
        let key = uri ?? "spotify:collection"
        if let job = app.spotify.downloads[key] {
            DownloadProgressRing(progress: job.fraction, lineWidth: 2.5)
                .frame(width: 20, height: 20)
                .padding(8)
        } else {
            // Se corta en la primera que falte, así que una lista larga sin descargar no cuesta nada.
            let isHeld = tracks.allSatisfy { track in
                app.spotifyPlayback.knownSong(for: track).map { downloads.state(of: $0) == .downloaded } ?? false
            }
            Button(isHeld ? "Descargada" : "Descargar", systemImage: isHeld ? "arrow.down.circle.fill" : "arrow.down.circle") {
                app.spotify.download(tracks, uri: key, name: title)
            }
            .disabled(isHeld)
        }
    }

    private func play(shuffled: Bool) {
        if tracks.isEmpty {
            if isRestricted, let uri { app.spotify.playInSpotify(context: uri, title: title) }
            return
        }
        app.spotify.play(tracks, context: uri, shuffled: shuffled)
    }

    // MARK: Cargar

    private func load(force: Bool = false) async {
        let catalogue = app.spotifyCatalogue
        failure = nil
        if case .liked = source {
            app.spotifyPlayback.prepare(tracks)
            do { try await catalogue.loadAllLiked() } catch { report(error) }
            return
        }
        if page == nil {
            page = switch source {
            case .playlist(let playlist): await catalogue.savedTracks(playlist: playlist.id)
            case .album(let album): await catalogue.savedAlbum(album.id)
            case .liked: nil
            }
        }
        if let page {
            app.spotifyPlayback.prepare(page.tracks)
            if page.isFresh, !force { return }
        }
        do {
            let fresh: SpotifyTrackPage
            switch source {
            case .playlist(let playlist): fresh = try await catalogue.loadTracks(playlist: playlist.id)
            case .album(let album): fresh = try await catalogue.loadAlbum(album.id)
            case .liked: return
            }
            let changed = fresh.tracks != page?.tracks
            page = fresh
            isRestricted = false
            if changed { app.spotifyPlayback.prepare(fresh.tracks) }
            if artwork != nil { await palette.load(artwork) }
        } catch {
            report(error)
        }
    }

    /// Con canciones ya en pantalla un fallo al ponerse al día no molesta: se queda lo guardado.
    private func report(_ error: Error) {
        guard !(error is CancellationError), (error as? URLError)?.code != .cancelled, tracks.isEmpty else { return }
        if case .http(let code, _)? = error as? SpotifyError, code == 403 || code == 404, case .playlist = source {
            isRestricted = true
        } else {
            failure = error.localizedDescription
        }
    }
}

/// Un artista de Spotify: sus canciones y sus discos.
struct SpotifyArtistView: View {
    let artist: SpotifyArtist

    @Environment(AppModel.self) private var app
    @State private var page: SpotifyArtistPage?
    @State private var failure: String?
    @State private var palette = PaletteModel()

    private var portrait: Artwork? { page?.artist.artwork ?? artist.artwork }

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                VStack(spacing: 14) {
                    ArtworkView(artwork: portrait, size: 220, circle: true)
                        .shadow(color: .black.opacity(0.25), radius: 24, y: 12)
                    Text(artist.name)
                        .font(.scaled(.largeTitle).bold())
                        .multilineTextAlignment(.center)
                    PlayShuffleButtons(play: { play(shuffled: false) }, shuffle: { play(shuffled: true) })
                        .disabled(page?.songs.isEmpty != false)
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                content
            }
            .padding(.bottom, 32)
        }
        .background { ArtworkGlow(palette: palette.palette) }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .revealsTitle(artist.name, after: 280)
        .spotifyNotice()
        .task { await load() }
        .task(id: portrait) { await palette.load(portrait) }
    }

    @ViewBuilder
    private var content: some View {
        if let page {
            if !page.songs.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    SectionHeader(title: "Canciones")
                    ForEach(Array(page.songs.enumerated()), id: \.offset) { index, track in
                        SpotifyRow(track: track) { app.spotify.play(page.songs, at: index) }
                    }
                }
                .padding(.horizontal, 20)
            }
            shelf("Álbumes", page.albums.filter { $0.kind != "single" })
            shelf("Sencillos y EP", page.albums.filter { $0.kind == "single" })
            if page.songs.isEmpty, page.albums.isEmpty {
                ContentUnavailableView("Nada por aquí", systemImage: "music.mic")
            }
        } else if let failure {
            ContentUnavailableView {
                Label("No se pudo cargar", systemImage: "wifi.exclamationmark")
            } description: {
                Text(failure)
            } actions: {
                Button("Reintentar") { Task { await load() } }
                    .buttonStyle(.borderedProminent)
            }
        } else {
            SongListSkeleton(rows: 6)
        }
    }

    @ViewBuilder
    private func shelf(_ title: String, _ albums: [SpotifyAlbum]) -> some View {
        if !albums.isEmpty {
            ShelfView(title: title) {
                ForEach(albums) { SpotifyAlbumCard(album: $0, showsArtist: false) }
            }
        }
    }

    private func play(shuffled: Bool) {
        guard let songs = page?.songs, !songs.isEmpty else { return }
        app.spotify.play(songs, shuffled: shuffled)
    }

    private func load() async {
        failure = nil
        if page == nil { page = await app.spotifyCatalogue.savedArtist(artist.id) }
        if let page { app.spotifyPlayback.prepare(page.songs, limit: 4) }
        do {
            let isFirst = page == nil
            let fresh = try await app.spotifyCatalogue.loadArtist(artist.id, name: artist.name)
            page = fresh
            if isFirst { app.spotifyPlayback.prepare(fresh.songs, limit: 4) }
        } catch {
            if page == nil, !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                failure = error.localizedDescription
            }
        }
    }
}
