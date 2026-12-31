import KodaCore
import SwiftUI

/// La pestaña Spotify: su Inicio y su búsqueda.
struct SpotifyHomeView: View {
    @Environment(AppModel.self) private var app
    @State private var query = ""
    @State private var results: SpotifySearchResults?
    @State private var searchError: String?
    @State private var showsDevices = false

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Group {
            if app.spotifyAuth.isConnected { connected } else { invitation }
        }
        .navigationTitle("Spotify")
    }

    private var invitation: some View {
        ContentUnavailableView {
            Label("Conecta Spotify", systemImage: "waveform.circle")
        } description: {
            Text("El DJ con voz, tus altavoces y dispositivos, y tu biblioteca de Spotify. Necesita una cuenta Premium.")
        } actions: {
            Button("Conectar") { app.open(.spotifyAccount) }
                .buttonStyle(.borderedProminent)
        }
    }

    private var connected: some View {
        ScrollView {
            if trimmed.isEmpty {
                home
            } else {
                found
            }
        }
        .searchable(text: $query, prompt: "Canciones, artistas, álbumes…")
        #if os(iOS)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Cuenta de Spotify", systemImage: "gearshape") { app.open(.spotifyAccount) }
            }
        }
        #endif
        .sheet(isPresented: $showsDevices) { SpotifyDevicesSheet().appEnvironment(app) }
        .spotifyNotice()
        .refreshable {
            try? await app.spotify.loadDevices(force: true)
            await app.spotifyCatalogue.refresh(force: true)
        }
        .task {
            await app.spotifyCatalogue.refresh()
            app.spotifyPlayback.prepare(app.spotifyCatalogue.recent, limit: 4)
        }
        .task(id: trimmed) { await search() }
    }

    // MARK: Inicio

    @ViewBuilder
    private var home: some View {
        let catalogue = app.spotifyCatalogue
        LazyVStack(alignment: .leading, spacing: 30) {
            SpotifyDJCard()
            SpotifyDevicesShelf { showsDevices = true }
            SpotifyQuickGrid()
            if !catalogue.recent.isEmpty {
                SpotifyColumnsShelf(title: "Escuchado recientemente", tracks: unique(catalogue.recent))
            }
            if !catalogue.playlists.isEmpty {
                ShelfView(title: "Tus playlists", seeAll: .spotifyLibrary) {
                    ForEach(catalogue.playlists.prefix(20)) { SpotifyPlaylistCard(playlist: $0) }
                }
            }
            if catalogue.artists.count >= 3 {
                ShelfView(title: "Tus artistas") {
                    ForEach(catalogue.artists) { SpotifyArtistCard(artist: $0) }
                }
            }
            if !catalogue.albums.isEmpty {
                ShelfView(title: "Tus álbumes", seeAll: .spotifyLibrary) {
                    ForEach(catalogue.albums.prefix(20)) { SpotifyAlbumCard(album: $0) }
                }
            }
            if let error = catalogue.lastError, catalogue.playlists.isEmpty, catalogue.liked.isEmpty {
                ContentUnavailableView {
                    Label("No se pudo cargar", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(error)
                } actions: {
                    Button("Reintentar") { Task { await catalogue.refresh(force: true) } }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 28)
    }

    /// Spotify apunta cada escucha: la misma canción repetida sale una sola vez.
    private func unique(_ tracks: [SpotifyTrack]) -> [SpotifyTrack] {
        var seen = Set<String>()
        return tracks.filter { seen.insert($0.id).inserted }
    }

    // MARK: Buscar

    @ViewBuilder
    private var found: some View {
        if let results, !results.isEmpty {
            LazyVStack(alignment: .leading, spacing: 28) {
                if !results.tracks.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        SectionHeader(title: "Canciones")
                        ForEach(Array(results.tracks.enumerated()), id: \.element.id) { index, track in
                            SpotifyRow(track: track) { app.spotify.play(results.tracks, at: index) }
                        }
                    }
                    .padding(.horizontal, 20)
                }
                if !results.artists.isEmpty {
                    ShelfView(title: "Artistas") { ForEach(results.artists) { SpotifyArtistCard(artist: $0) } }
                }
                if !results.albums.isEmpty {
                    ShelfView(title: "Álbumes") { ForEach(results.albums) { SpotifyAlbumCard(album: $0) } }
                }
                if !results.playlists.isEmpty {
                    ShelfView(title: "Playlists") { ForEach(results.playlists) { SpotifyPlaylistCard(playlist: $0) } }
                }
            }
            .padding(.vertical, 12)
        } else if let searchError {
            ContentUnavailableView("No se pudo buscar", systemImage: "wifi.exclamationmark", description: Text(searchError))
                .padding(.top, 60)
        } else if results != nil {
            ContentUnavailableView.search(text: trimmed)
                .padding(.top, 60)
        } else {
            SongListSkeleton()
        }
    }

    private func search() async {
        let text = trimmed
        searchError = nil
        guard !text.isEmpty else { return results = nil }
        // Mientras se escribe no se pregunta por cada letra; lo anterior sigue a la vista.
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return }
        do {
            let answer = try await app.spotifyAPI.search(text)
            guard !Task.isCancelled, trimmed == text else { return }
            results = answer
            app.spotifyPlayback.prepare(answer.tracks, limit: 2)
        } catch {
            guard !Task.isCancelled, trimmed == text else { return }
            results = nil
            searchError = error.localizedDescription
        }
    }
}

