import KodaCore
import SwiftUI

/// Lo que se puede hacer con la música de Spotify desde cualquiera de sus pantallas, y cómo va:
/// qué canción está arrancando, qué listas se están descargando y el último aviso. Vive en
/// `AppModel`, así una descarga sigue su curso al salir de la página que la pidió.
@MainActor
@Observable
final class SpotifyActions {
    struct DownloadJob: Equatable {
        var done: Int
        var total: Int
        var fraction: Double { total > 0 ? Double(done) / Double(total) : 0 }
    }

    @ObservationIgnored weak var app: AppModel?
    /// La canción tocada que aún no suena: su fila lo enseña.
    private(set) var startingID: String?
    /// Descargas en marcha, por el uri de su lista.
    private(set) var downloads: [String: DownloadJob] = [:]
    /// Un aviso breve al pie de las pantallas de Spotify.
    private(set) var notice: String?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    func say(_ text: String) {
        withAnimation(.smooth) { notice = text }
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            withAnimation(.smooth) { self?.notice = nil }
        }
    }

    // MARK: Reproducir

    /// Suena desde `index` donde esté la música: aquí, en la tele o en el dispositivo de Spotify.
    func play(_ tracks: [SpotifyTrack], at index: Int = 0, context: String? = nil, shuffled: Bool = false) {
        guard let app, tracks.indices.contains(index) else { return }
        let starting = tracks[index].id
        startingID = starting
        Task {
            defer { if startingID == starting { startingID = nil } }
            do {
                let started: Bool
                if !shuffled {
                    started = try await app.playSpotifyTracks(tracks, startIndex: index, contextUri: context)
                } else if app.spotifyExternal?.isActive == true {
                    started = try await app.playSpotifyTracks(tracks.shuffled())
                } else {
                    started = await app.spotifyPlayback.playTracks(tracks, player: app.player, shuffled: true)
                }
                // Otro toque manda ya: este no tiene nada que decir.
                guard !started, startingID == starting else { return }
                guard app.spotifyPlayback.lastResolveError == nil else {
                    return say("YouTube no responde ahora mismo. Prueba en un momento.")
                }
                // No está en YouTube Music: la toca Spotify, que sí la tiene, y no otra parecida.
                guard let dj = app.spotifyDJ, app.tv?.isChosen != true else {
                    return say("No hay versión de «\(tracks[index].title)» en YouTube Music.")
                }
                say("«\(tracks[index].title)» no está en YouTube Music: suena con Spotify.")
                await dj.start(.songs(tracks[index...].map(\.uri)), title: "Spotify")
                if let error = dj.lastError, !dj.isActive { say(error) }
            } catch {
                say(error.localizedDescription)
            }
        }
    }

    /// Una lista que Spotify no deja leer a otras apps: la toca su propio reproductor, aquí o en
    /// el dispositivo donde esté la música.
    func playInSpotify(context: String, title: String) {
        guard let app else { return }
        Task {
            if let device = app.spotifyExternal, device.isActive {
                do {
                    try await app.sendToDevice(deviceId: device.deviceId, name: device.deviceName, contextUri: context)
                } catch {
                    say(error.localizedDescription)
                }
            } else if let dj = app.spotifyDJ {
                await dj.start(context: context, title: title)
                if let error = dj.lastError, !dj.isActive { say(error) }
            }
        }
    }

    private func withSong(_ track: SpotifyTrack, _ use: @escaping @MainActor (AppModel, Song) -> Void) {
        guard let app else { return }
        Task {
            guard let song = await app.spotifyPlayback.resolve(track) else {
                return say("No hay versión de «\(track.title)» en YouTube Music.")
            }
            use(app, song)
        }
    }

    func addToQueue(_ track: SpotifyTrack, next: Bool = false) {
        if let device = app?.spotifyExternal, device.isActive {
            Task { say(await device.addToQueue(track) ? "Añadida a la cola de \(device.deviceName)." : "No se pudo añadir a la cola.") }
            return
        }
        withSong(track) { app, song in
            if next { app.player.playNext([song]) } else { app.player.addToQueue([song]) }
            self.say(next ? "Sonará a continuación." : "Añadida a la cola.")
        }
    }

    func startRadio(_ track: SpotifyTrack) {
        withSong(track) { app, song in
            app.spotifyPlayback.willPlay?()
            app.player.startRadio(from: song)
        }
    }

    func addToPlaylist(_ track: SpotifyTrack) {
        withSong(track) { app, song in app.addToPlaylist([song]) }
    }

    func download(_ track: SpotifyTrack) {
        withSong(track) { app, song in app.downloads.download([song]) }
    }

    // MARK: Dónde suena

    /// Los dispositivos de la cuenta, sin este iPhone.
    private(set) var devices: [SpotifyDevice] = []
    private(set) var isMoving = false
    @ObservationIgnored private var devicesAt = Date.distantPast

    func loadDevices(force: Bool = false) async throws {
        guard let app, app.spotifyAuth.isConnected, force || Date().timeIntervalSince(devicesAt) > 20 else { return }
        devicesAt = Date()
        let found = try await app.spotifyAPI.devices().filter { !SpotifyWebDJController.isThisPhone($0.name) }
        if found != devices { devices = found }
    }

    /// Lleva la música a un dispositivo: lo que suena aquí, en su mismo segundo y con lo que venía
    /// detrás. Si no está en Spotify se dice: arrancar allí otra cosa sería la canción equivocada.
    /// Sin nada sonando aquí, va la sesión que Spotify ya tenía.
    func move(to device: SpotifyDevice) async throws {
        guard let app, !isMoving else { return }
        isMoving = true
        defer { isMoving = false }
        if !app.nowPlayingExternalActive, let current = app.player.current, app.player.wantsToPlay || !device.isActive {
            guard let first = try await app.spotifyPlayback.identify(current) else {
                throw SpotifyError.notInSpotify(current.title)
            }
            let rest = await app.spotifyPlayback.identify(app.player.upcoming.prefix(12).map(\.song))
            // Mientras se buscaba pudo cambiar la canción.
            guard app.player.current?.id == current.id else { throw CancellationError() }
            try await app.sendToDevice(deviceId: device.id, name: device.name, uris: ([first] + rest).map { "spotify:track:\($0)" },
                                       positionMs: Int(app.player.position() * 1000))
        } else {
            try await app.transferToDevice(deviceId: device.id, name: device.name)
        }
        devicesAt = .distantPast
    }

    /// La música vuelve a este iPhone: lo que sonaba allí, donde iba. En el reproductor de mus si
    /// está en YouTube Music; si no (y el DJ, que solo lo tiene Spotify), en el de Spotify.
    func bringHere() {
        guard let app else { return }
        if let tv = app.tv, tv.isChosen {
            tv.bringHere()
        } else if let device = app.spotifyExternal, device.isActive {
            guard !isMoving else { return }
            isMoving = true
            Task {
                defer { isMoving = false }
                let context = device.contextUri
                let isDJ = context == SpotifyPlayback.djContextURI
                let tracks = isDJ ? [] : await device.upcomingTracks()
                if !tracks.isEmpty, await app.spotifyPlayback.playTracks(tracks, player: app.player, position: { device.position() }) { return }
                // Mientras se buscaba pudo mandar otra cosa.
                guard device.isActive else { return }
                await app.spotifyDJ?.start(.session(context: context), title: isDJ ? "DJ de Spotify" : "Spotify")
                if let dj = app.spotifyDJ, !dj.isActive { say(dj.lastError ?? "No se pudo traer la música a este iPhone.") }
            }
        } else if app.spotifyDJ?.isActive != true {
            app.player.resume()
        }
    }

    // MARK: Me gusta

    func toggleLike(_ track: SpotifyTrack) {
        guard let app else { return }
        let liked = !app.spotifyCatalogue.isLiked(track.id)
        app.spotifyCatalogue.noteLiked(track, liked)
        Task {
            do {
                try await app.spotifyAPI.setTrackLiked(track.id, liked: liked)
            } catch {
                app.spotifyCatalogue.noteLiked(track, !liked)
                say(error.localizedDescription)
            }
        }
    }

    // MARK: Descargar una lista

    /// Descarga la lista y deja su copia en Biblioteca, que se escucha sin conexión.
    func download(_ tracks: [SpotifyTrack], uri: String, name: String) {
        guard let app, !tracks.isEmpty, downloads[uri] == nil else { return }
        downloads[uri] = DownloadJob(done: 0, total: tracks.count)
        let profile = app.roster.activeID
        Task {
            app.downloads.beginBatch()
            defer {
                app.downloads.endBatch()
                downloads[uri] = nil
            }
            var songs: [Song] = []
            var index = 0
            while index < tracks.count {
                let slice = Array(tracks[index..<min(index + 25, tracks.count)])
                let found = await app.spotifyPlayback.resolveQueueConcurrent(slice)
                if !found.isEmpty {
                    app.downloads.download(found)
                    app.downloads.updateStored(found)
                    songs += found
                }
                index += slice.count
                downloads[uri]?.done = index
            }
            guard !songs.isEmpty else {
                return say("No se pudo descargar «\(name)». Prueba en un momento.")
            }
            let missing = tracks.count - songs.count
            let source = uri.replacingOccurrences(of: "spotify:playlist:", with: "spotify-playlist:")
            let exists = app.library.userPlaylists.contains { $0.sourceId == source }
            // Con canciones sin encontrar no se encoge una copia que ya estaba entera; y si se
            // cambió de perfil a mitad de camino, la copia no aterriza en el otro.
            if !exists || missing == 0, app.roster.activeID == profile {
                app.library.upsertUserPlaylist(sourceId: source, named: name, songs: songs)
            }
            keepExtras(of: songs.filter { app.downloads.state(of: $0) == .downloaded }, app: app)
            say(missing == 0 ? "«\(name)» se está descargando. La tienes en Biblioteca."
                : "«\(name)» se está descargando. \(missing) canciones no están en YouTube Music.")
        }
    }

    /// Letra y portada de lo que ya estaba descargado; lo nuevo las guarda al terminar.
    private func keepExtras(of songs: [Song], app: AppModel) {
        guard !songs.isEmpty else { return }
        let client = app.lyrics
        let sources = app.settings.lyricsSources
        Task.detached(priority: .utility) {
            for song in songs {
                if let artwork = song.artwork { _ = await ImagePipeline.shared.persist(artwork: artwork) }
                _ = await client.lyrics(for: song, sources: sources)
            }
        }
    }
}
