import KodaCore
import SwiftUI

/// El catalogo de Spotify dentro de Koda (lo bueno de mus): cuenta, dispositivos
/// del ecosistema (Connect/Alexa), el DJ de Spotify y las playlists propias.
/// El audio suena por el motor de YouTube de Koda; en un dispositivo externo
/// manda directamente la Web API de Spotify.
struct SpotifyView: View {
    @Environment(AppModel.self) private var app
    @Environment(Player.self) private var player
    @State private var playlists: [SpotifyPlaylist] = []
    @State private var devices: [SpotifyDevice] = []
    @State private var liked: [SpotifyTrack] = []
    @State private var query = ""
    @State private var results: [SpotifyTrack] = []
    @State private var isLoading = false
    @State private var message: String?

    private var auth: SpotifyAuth { app.spotifyAuth }
    private var api: SpotifyAPIClient { app.spotifyAPI }
    private var playback: SpotifyPlayback { app.spotifyPlayback }

    var body: some View {
        List {
            if auth.isConnected {
                connectedSections
            } else {
                connectSection
            }
            if let message {
                Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Spotify")
        .task { await load() }
        .refreshable { await load() }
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
                        await load()
                    } catch {
                        message = "No se pudo conectar: \(error.localizedDescription)"
                    }
                }
            } label: {
                Label("Conectar Spotify", systemImage: "waveform.circle")
            }
            .disabled(auth.clientId.isEmpty)
        } header: {
            Text("Tu cuenta")
        } footer: {
            Text("Crea una app en developer.spotify.com con el redirect \(SpotifyAuth.redirectURI) y pega aqui su Client ID. El token se guarda en el Keychain de este iPhone; nada tuyo sale a ningun servidor.")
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
                auth.disconnect()
                playlists = []; devices = []; liked = []
            } label: {
                Label("Desconectar", systemImage: "xmark.circle")
            }
        } header: {
            Text("Cuenta")
        }

        Section {
            Button {
                Task { await playDJHere() }
            } label: {
                Label("DJ de Spotify aqui", systemImage: "mic.circle.fill")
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
            Text(isLoading ? "Trabajando…" : "La sesion oficial del DJ de Spotify, sonando en el motor de Koda o en el dispositivo elegido. Nunca suena YouTube en el DJ de un dispositivo externo: lo lleva Spotify.")
        }

        Section {
            if devices.isEmpty {
                Text("Sin dispositivos activos").foregroundStyle(.secondary)
            }
            ForEach(devices) { device in
                Button {
                    Task { await transferOrTrack(device) }
                } label: {
                    HStack {
                        Image(systemName: device.type == "Speaker" ? "speaker.wave.2" : "iphone")
                        Text(device.name)
                        Spacer()
                        if device.isActive { Text("Sonando aqui").font(.caption).foregroundStyle(.secondary) }
                        if device.isActive == false { Text("Tocar ahi").font(.caption).foregroundStyle(.tint) }
                    }
                }
            }
        } header: {
            Text("Dispositivos (Connect / Alexa)")
        }

        Section {
            NavigationLink {
                SpotifyTrackListView(title: "Me gusta", tracks: liked, playback: playback, player: player)
            } label: {
                Label("Me gusta (\(liked.count))", systemImage: "heart.fill")
            }
            ForEach(playlists) { playlist in
                NavigationLink {
                    SpotifyPlaylistDetailView(playlist: playlist)
                } label: {
                    Label(playlist.name, systemImage: "music.note.list")
                }
            }
            if playlists.isEmpty && !isLoading {
                Text("Sin playlists cargadas").foregroundStyle(.secondary)
            }
        } header: {
            Text("Tu catalogo")
        }

        Section {
            HStack {
                TextField("Buscar en Spotify", text: $query)
                    .autocorrectionDisabled()
                    .onSubmit { Task { await search() } }
                Button("Buscar") { Task { await search() } }
                    .disabled(query.isEmpty)
            }
            ForEach(results) { track in
                Button {
                    Task { await playOne(track) }
                } label: {
                    SpotifyTrackRow(track: track)
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text("Busqueda")
        }
    }

    private func load() async {
        guard auth.isConnected else { return }
        isLoading = true
        defer { isLoading = false }
        if let loaded = try? await api.myPlaylists() { playlists = loaded }
        if let loaded = try? await api.devices() { devices = loaded }
        if let loaded = try? await api.likedTracks() { liked = loaded }
    }

    private func search() async {
        guard auth.isConnected, !query.isEmpty else { return }
        results = (try? await api.searchTracks(query)) ?? []
    }

    private func playOne(_ track: SpotifyTrack) async {
        message = "Resolviendo en YouTube Music…"
        if await playback.playTracks([track], player: player) {
            message = nil
        } else {
            message = "Sin version en YouTube para «\(track.title)»."
        }
    }

    private func playDJHere() async {
        message = "Arrancando la sesion del DJ…"
        do {
            let count = try await playback.playDJ(player: player)
            message = "DJ de Spotify sonando (\(count) canciones)."
        } catch {
            message = "El DJ no arranco: \(error.localizedDescription)"
        }
    }

    private func playDJ(on device: SpotifyDevice) async {
        do {
            try await playback.playDJ(onDevice: device.id)
            message = "DJ de Spotify en \(device.name)."
        } catch {
            message = "No se pudo iniciar el DJ en \(device.name): \(error.localizedDescription)"
        }
    }

    private func transferOrTrack(_ device: SpotifyDevice) async {
        do {
            if device.isActive {
                try await playback.transfer(to: device.id)
                message = "La sesion sigue en \(device.name)."
            } else {
                try await playback.transfer(to: device.id)
                message = "Pasado a \(device.name). Pulsa Play ahi o aqui para seguir."
                await load()
            }
        } catch {
            message = "No se pudo pasar a \(device.name): \(error.localizedDescription)"
        }
    }
}

private struct SpotifyTrackRow: View {
    let track: SpotifyTrack

    var body: some View {
        HStack(spacing: 10) {
            if let url = track.artworkURL {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        Color.gray.opacity(0.25)
                    }
                }
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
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
    }

    static func format(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }
}

/// Lista de pistas del catalogo (Me gusta): tocar una la reproduce aqui
/// resolviendo su cola en YouTube Music.
struct SpotifyTrackListView: View {
    let title: String
    let tracks: [SpotifyTrack]
    let playback: SpotifyPlayback
    let player: Player
    @State private var message: String?

    var body: some View {
        List {
            ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                Button {
                    Task {
                        message = "Resolviendo…"
                        let ok = await playback.playTracks(tracks, player: player, startIndex: index)
                        message = ok ? nil : "Sin version en YouTube para esa cancion."
                    }
                } label: {
                    SpotifyTrackRow(track: track)
                }
                .buttonStyle(.plain)
            }
            if let message {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(title)
    }
}

/// Detalle de una playlist de Spotify: reproducir aqui (resuelto), en un
/// dispositivo del ecosistema, o descargar el grupo entero para offline.
struct SpotifyPlaylistDetailView: View {
    let playlist: SpotifyPlaylist
    @Environment(AppModel.self) private var app
    @Environment(Player.self) private var player
    @State private var tracks: [SpotifyTrack] = []
    @State private var devices: [SpotifyDevice] = []
    @State private var message: String?
    @State private var isWorking = false

    var body: some View {
        List {
            Section {
                Button {
                    Task { await playHere(from: 0) }
                } label: {
                    Label("Reproducir aqui", systemImage: "play.circle.fill")
                }
                .disabled(tracks.isEmpty || isWorking)
                Button {
                    Task { await downloadAll() }
                } label: {
                    Label("Descargar para escuchar sin conexion", systemImage: "arrow.down.circle")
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
                if let message { Text(message) }
            }

            Section {
                ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                    Button {
                        Task { await playHere(from: index) }
                    } label: {
                        SpotifyTrackRow(track: track)
                    }
                    .buttonStyle(.plain)
                    .disabled(isWorking)
                }
                if tracks.isEmpty && !isWorking {
                    Text("Cargando pistas…").foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(playlist.name)
        .task { await load() }
    }

    private func load() async {
        isWorking = true
        defer { isWorking = false }
        tracks = (try? await app.spotifyAPI.playlistTracks(id: playlist.id)) ?? []
        devices = (try? await app.spotifyAPI.devices()) ?? []
    }

    private func playHere(from index: Int) async {
        isWorking = true
        defer { isWorking = false }
        message = "Resolviendo en YouTube Music…"
        let ok = await app.spotifyPlayback.playTracks(tracks, player: player, startIndex: index)
        message = ok ? nil : "Sin versiones en YouTube para esta playlist."
    }

    private func playOn(_ device: SpotifyDevice) async {
        do {
            try await app.spotifyPlayback.playPlaylistOnDevice(playlist, deviceId: device.id)
            message = "Sonando en \(device.name)."
        } catch {
            message = "No se pudo reproducir en \(device.name): \(error.localizedDescription)"
        }
    }

    private func downloadAll() async {
        isWorking = true
        defer { isWorking = false }
        message = "Descargando el grupo…"
        let songs = await app.spotifyPlayback.resolveQueue(tracks)
        guard !songs.isEmpty else {
            message = "Sin versiones descargables en YouTube para esta playlist."
            return
        }
        app.downloads.download(songs)
        message = "\(songs.count) canciones en cola de descarga."
    }
}

/// Tus playlists de Spotify en el Home de Koda: la misma estanteria y las
/// mismas tarjetas que el resto de Home; solo aparece conectado y con listas.
struct SpotifyPlaylistsShelf: View {
    @Environment(AppModel.self) private var app
    @State private var playlists: [SpotifyPlaylist] = []

    var body: some View {
        Group {
            if !playlists.isEmpty {
                ShelfView(title: "Tus playlists de Spotify", strapline: "Spotify Premium") {
                    ForEach(playlists) { playlist in
                        NavigationLink {
                            SpotifyPlaylistDetailView(playlist: playlist)
                        } label: {
                            CoverCard(artwork: playlist.artwork, title: playlist.name,
                                      subtitle: playlist.detail ?? "", width: 140)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .task { playlists = (try? await app.spotifyAPI.myPlaylists()) ?? [] }
    }
}