/// Los accesos directos de arriba, de dos en dos, como en la app de Spotify.
struct SpotifyQuickGrid: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let playlists = app.spotifyCatalogue.playlists.prefix(7)
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
            NavigationLink(value: Route.spotifyLiked) {
                tile("Me gusta") { SpotifyLikedCover(size: 56, cornerRadius: 0) }
            }
            ForEach(playlists) { playlist in
                NavigationLink(value: Route.spotifyPlaylist(playlist)) {
                    tile(playlist.name) { ArtworkView(artwork: playlist.artwork, size: 56, cornerRadius: 0) }
                }
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 20)
    }

    private func tile<Cover: View>(_ title: String, @ViewBuilder cover: () -> Cover) -> some View {
        HStack(spacing: 10) {
            cover()
            Text(title)
                .font(.scaled(.footnote).weight(.semibold))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .frame(height: 56)
        .background(.quaternary)
        .clipShape(.rect(cornerRadius: 10, style: .continuous))
        .contentShape(.rect)
    }
}

/// Dónde puede sonar la música, con lo que suena en cada sitio: un toque la lleva allí.
struct SpotifyDevicesShelf: View {
    let showAll: () -> Void
    @Environment(AppModel.self) private var app
    @Environment(Player.self) private var player
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let remote = app.remoteSession
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Escuchar en")
                .padding(.horizontal, 20)
            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    card("Este iPhone", icon: "iphone", playing: remote == nil ? here : nil) {
                        if remote != nil {
                            app.spotify.bringHere()
                        } else if player.current != nil || app.spotifyDJ?.isActive == true {
                            app.isNowPlayingPresented = true
                        }
                    }
                    if let tv = app.tv, tv.isChosen {
                        card(tv.deviceName, icon: "tv", playing: tv.stateTitle.isEmpty ? "Conectada" : tv.stateTitle, action: showAll)
                    }
                    // El que suena puede no estar todavía en la lista de Spotify.
                    if let speaker, !app.spotify.devices.contains(where: { $0.id == speaker.deviceId }) {
                        card(speaker.deviceName, icon: "hifispeaker.fill", playing: speaker.stateTitle) { app.isNowPlayingPresented = true }
                    }
                    ForEach(app.spotify.devices) { device in
                        let isPlaying = speaker?.deviceId == device.id
                        card(device.name, icon: Self.icon(device.type), playing: isPlaying ? speaker?.stateTitle : nil) {
                            if isPlaying { app.isNowPlayingPresented = true } else { move(to: device) }
                        }
                    }
                    card("Más", icon: "ellipsis", playing: nil, action: showAll)
                }
            }
            .scrollIndicators(.hidden)
            .contentMargins(.horizontal, 20, for: .scrollContent)
            .disabled(app.spotify.isMoving)
        }
        // También al volver de Rustify o de la app del altavoz.
        .task(id: scenePhase) {
            if scenePhase == .active { try? await app.spotify.loadDevices() }
        }
    }

    private var speaker: SpotifyExternalSessionController? { app.spotifyExternal.flatMap { $0.isActive ? $0 : nil } }

    /// Lo que suena en este iPhone: con el reproductor de Spotify o con el de mus.
    private var here: String {
        if let dj = app.spotifyDJ, dj.isActive { return dj.stateTitle.isEmpty ? dj.sourceName : dj.stateTitle }
        return player.current?.title ?? "Listo"
    }

    private static func icon(_ type: String) -> String {
        switch type.lowercased() {
        case "computer": "desktopcomputer"
        case "smartphone": "iphone"
        case "tablet": "ipad"
        case "tv", "castvideo", "stb": "tv"
        default: "hifispeaker"
        }
    }

    private func move(to device: SpotifyDevice) {
        Task {
            do { try await app.spotify.move(to: device) } catch is CancellationError {} catch { app.spotify.say(error.localizedDescription) }
        }
    }

    private func card(_ name: String, icon: String, playing: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Image(systemName: icon)
                    .font(.scaled(.title3))
                    .foregroundStyle(playing == nil ? Color.secondary : Color.accentColor)
                    .frame(height: 26)
                Text(name)
                    .font(.scaled(.subheadline).weight(.semibold))
                    .lineLimit(1)
                Text(playing ?? " ")
                    .font(.scaled(.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: 128, alignment: .leading)
            .padding(12)
            .background(.quaternary, in: .rect(cornerRadius: 16, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }
}

/// Todo lo guardado en Spotify.
struct SpotifyLibraryView: View {
    private enum Kind: String, CaseIterable, Identifiable {
        case playlists = "Playlists", albums = "Álbumes", artists = "Artistas"
        var id: Self { self }
    }

    @Environment(AppModel.self) private var app
    @State private var kind = Kind.playlists

    var body: some View {
        let catalogue = app.spotifyCatalogue
        List {
            Picker("Mostrar", selection: $kind) {
                ForEach(Kind.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            switch kind {
            case .playlists:
                NavigationLink(value: Route.spotifyLiked) {
                    row("Canciones que te gustan", catalogue.likedTotal.map { "\($0) canciones" }) {
                        SpotifyLikedCover(size: 56, cornerRadius: 8)
                    }
                }
                ForEach(catalogue.playlists) { playlist in
                    NavigationLink(value: Route.spotifyPlaylist(playlist)) {
                        row(playlist.name, playlist.detail) { ArtworkView(artwork: playlist.artwork, size: 56, cornerRadius: 8) }
                    }
                }
            case .albums:
                ForEach(catalogue.albums) { album in
                    NavigationLink(value: Route.spotifyAlbum(album)) {
                        row(album.name, album.artistLine) { ArtworkView(artwork: album.artwork, size: 56, cornerRadius: 8) }
                    }
                }
            case .artists:
                ForEach(catalogue.artists) { artist in
                    NavigationLink(value: Route.spotifyArtist(artist)) {
                        row(artist.name, nil) { ArtworkView(artwork: artist.artwork, size: 56, circle: true) }
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Tu biblioteca")
        .refreshable { await catalogue.refresh(force: true) }
        .task { await catalogue.refresh() }
    }

    private func row<Cover: View>(_ title: String, _ subtitle: String?, @ViewBuilder cover: () -> Cover) -> some View {
        HStack(spacing: 12) {
            cover()
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.scaled(.body)).lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.scaled(.subheadline)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }
}

/// El DJ: con la voz de Spotify, o solo canciones en el motor de mus (con tu Smart Crop y tu AutoMix).
struct SpotifyDJCard: View {
    @Environment(AppModel.self) private var app
    @Environment(Player.self) private var player
    @State private var isStartingSongs = false

    /// Con una tele elegida, el DJ suena en ella, como todo lo demás.
    private var tv: TVSession? { app.tv.flatMap { $0.isChosen ? $0 : nil } }
    private var dj: SpotifyWebDJController? { app.spotifyDJ }
    private var isOn: Bool { tv?.isDJ ?? (dj?.isDJ == true) }
    private var isStarting: Bool { isStartingSongs || (tv == nil && dj?.isStarting == true) }

    var body: some View {
        HStack(spacing: 14) {
            Button(action: open) {
                HStack(spacing: 14) {
                    cover
                    VStack(alignment: .leading, spacing: 3) {
                        Text("DJ de Spotify").font(.scaled(.headline))
                        Text(line)
                            .font(.scaled(.subheadline))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(isStarting)
            Menu("Opciones del DJ", systemImage: "ellipsis") { options }
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(.quaternary, in: .rect(cornerRadius: 20, style: .continuous))
        .padding(.horizontal, 20)
        .task { dj?.preload() }
    }

    private var cover: some View {
        ZStack {
            if isOn, tv == nil, let artwork = dj?.artwork {
                ArtworkView(artwork: artwork, size: 64, cornerRadius: 12)
            } else {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(LinearGradient(colors: [.green, .teal, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 64, height: 64)
                if isStarting {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: "waveform")
                        .font(.scaled(.title2).weight(.semibold))
                        .foregroundStyle(.white)
                        .symbolEffect(.variableColor.iterative, options: .repeat(.continuous), isActive: isOn)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private var line: String {
        if let tv {
            if let message = tv.remote.message { return message }
            return tv.isDJ ? "\(tv.stateTitle) · \(tv.stateArtist)" : "Con voz, en \(tv.deviceName)"
        }
        if isStarting { return "Preparando tu sesión…" }
        if isOn, let dj, !dj.stateTitle.isEmpty { return "\(dj.stateTitle) · \(dj.stateArtist)" }
        return "Tu música, con la voz de Spotify"
    }

    @ViewBuilder
    private var options: some View {
        if isOn, tv == nil {
            Button("Detener el DJ", systemImage: "stop.fill") { dj?.stop() }
        }
        Button("Solo canciones, sin voz", systemImage: "music.note.list") { startSongs() }
        ForEach(app.spotify.devices) { device in
            Button("DJ en \(device.name)", systemImage: "hifispeaker") {
                Task {
                    do { try await app.playDJOnDevice(device) } catch { app.spotify.say(error.localizedDescription) }
                }
            }
        }
    }

    /// Sonando, la tarjeta abre el reproductor; si no, arranca el DJ.
    private func open() {
        if isOn { return app.isNowPlayingPresented = true }
        if let tv { return tv.startDJ() }
        guard let dj else { return startSongs() }
        Task {
            await dj.start()
            if !dj.isActive, let error = dj.lastError { app.spotify.say(error) }
        }
    }

    private func startSongs() {
        isStartingSongs = true
        Task {
            defer { isStartingSongs = false }
            do {
                if try await !app.spotifyPlayback.playDJ(player: player) {
                    app.spotify.say("Spotify no deja leer la lista del DJ a otras apps: suena una mezcla de tus Me gusta.")
                }
            } catch SpotifyError.cancelled {
                // Otra orden mandó mientras tanto.
            } catch {
                app.spotify.say(error.localizedDescription)
            }
        }
    }
}
