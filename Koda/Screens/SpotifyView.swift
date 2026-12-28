import KodaCore
import SwiftUI

/// El catálogo de Spotify dentro de Koda (lo bueno de mus): cuenta, dispositivos
/// del ecosistema (Connect/Alexa), el DJ de Spotify y las playlists propias.
/// El audio suena por el motor de YouTube de Koda; en un dispositivo externo
/// manda directamente la Web API de Spotify. El Home lee el mismo catálogo
/// compartido (SpotifyCatalogue en AppModel): playlists, Me gusta y reciente
/// viven alli junto al resto de Koda, no solo en esta pestana.
struct SpotifyView: View {
    @Environment(AppModel.self) private var app
    @Environment(Player.self) private var player
    @State private var devices: [SpotifyDevice] = []
    @State private var query = ""
    @State private var results: [SpotifyTrack] = []
    @State private var searchGeneration = 0
    @State private var isLoading = false
    @State private var message: String?

    private var auth: SpotifyAuth { app.spotifyAuth }
    private var api: SpotifyAPIClient { app.spotifyAPI }
    private var playback: SpotifyPlayback { app.spotifyPlayback }
    private var catalogue: SpotifyCatalogue { app.spotifyCatalogue }

    var body: some View {
        List {
            if let message {
                Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
            if auth.isConnected {
                connectedSections
            } else {
                connectSection
            }
        }
        .navigationTitle("Spotify")
        .task { await load() }
        .refreshable { await load(force: true) }
    }

    private var connectSection: some View {
        Section {
            TextField("Client ID de tu app de Spotify", text: Bindable(auth).clientId)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button {
                message = nil
                Task {
                    do {
                        try await auth.connect()
                        app.spotifyCatalogue.invalidate()
                        await load()
                    } catch {
                        message = error.localizedDescription
                    }
                }
            } label: {
                if auth.isConnecting {
                    Label("Conectando…", systemImage: "hourglass")
                } else {
                    Label("Conectar Spotify", systemImage: "waveform.circle")
                }
            }
            .disabled(auth.isConnecting || auth.clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } header: {
            Text("Tu cuenta")
        } footer: {
            Text("Crea una app en developer.spotify.com con el redirect \(SpotifyAuth.redirectURI) y pega aquí su Client ID. El token se guarda en el Keychain de este iPhone; nada tuyo sale a ningun servidor.")
        }
    }

    @ViewBuilder
    private var connectedSections: some View {
        Section {
            HStack {
                Image(systemName: "person.crop.circle.fill")
                Text(auth.accountName.isEmpty ? "Spotify Premium" : auth.accountName)
            }
            Button(role: .destructive) {
                app.spotifyDJ?.stop()
                app.spotifyExternal?.stop()
                auth.disconnect()
                app.spotifyCatalogue.invalidate()
                devices = []
            } label: {
                Label("Desconectar", systemImage: "xmark.circle")
            }
        } header: {
            Text("Cuenta")
        }

        if auth.needsClientId {
            Section {
                TextField("Client ID de tu app de Spotify", text: Bindable(auth).clientId)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            } header: {
                Text("Falta el Client ID")
            } footer: {
                Text("Pega el mismo Client ID de la app con la que conectaste: el proximo refresco lo guardara junto a tu sesión y dejara de fallar.")
            }
        }

        Section {
            Button {
                Task { await playWebDJ() }
            } label: {
                Label(djTitle, systemImage: "mic.circle.fill")
            }
            Button {
                Task { await playDJHere() }
            } label: {
                Label("DJ aquí (sin voz)", systemImage: "mic.circle.fill")
            }
            ForEach(devices) { device in
                Button {
                    Task { await playDJ(on: device) }
                } label: {
                    Label("DJ en \(device.name)", systemImage: "speaker.wave.2")
                }
            }
        } header: {
            Text("DJ")
        } footer: {
            Text(tv?.remote.message ?? (isLoading ? "Trabajando…" : "La sesión oficial del DJ de Spotify, sonando en el motor de mus o en el dispositivo elegido."))
        }

        Section {
            if devices.isEmpty {
                Text(isLoading ? "Buscando dispositivos…" : "Sin dispositivos activos").foregroundStyle(.secondary)
            }
            ForEach(devices) { device in
                Button {
                    Task { await transferOrTrack(device) }
                } label: {
                    HStack {
                        Image(systemName: device.type == "Speaker" ? "speaker.wave.2" : "iphone")
                        Text(device.name)
                        Spacer()
                        if device.isActive { Text("Sonando aquí").font(.caption).foregroundStyle(.secondary) }
                        if device.isActive == false { Text("Tocar ahi").font(.caption).foregroundStyle(.tint) }
                    }
                }
            }
        } header: {
            Text("Dispositivos (Connect / Alexa)")
        }

        Section {
            NavigationLink {
                SpotifyTrackListView(title: "Me gusta", tracks: catalogue.liked)
            } label: {
                Label("Me gusta (\(catalogue.liked.count))", systemImage: "heart.fill")
            }
            ForEach(catalogue.playlists) { playlist in
                // Destino directo: esta vista se abre desde Ajustes (sin el
                // registro de destinos de la antigua pestana). En el Home la
                // estanteria si usa Route.spotifyPlaylist con su stack.
                NavigationLink {
                    SpotifyPlaylistDetailView(playlist: playlist)
                } label: {
                    Label(playlist.name, systemImage: "music.note.list")
                }
            }
            if catalogue.playlists.isEmpty {
                Text(catalogue.isLoaded ? "Sin playlists" : "Cargando tu catálogo…").foregroundStyle(.secondary)
            }
        } header: {
            Text("Tu catálogo")
        }

        Section {
            HStack {
                TextField("Buscar en Spotify", text: $query)
                    .autocorrectionDisabled()
                    .onSubmit { Task { await search() } }
                Button("Buscar") { Task { await search() } }
                    .disabled(query.isEmpty)
            }
            ForEach(Array(results.enumerated()), id: \.offset) { _, track in
                Button {
                    Task { await playOne(track) }
                } label: {
                    SpotifyTrackRow(track: track)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    if app.spotifyExternal?.isActive == true, let ext = app.spotifyExternal {
                        Button("A\u{00f1}adir a la cola del dispositivo", systemImage: "text.badge.plus") {
                            Task { message = await ext.addToQueue(track) ? "Añadida a la cola de \(ext.deviceName.isEmpty ? "Spotify" : ext.deviceName)." : "No se pudo añadir a la cola." }
                        }
                    }
                }
            }
        } header: {
            Text("Búsqueda")
        }
    }

    private func load(force: Bool = false) async {
        guard auth.isConnected else { return }
        message = nil
        isLoading = true
        defer { isLoading = false }
        do {
            devices = try await api.devices()
        } catch {
            message = error.localizedDescription
        }
        await catalogue.refresh(force: force)
        if let errorText = catalogue.lastError, message == nil {
            message = errorText
        }
    }

    private func search() async {
        guard auth.isConnected, !query.isEmpty else { return }
        searchGeneration += 1
        let generation = searchGeneration
        do {
            let found = try await api.searchTracks(query)
            guard generation == searchGeneration else { return }
            results = found
        } catch {
            guard generation == searchGeneration else { return }
            results = []
            message = error.localizedDescription
        }
    }

    private func playOne(_ track: SpotifyTrack) async {
        message = "Resolviendo…"
        do {
            let ok = try await app.playSpotifyTracks([track])
            message = ok ? nil : "Sin versión en YouTube para «\(track.title)»." + (app.spotifyPlayback.lastResolveError.map { " (\($0))" } ?? "")
        } catch {
            message = error.localizedDescription
        }
    }

    /// Con una tele elegida, el DJ suena en ella, como todo lo demás.
    private var tv: TVSession? { app.tv.flatMap { $0.isChosen ? $0 : nil } }

    private var djTitle: String {
        if let tv { return "DJ en \(tv.deviceName)" }
        return app.spotifyDJ?.isActive == true ? "Detener DJ de aquí" : "DJ con voz aquí"
    }

    private func playWebDJ() async {
        if let tv {
            message = nil
            tv.startDJ()
            return
        }
        guard let dj = app.spotifyDJ else {
            message = "El DJ con voz aquí es solo en iPhone."
            return
        }
        if dj.isActive {
            dj.stop()
            message = "DJ detenido."
            return
        }
        message = "Arrancando el DJ con voz…"
        await dj.start()
        message = dj.lastError
    }

    private func playDJHere() async {
        message = "Arrancando la sesión del DJ…"
        do {
            try await playback.playDJ(player: player)
            message = "DJ de Spotify sonando."
        } catch {
            message = error.localizedDescription
        }
    }

    private func playDJ(on device: SpotifyDevice) async {
        do {
            try await app.playDJOnDevice(device)
            message = "DJ de Spotify en \(device.name)."
        } catch {
            message = error.localizedDescription
        }
    }

    private func transferOrTrack(_ device: SpotifyDevice) async {
        do {
            try await app.transferToDevice(deviceId: device.id, name: device.name)
            message = device.isActive ? "La sesión sigue en \(device.name)." : "Pasado a \(device.name)."
            await load()
        } catch {
            message = error.localizedDescription
        }
    }
}

private struct SpotifyTrackRow: View {
    let track: SpotifyTrack

    var body: some View {
        HStack(spacing: 10) {
            ArtworkView(artwork: track.artwork, size: 44, cornerRadius: 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).lineLimit(1)
                Text(track.artistLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if track.duration > 0 {
                Text(Self.format(track.duration)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(track.title), \(track.artistLine)")
    }

    static func format(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }
}

/// Lista de pistas del catálogo (Me gusta): tocar una la reproduce aquí
/// resolviendo su cola en YouTube Music.
struct SpotifyTrackListView: View {
    let title: String
    let tracks: [SpotifyTrack]
    @Environment(AppModel.self) private var app
    @State private var fullTracks: [SpotifyTrack]?
    @State private var message: String?

    private var effectiveTracks: [SpotifyTrack] { fullTracks ?? tracks }
    private var extActive: Bool { app.spotifyExternal?.isActive == true }

    var body: some View {
        List {
            if let message {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(Array(effectiveTracks.enumerated()), id: \.offset) { index, track in
                Button {
                    Task {
                        message = "Resolviendo…"
                        do {
                            let ok = try await app.playSpotifyTracks(effectiveTracks, startIndex: index)
                            message = ok ? nil : "Sin versión en YouTube para esa canción." + (app.spotifyPlayback.lastResolveError.map { " (\($0))" } ?? "")
                        } catch {
                            message = error.localizedDescription
                        }
                    }
                } label: {
                    SpotifyTrackRow(track: track)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    if extActive, let ext = app.spotifyExternal {
                        Button("Reproducir en \(ext.deviceName.isEmpty ? "Spotify" : ext.deviceName)", systemImage: "speaker.wave.2") {
                            Task { _ = try? await app.playSpotifyTracks(effectiveTracks, startIndex: index) }
                        }
                        Button("A\u{00f1}adir a la cola del dispositivo", systemImage: "text.badge.plus") {
                            Task { message = await ext.addToQueue(track) ? "Añadida a la cola de \(ext.deviceName.isEmpty ? "Spotify" : ext.deviceName)." : "No se pudo añadir a la cola." }
                        }
                    }
                }
            }
            if effectiveTracks.isEmpty {
                Text("Nada por aquí todavía.").foregroundStyle(.secondary)
            }
        }
        .navigationTitle(title)
        .task { await loadFull() }
    }

    /// La lista entera (el catálogo solo trae las primeras 200): al abrir se
    /// trae completa y se comparte con la estanteria del Home.
    private func loadFull() async {
        guard app.spotifyAuth.isConnected else { return }
        if let all = try? await app.spotifyAPI.likedTracks(maxPages: 0) {
            fullTracks = all
            app.spotifyCatalogue.setLiked(all)
        }
    }
}

/// Detalle de una playlist de Spotify: reproducir aquí (resuelto), en un
/// dispositivo del ecosistema, o descargar el grupo entero para offline.
struct SpotifyPlaylistDetailView: View {
    let playlist: SpotifyPlaylist
    @Environment(AppModel.self) private var app
    @Environment(Player.self) private var player
    @State private var tracks: [SpotifyTrack] = []
    @State private var devices: [SpotifyDevice] = []
    @State private var message: String?
    @State private var isWorking = false
    @State private var loadError: String?

    var body: some View {
        List {
            Section {
                Button {
                    Task { await playHere(from: 0) }
                } label: {
                    Label("Reproducir aquí", systemImage: "play.circle.fill")
                }
                .disabled(tracks.isEmpty || isWorking)
                Button {
                    Task { await downloadAll() }
                } label: {
                    Label("Descargar para escuchar sin conexión", systemImage: "arrow.down.circle")
                }
                .disabled(tracks.isEmpty || isWorking)
                ForEach(devices) { device in
                    Button {
                        Task { await playOn(device) }
                    } label: {
                        Label("En \(device.name)", systemImage: "speaker.wave.2")
                    }
                }
            } header: {
                Text(playlist.name)
            } footer: {
                if let message {
                    Text(message)
                } else if let total = playlist.trackCount, total != tracks.count, !tracks.isEmpty {
                    Text("\(tracks.count) de \(total) canciones")
                } else if devices.isEmpty && !tracks.isEmpty {
                    Text("Sin dispositivos Spotify detectados: reproduce algo en un dispositivo y vuelve a abrir esta playlist.")
                }
            }

            Section {
                ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                    Button {
                        Task { await playRow(from: index) }
                    } label: {
                        SpotifyTrackRow(track: track)
                    }
                    .buttonStyle(.plain)
                    .disabled(isWorking)
                    .contextMenu {
                        if app.spotifyExternal?.isActive == true, let ext = app.spotifyExternal {
                            Button("A\u{00f1}adir a la cola del dispositivo", systemImage: "text.badge.plus") {
                                Task { message = await ext.addToQueue(track) ? "Añadida a la cola de \(ext.deviceName.isEmpty ? "Spotify" : ext.deviceName)." : "No se pudo añadir a la cola." }
                            }
                        }
                    }
                }
                if tracks.isEmpty && !isWorking {
                    Text(loadError ?? "Sin pistas en esta playlist.").foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(playlist.name)
        .task { await load() }
    }

    private func load() async {
        isWorking = true
        defer { isWorking = false }
        do {
            tracks = try await app.spotifyAPI.playlistTracks(id: playlist.id, maxPages: 0)
        } catch {
            if case .http(403, _)? = error as? SpotifyError {
                loadError = "Spotify no deja listar las pistas de esta playlist con esta app. Puedes reproducirla en un dispositivo con los botones de arriba.\n" + error.localizedDescription
            } else {
                loadError = error.localizedDescription
            }
        }
        devices = (try? await app.spotifyAPI.devices()) ?? []
    }

    /// Fila tocada: si el ecosistema manda, va al dispositivo (contexto+offset); si no, local.
    private func playRow(from index: Int) async {
        isWorking = true
        defer { isWorking = false }
        message = "Resolviendo…"
        do {
            let ok = try await app.playSpotifyTracks(tracks, startIndex: index, contextUri: playlist.uri)
            message = ok ? nil : "Sin versiónes en YouTube para esta playlist." + (app.spotifyPlayback.lastResolveError.map { " (\($0))" } ?? "")
        } catch {
            message = error.localizedDescription
        }
    }

    private func playHere(from index: Int) async {
        isWorking = true
        defer { isWorking = false }
        message = "Resolviendo en YouTube Music…"
        let ok = await app.spotifyPlayback.playTracks(tracks, player: player, startIndex: index)
        message = ok ? nil : "Sin versiónes en YouTube para esta playlist." + (app.spotifyPlayback.lastResolveError.map { " (\($0))" } ?? "")
    }

    private func playOn(_ device: SpotifyDevice) async {
        do {
            try await app.sendToDevice(deviceId: device.id, name: device.name, contextUri: playlist.uri)
            message = "Sonando en \(device.name)."
        } catch {
            message = error.localizedDescription
        }
    }

    private func downloadAll() async {
        isWorking = true
        defer { isWorking = false }
        message = "Descargando el grupo…"
        let profileAtStart = app.roster.activeID
        app.downloads.beginBatch()
        defer { app.downloads.endBatch() }
        var allSongs: [Song] = []
        var queuedFresh = 0
        var index = 0
        let step = 25
        while index < tracks.count {
            let slice = Array(tracks[index..<min(index + step, tracks.count)])
            let songs = await app.spotifyPlayback.resolveQueueConcurrent(slice)
            if !songs.isEmpty {
                queuedFresh += Set(songs.filter { app.downloads.state(of: $0) == .none }.map(\.id)).count
                app.downloads.download(songs)
                app.downloads.updateStored(songs)
                allSongs.append(contentsOf: songs)
            }
            message = "Resueltas \(allSongs.count)/\(tracks.count) · en cola \(queuedFresh)"
            index += step
        }
        guard !allSongs.isEmpty else {
            let detail = app.spotifyPlayback.lastResolveError.map { " (\($0))" } ?? ""
            message = "Sin versiónes descargables en YouTube para esta playlist.\(detail)"
            return
        }
        // La playlist descargada queda en la galeria de playlists (Biblioteca):
        // crear o refrescar su copia local espejo de esta playlist de Spotify.
        // No depende de que los bytes terminen: la fila muestra el estado de
        // descarga en vivo y suena en cuanto cada canción este lista.
        let unresolvedEarly = tracks.count - allSongs.count
        let mirrorExists = app.library.userPlaylists.contains { $0.sourceId == "spotify-playlist:\(playlist.id)" }
        // En parcial por fallo transitorio no se encoge una copia ya buena a
        // medias (la primera descarga si crea la copia con lo resuelto). Y si
        // se cambio de perfil a mitad de camino, la copia no aterriza en otro perfil.
        if (!mirrorExists || unresolvedEarly == 0), app.roster.activeID == profileAtStart {
            app.library.upsertUserPlaylist(sourceId: "spotify-playlist:\(playlist.id)", named: playlist.name, songs: allSongs)
        }
        // Letras (y foto persistida) para lo que ya estaba descargado (lo nuevo
        // lo calienta el hook de Downloads al terminar cada canción). En segundo plano.
        let already = allSongs.filter { app.downloads.state(of: $0) == .downloaded }
        if !already.isEmpty {
            let client = app.lyrics
            let sources = app.settings.lyricsSources
            Task.detached(priority: .utility) {
                for song in already {
                    if let artwork = song.artwork {
                        _ = await ImagePipeline.shared.persist(artwork: artwork)
                    }
                    _ = await client.lyrics(for: song, sources: sources)
                }
            }
        }
        let unresolved = unresolvedEarly
        var finalMessage = queuedFresh > 0 ? "\(queuedFresh) canciones en cola de descarga." : "Esas canciones ya estaban descargadas."
        finalMessage += " Tambien en tu galeria de playlists."
        if unresolved > 0 {
            finalMessage += " Sin versión en YouTube: \(unresolved)"
            if let detail = app.spotifyPlayback.lastResolveError { finalMessage += " (\(detail))" }
            finalMessage += "."
        }
        message = finalMessage
    }
}

// MARK: - Home: Spotify junto al resto de Koda

/// Tarjeta del DJ de Spotify en el Home, como un elemento mas de Koda:
/// un toque y suena la sesión oficial en el motor de la app.
struct SpotifyDJCard: View {
    @Environment(AppModel.self) private var app
    @Environment(Player.self) private var player
    @State private var devices: [SpotifyDevice] = []
    @State private var note: String?
    @State private var isLoadingDevices = true

    /// El iPhone con la app de Spotify abierta (alternativa con voz externa).
    private var voiceTarget: SpotifyDevice? {
        devices.first { $0.type == "Smartphone" }
            ?? devices.first { $0.name.localizedCaseInsensitiveContains("iphone") }
    }

    private var dj: SpotifyWebDJController? { app.spotifyDJ }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                Task { await playMain() }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "mic.circle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(djTitle).font(.headline)
                        Text(djDetail)
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: dj?.isActive == true ? "stop.circle.fill" : "play.circle.fill")
                        .font(.title2).foregroundStyle(.tint)
                }
                .padding(14)
                .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            HStack(spacing: 14) {
                if voiceTarget == nil && isLoadingDevices {
                    ProgressView()
                } else if let target = voiceTarget {
                    Button("En tu Spotify (\(target.name))") {
                        Task { await playOnDevice(target) }
                    }
                    .font(.footnote)
                }
                Button("Solo canciones (sin voz)") {
                    Task { await playLocal() }
                }
                .font(.footnote)
                Spacer()
            }
            .padding(.horizontal, 4)
            if let note = tv?.remote.message ?? note {
                Text(note).font(.footnote).foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }
        }
        .padding(.horizontal, 20)
        .task {
            devices = (try? await app.spotifyAPI.devices()) ?? []
            isLoadingDevices = false
            dj?.preload()
        }
    }

    /// Con una tele elegida, el DJ suena en ella, como todo lo demás.
    private var tv: TVSession? { app.tv.flatMap { $0.isChosen ? $0 : nil } }

    private var djTitle: String {
        if let tv { return tv.isDJ ? "DJ sonando en \(tv.deviceName)" : "DJ de Spotify" }
        return dj?.isActive == true ? "DJ sonando aquí" : "DJ de Spotify"
    }

    private var djDetail: String {
        if let tv { return tv.isDJ ? "\(tv.stateTitle) — \(tv.stateArtist)" : "Con voz, en \(tv.deviceName)" }
        guard let dj, dj.isActive else { return "Con voz, aquí en mus" }
        return "\(dj.stateTitle) — \(dj.stateArtist)"
    }

    private func playMain() async {
        if let tv {
            note = nil
            tv.startDJ()
            return
        }
        guard let dj else {
            await playLocal()
            return
        }
        if dj.isActive {
            dj.stop()
            note = nil
            return
        }
        note = "Arrancando el DJ con voz…"
        await dj.start()
        note = dj.lastError
    }

    private func playOnDevice(_ target: SpotifyDevice) async {
        do {
            try await app.playDJOnDevice(target)
            note = "DJ con voz en \(target.name) (app Spotify)."
        } catch {
            note = error.localizedDescription
        }
    }

    private func playLocal() async {
        note = "Arrancando…"
        do {
            try await app.spotifyPlayback.playDJ(player: player)
            note = "DJ sonando aquí (sin voz: son canciones resueltas)."
        } catch {
            note = error.localizedDescription
        }
    }
}

/// Tus playlists de Spotify en el Home de Koda, con hueco reservado mientras
/// carga (sin saltos de layout). Lee el catálogo compartido de AppModel.
struct SpotifyPlaylistsShelf: View {
    @Environment(AppModel.self) private var app
    @Environment(Player.self) private var player
    @State private var note: String?

    var body: some View {
        let catalogue = app.spotifyCatalogue
        VStack(alignment: .leading, spacing: 4) {
            Group {
            if !catalogue.playlists.isEmpty {
                ShelfView(title: "Tus playlists de Spotify", strapline: "Spotify Premium") {
                    ForEach(catalogue.playlists) { playlist in
                        NavigationLink(value: Route.spotifyPlaylist(playlist)) {
                            CoverCard(artwork: playlist.artwork, title: playlist.name,
                                      subtitle: subtitle(of: playlist), width: 140,
                                      zoom: .spotifyPlaylist(playlist))
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if let ext = app.spotifyExternal, ext.isActive {
                                Button("Reproducir en \(ext.deviceName.isEmpty ? "Spotify" : ext.deviceName)", systemImage: "speaker.wave.2") {
                                    Task { await playOnExternal(playlist, ext) }
                                }
                            }
                            Button("Reproducir aquí", systemImage: "play.circle.fill") {
                                Task { await playHereNow(playlist) }
                            }
                        }
                    }
                }
            } else if !catalogue.isLoaded {
                ShelfView(title: "Tus playlists de Spotify") {
                    ForEach(0..<4, id: \.self) { _ in
                        CoverCard(artwork: nil, title: "Playlist", subtitle: "", width: 140)
                    }
                }
                .loadingPlaceholder()
            } else if let errorText = catalogue.lastError {
                Text(errorText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
            }
            }
            if let note {
                Text(note).font(.footnote).foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
            }
        }
        .task { await catalogue.refresh() }
    }

    private func subtitle(of playlist: SpotifyPlaylist) -> String? {
        var parts: [String] = []
        if let count = playlist.trackCount, count > 0 { parts.append("\(count) canciones") }
        if let detail = playlist.detail, !detail.isEmpty { parts.append(detail) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func playOnExternal(_ playlist: SpotifyPlaylist, _ ext: SpotifyExternalSessionController) async {
        do {
            try await app.sendToDevice(deviceId: ext.deviceId, name: ext.deviceName, contextUri: playlist.uri)
            note = "Sonando en \(ext.deviceName.isEmpty ? "Spotify" : ext.deviceName)."
        } catch {
            note = error.localizedDescription
        }
    }

    private func playHereNow(_ playlist: SpotifyPlaylist) async {
        note = "Resolviendo…"
        do {
            let tracks = try await app.spotifyAPI.playlistTracks(id: playlist.id, maxPages: 0)
            let ok = await app.spotifyPlayback.playTracks(tracks, player: player)
            note = ok ? nil : "Sin versiónes en YouTube para esta playlist." + (app.spotifyPlayback.lastResolveError.map { " (\($0))" } ?? "")
        } catch {
            note = error.localizedDescription
        }
    }
}

/// Tus canciones favoritas de Spotify en el Home: tocar una suena aquí con
/// el resto de Me gusta en cola, resolviendo en YouTube Music.
struct SpotifyLikedShelf: View {
    @Environment(AppModel.self) private var app
    @State private var note: String?

    var body: some View {
        let liked = app.spotifyCatalogue.liked
        VStack(alignment: .leading, spacing: 4) {
            Group {
                if liked.isEmpty && !app.spotifyCatalogue.isLoaded {
                    ShelfView(title: "Me gusta de Spotify") {
                        ForEach(0..<4, id: \.self) { _ in
                            CoverCard(artwork: nil, title: "Canción", subtitle: "", width: 140)
                        }
                    }
                    .loadingPlaceholder()
                } else if let errorText = app.spotifyCatalogue.lastError {
                    Text(errorText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 20)
                } else if !liked.isEmpty {
                    ShelfView(title: "Me gusta de Spotify", strapline: "\(liked.count) canciones") {
                        ForEach(Array(liked.enumerated()), id: \.offset) { index, track in
                            Button {
                                Task {
                                    do {
                                        let ok = try await app.playSpotifyTracks(liked, startIndex: index)
                                        note = ok ? nil : "Sin versión en YouTube para esa canción." + (app.spotifyPlayback.lastResolveError.map { " (\($0))" } ?? "")
                                    } catch {
                                        note = error.localizedDescription
                                    }
                                }
                            } label: {
                                CoverCard(artwork: track.artwork, title: track.title, subtitle: track.artistLine, width: 140)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                if app.spotifyExternal?.isActive == true, let ext = app.spotifyExternal {
                                    Button("A\u{00f1}adir a la cola del dispositivo", systemImage: "text.badge.plus") {
                                        Task { note = await ext.addToQueue(track) ? "Añadida a la cola de \(ext.deviceName.isEmpty ? "Spotify" : ext.deviceName)." : "No se pudo añadir a la cola." }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if let note {
                Text(note).font(.footnote).foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
            }
        }
        .task { await app.spotifyCatalogue.refresh() }
    }
}

/// Lo escuchado ultimamente en Spotify (tambien en Alexa/Connect), en el Home.
struct SpotifyRecentShelf: View {
    @Environment(AppModel.self) private var app
    @State private var note: String?

    var body: some View {
        let recent = app.spotifyCatalogue.recent
        VStack(alignment: .leading, spacing: 4) {
            Group {
                if recent.isEmpty && !app.spotifyCatalogue.isLoaded {
                    ShelfView(title: "Escuchado en Spotify") {
                        ForEach(0..<4, id: \.self) { _ in
                            CoverCard(artwork: nil, title: "Canción", subtitle: "", width: 140)
                        }
                    }
                    .loadingPlaceholder()
                } else if let errorText = app.spotifyCatalogue.lastError {
                    Text(errorText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 20)
                } else if !recent.isEmpty {
                    ShelfView(title: "Escuchado en Spotify") {
                        ForEach(Array(recent.enumerated()), id: \.offset) { index, track in
                            Button {
                                Task {
                                    do {
                                        let ok = try await app.playSpotifyTracks(recent, startIndex: index)
                                        note = ok ? nil : "Sin versión en YouTube para esa canción." + (app.spotifyPlayback.lastResolveError.map { " (\($0))" } ?? "")
                                    } catch {
                                        note = error.localizedDescription
                                    }
                                }
                            } label: {
                                CoverCard(artwork: track.artwork, title: track.title, subtitle: track.artistLine, width: 140)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                if app.spotifyExternal?.isActive == true, let ext = app.spotifyExternal {
                                    Button("A\u{00f1}adir a la cola del dispositivo", systemImage: "text.badge.plus") {
                                        Task { note = await ext.addToQueue(track) ? "Añadida a la cola de \(ext.deviceName.isEmpty ? "Spotify" : ext.deviceName)." : "No se pudo añadir a la cola." }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if let note {
                Text(note).font(.footnote).foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
            }
        }
        .task { await app.spotifyCatalogue.refresh() }
    }
}

/// "Escuchar en" dentro del reproductor, como en mus: este iPhone (Koda),
/// lo que suena en Spotify ahora mismo, la salida del sistema (AirPlay) y
/// los dispositivos Spotify (Alexa/Connect). Tocar un dispositivo manda la
/// canción actual si vino del catálogo de Spotify (con su posicion).
struct SpotifyDevicesSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var devices: [SpotifyDevice] = []
    @State private var spotifyNow: SpotifyPlaybackState?
    @State private var message: String?
    @State private var isWorking = false
    @State private var isLoadingDevices = true

    private var localTrackId: String? { app.spotifyPlayback.spotifyTrackID(for: player.current) }
    private var ext: SpotifyExternalSessionController? { app.spotifyExternal?.isActive == true ? app.spotifyExternal : nil }

    var body: some View {
        NavigationStack {
            List {
                if let message {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    Button {
                        if let tv = app.tv, tv.isChosen {
                            tv.bringHere()
                        } else if let ext {
                            ext.stop(pauseDevice: true)
                            player.resume()
                        } else if let dj = app.spotifyDJ, dj.isActive {
                            dj.stop()
                            player.resume()
                        }
                        dismiss()
                    } label: {
                        deviceRow(icon: "iphone", title: "Este iPhone (mus)",
                                  subtitle: player.current.map { "\($0.title) — \($0.artistLine)" } ?? "Nada sonando en mus",
                                  badge: player.wantsToPlay && app.remoteSession == nil && app.spotifyDJ?.isActive != true ? "SONANDO" : nil)
                    }
                    .buttonStyle(.plain)
                    if let dj = app.spotifyDJ, dj.isActive {
                        HStack(spacing: 12) {
                            Image(systemName: "mic.circle.fill").foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Este iPhone (DJ de Spotify)").lineLimit(1)
                                Text("\(dj.stateTitle) — \(dj.stateArtist)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Text("SONANDO").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                            Button("Detener") { dj.stop() }
                            .padding(.horizontal, 10).frame(minHeight: 44)
                                .font(.caption.weight(.semibold))
                        }
                    }
                    if let ext {
                        HStack(spacing: 12) {
                            Image(systemName: "speaker.wave.2").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(ext.deviceName.isEmpty ? "Dispositivo Spotify" : ext.deviceName).lineLimit(1)
                                Text("\(ext.stateTitle) — \(ext.stateArtist)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Text(ext.isPaused ? "PAUSADO" : "SONANDO").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                            Button("Detener") { ext.stop() }
                            .padding(.horizontal, 10).frame(minHeight: 44)
                                .font(.caption.weight(.semibold))
                        }
                    }
                    HStack(spacing: 12) {
                        Image(systemName: "airplayaudio").foregroundStyle(.secondary)
                        Text("AirPlay / Bluetooth (sistema)")
                        Spacer()
                        AirPlayButton()
                            .frame(width: 44, height: 32)
                    }
                } header: {
                    Text("Escuchar en")
                }

                if let tv = app.tv {
                    Section {
                        TVRows(session: tv) { dismiss() }
                    } header: {
                        Text("Tele")
                    }
                }

                if ext == nil, let spot = spotifyNow {
                    Section {
                        HStack(spacing: 12) {
                            Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(spot.deviceName.isEmpty ? "Dispositivo Spotify" : spot.deviceName).lineLimit(1)
                                Text("\(spot.title) — \(spot.artistLine)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Text(spot.isPlaying ? "SONANDO" : "PAUSADO").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("Spotify ahora")
                    }
                }

                if app.spotifyAuth.isConnected {
                Section {
                    if devices.isEmpty {
                        if isLoadingDevices {
                            ProgressView().frame(maxWidth: .infinity, alignment: .center)
                        } else {
                            Text("Sin dispositivos Spotify. Reproduce algo en tu Alexa una vez y vuelve a abrir esta lista.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(devices) { device in
                        Button {
                            Task { await playThere(device) }
                        } label: {
                            deviceRow(icon: device.type == "Speaker" ? "speaker.wave.2" : "iphone",
                                      title: device.name,
                                      subtitle: device.type.isEmpty ? nil : device.type,
                                      badge: device.isActive ? "ACTIVO" : nil)
                        }
                        .buttonStyle(.plain)
                        .disabled(isWorking)
                    }
                } header: {
                    Text("Dispositivos Spotify (Alexa / Connect)")
                }
                }

                if app.spotifyAuth.isConnected, player.current != nil && localTrackId == nil {
                    Text("Esta canción no es de Spotify: tocar un dispositivo mueve la sesión de Spotify alli (sigue lo que sonaba en Spotify).")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .tvPairing(app.tv) { dismiss() }
            .navigationTitle("Escuchar en")
            .task { await load() }
            .refreshable { await load() }
        }
    }

    private func deviceRow(icon: String, title: String, subtitle: String?, badge: String?) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).lineLimit(1)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if let badge {
                Text(badge).font(.caption2.weight(.bold)).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }

    private func load() async {
        guard app.spotifyAuth.isConnected else { return }
        do {
            // El dispositivo SDK del DJ no es fila: ya tiene la suya arriba
            // ("Este iPhone (DJ...)"); tocarlo aquí transferia y el pause async
            // de stop() podia pausar la sesión recien adoptada.
            devices = try await app.spotifyAPI.devices().filter { $0.name != "mus DJ" && $0.name != "Koda DJ" }
        } catch {
            message = error.localizedDescription
        }
        spotifyNow = try? await app.spotifyAPI.currentlyPlaying()
        await app.refreshExternalOnForeground()
        isLoadingDevices = false
    }

    private func playThere(_ device: SpotifyDevice) async {
        isWorking = true
        defer { isWorking = false }
        do {
            if device.isActive || localTrackId == nil {
                // La sesión de Spotify continua en ese dispositivo (mus).
                try await app.transferToDevice(deviceId: device.id, name: device.name)
            } else if let trackId = localTrackId {
                // Esta canción concreta, en su posicion.
                try await app.sendToDevice(deviceId: device.id, name: device.name,
                                           uris: ["spotify:track:\(trackId)"],
                                           positionMs: Int(player.position() * 1000))
            }
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }
}
