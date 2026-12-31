import Foundation
import KodaCore
import MediaPlayer
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// La sesión de Spotify cuando suena FUERA (Alexa/Echo por Connect, o la app
/// de Spotify), reflejada en el reproductor de Koda como en mus: misma puerta
/// que el DJ web (`externalSessionOwnsNowPlaying` + `externalCommandHandler`
/// del Player), pero alimentada por REST (`/me/player` cada 5 s, 10 s pausado;
/// interpolacion entre sondeos). Es observadora: nunca arranca ni para la
/// reproduccion externa por su cuenta salvo peticion expresa del usuario
/// (transportes, "Detener", o ceder cuando Koda suena). Al sonar una canción
/// de Koda, la detiene y pausa el dispositivo (AppModel.onSongStarted).
/// El arbitro es AppModel: activar esto detiene el DJ web antes de reclamar.
@MainActor
@Observable
final class SpotifyExternalSessionController {
    private(set) var isActive = false
    private(set) var deviceId = ""
    private(set) var deviceName = ""
    private(set) var trackId = ""
    /// Contexto (playlist/album) del que viene la reproduccion, si lo hay: con el
    /// se puede saltar a un tema concreto de la cola dentro de su contexto.
    private(set) var contextUri: String?
    private(set) var stateTitle = ""
    private(set) var stateArtist = ""
    private(set) var albumTitle: String?
    private(set) var artworkURL: URL?
    private(set) var isPaused = true
    private(set) var durationMs: Double = 0
    private(set) var shuffleOn = false
    private(set) var repeatState = "off"
    private(set) var volumePercent: Int?
    /// Me gusta de la canción actual (nil = aun sin saber).
    private(set) var currentTrackLiked: Bool?
    /// Cola del dispositivo, bajo demanda (solo cuando el panel la pide).
    private(set) var queueCurrentlyPlaying: SpotifyTrack?
    private(set) var queueTracks: [SpotifyTrack] = []
    private(set) var queueNote: String?
    var lastError: String?

    /// Paleta de la portada externa (tinte/progreso/mesh la siguen).
    let palette = PaletteModel()

    private let auth: SpotifyAuth
    private let api: SpotifyAPIClient
    private let player: Player

    /// Referencia debil al DJ web para la exclusion mutua (la pone AppModel).
    weak var webDJ: SpotifyWebDJController?
    /// mus en la tele: tambien cede cuando esto empieza.
    weak var tv: TVSession?

    private var pollTask: Task<Void, Never>?
    private var volumeTask: Task<Void, Never>?
    private var volumeGeneration = 0
    private var likedFetchInFlight = false
    private var queueWanted = false
    /// Generacion de sesión: lo en vuelo de una sesión anterior no pisa la nueva.
    private var sessionGeneration = 0
    private var adoptionInFlight = false
    /// Recién mandada la música, Spotify aún contesta unos segundos con el aparato anterior: hasta
    /// que confirme este (o venza el plazo) lo que diga de otros no cuenta.
    @ObservationIgnored private var settlingUntil = Date.distantPast
    private var isSettling: Bool { Date() < settlingUntil }
    /// Dónde se enseñan los fallos: una orden que se pierde en silencio parece un botón roto.
    @ObservationIgnored var report: ((String) -> Void)?
    @ObservationIgnored private var progressMs: Double = 0
    @ObservationIgnored private var fetchedAt: Date = .distantPast
    private var emptyPolls = 0
    private var lastArtworkImage: PlatformImage?

    init(auth: SpotifyAuth, api: SpotifyAPIClient, player: Player) {
        self.auth = auth
        self.api = api
        self.player = player
    }

    var artwork: Artwork? { artworkURL.map { Artwork(url: $0) } }
    var durationSec: Double { durationMs / 1000 }

    /// Posicion interpolada entre sondeos (como el ancla del Player).
    func position(at date: Date = Date()) -> TimeInterval {
        let base = progressMs / 1000
        let advanced = isPaused ? 0 : date.timeIntervalSince(fetchedAt)
        let value = base + advanced
        return durationSec > 0 ? min(value, durationSec) : value
    }

    // MARK: Activacion

    /// Empieza a reflejar la sesión de `deviceId` (ya sonando o recien enviada).
    /// `confirmed`: Spotify ya dijo que suena ahí; si no, se acaba de mandar y tarda en saberse.
    func begin(deviceId: String, name: String = "", confirmed: Bool = false) {
        // Sin pausar Spotify: la sesión es la misma que ya suena en el otro aparato.
        webDJ?.stop(pausingSpotify: false)
        tv?.stop()
        sessionGeneration += 1
        resetSessionState()
        self.deviceId = deviceId
        if !name.isEmpty { deviceName = name }
        settlingUntil = confirmed ? .distantPast : Date().addingTimeInterval(10)
        player.externalSessionOwnsNowPlaying = true
        player.externalCommandHandler = { [weak self] command in
            self?.handle(command) ?? false
        }
        player.pause(from: "Spotify en dispositivo")
        isActive = true
        // Lock normal desde ya: publicar limpia cualquier animada local residual
        // (Smart Crop de la canción anterior) hasta que llegue el primer sondeo.
        publishNowPlaying()
        emptyPolls = 0
        startPolling()
    }

    /// Ya mandando a este mismo aparato: refrescar sin resetear la sesión
    /// (sin flicker de portada/cola/like y sin perder lo ya cargado).
    func adopt(deviceId: String, name: String = "") {
        if isActive && self.deviceId == deviceId {
            if !name.isEmpty { deviceName = name }
            settlingUntil = Date().addingTimeInterval(10)
            Task { await refreshSoon() }
            if queueWanted {
                Task { await refreshQueue() }
            }
        } else {
            begin(deviceId: deviceId, name: name)
        }
    }

    /// Deja de reflejar. Con `pauseDevice`, tambien pausa el aparato (al volver a Koda).
    func stop(pauseDevice: Bool = false) {
        guard isActive else { return }
        isActive = false
        sessionGeneration += 1
        pollTask?.cancel()
        pollTask = nil
        volumeTask?.cancel()
        volumeTask = nil
        if pauseDevice, !deviceId.isEmpty {
            let api = self.api
            let target = deviceId
            Task { try? await api.pause(deviceId: target) }
        }
        player.externalCommandHandler = nil
        player.externalSessionOwnsNowPlaying = false
        resetSessionState()
    }

    /// Campos de sesión a cero (al parar y al empezar otra sobre la misma).
    private func resetSessionState() {
        deviceId = ""
        deviceName = ""
        trackId = ""
        contextUri = nil
        stateTitle = ""
        stateArtist = ""
        albumTitle = nil
        artworkURL = nil
        lastArtworkImage = nil
        durationMs = 0
        progressMs = 0
        fetchedAt = .distantPast
        isPaused = true
        shuffleOn = false
        repeatState = "off"
        volumePercent = nil
        currentTrackLiked = nil
        queueCurrentlyPlaying = nil
        queueTracks = []
        queueNote = nil
        queueWanted = false
        likedFetchInFlight = false
        volumeGeneration += 1
        volumeTask?.cancel()
        volumeTask = nil
        palette.reset()
        lastError = nil
    }

    /// Adopcion al volver a la app: si Spotify ya suena fuera, se refleja.
    /// Nunca sobre una canción local sonando, ni sobre el DJ web, ni su propio device.
    func refreshFromSystem() async {
        guard !isActive, !adoptionInFlight, webDJ?.isActive != true, webDJ?.isStarting != true,
              auth.isConnected, !player.wantsToPlay, tv?.isChosen != true else { return }
        adoptionInFlight = true
        defer { adoptionInFlight = false }
        guard let state = try? await api.currentlyPlaying(), state.isPlaying,
              !state.deviceId.isEmpty, !SpotifyWebDJController.isThisPhone(state.deviceName) else { return }
        // Revalidar tras la red: durante la espera pudo arrancar el DJ web o una canción local.
        guard !isActive, webDJ?.isActive != true, webDJ?.isStarting != true,
              auth.isConnected, !player.wantsToPlay, tv?.isChosen != true else { return }
        begin(deviceId: state.deviceId, name: state.deviceName, confirmed: true)
        apply(state)
    }

    // MARK: Sondeo

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isActive else { break }
                await self.refreshNow()
                // §82.60: con el keep-alive la app ya no se duerme en segundo plano; ahí se
                // espacia el sondeo para no multiplicar peticiones a Spotify (429 compartido).
                var seconds: Double = self.isPaused ? 10 : 5
                #if os(iOS)
                if UIApplication.shared.applicationState != .active { seconds = self.isPaused ? 20 : 12 }
                #endif
                // Al acabar la canción se mira justo después, no hasta cinco segundos más tarde.
                let left = self.durationSec - self.position()
                if !self.isPaused, self.durationSec > 0, left > 0 { seconds = min(seconds, left + 0.8) }
                if self.isSettling { seconds = 1.5 }
                try? await Task.sleep(for: .seconds(max(1, seconds)))
            }
        }
    }

    func refresh() {
        Task { await refreshNow() }
    }

    private func refreshNow() async {
        guard isActive else { return }
        let generation = sessionGeneration
        do {
            guard let state = try await api.currentlyPlaying() else {
                guard isActive, sessionGeneration == generation, !isSettling else { return }
                emptyPolls += 1
                if emptyPolls >= 4 { stop() }
                return
            }
            guard isActive, sessionGeneration == generation else { return }
            if state.deviceId == deviceId || (!deviceName.isEmpty && state.deviceName == deviceName) {
                settlingUntil = .distantPast
            } else if isSettling {
                return
            } else if SpotifyWebDJController.isThisPhone(state.deviceName) {
                // La música está en este iPhone, no en un aparato que mandar.
                return stop()
            } else if settlingUntil != .distantPast {
                // Venció el plazo y la música sigue en otro: se dice, y se enseña donde está.
                settlingUntil = .distantPast
                report?("«\(deviceName)» no tomó la música: sigue en «\(state.deviceName)».")
            }
            emptyPolls = 0
            player.reassertExternalNowPlaying()
            if !state.deviceId.isEmpty, state.deviceId != deviceId {
                deviceId = state.deviceId
            }
            if !state.deviceName.isEmpty { deviceName = state.deviceName }
            apply(state)
        } catch {
            if sessionGeneration == generation {
                lastError = error.localizedDescription
            }
        }
    }

    private func apply(_ state: SpotifyPlaybackState) {
        guard isActive else { return }
        let changedTrack = state.trackId != trackId
        // Solo se publica lo que cambia: asignar lo mismo en cada sondeo
        // re-evaluaba todo Now Playing sin verse nada nuevo.
        if trackId != state.trackId { trackId = state.trackId }
        if contextUri != state.contextUri { contextUri = state.contextUri }
        if stateTitle != state.title { stateTitle = state.title }
        if stateArtist != state.artistLine { stateArtist = state.artistLine }
        if albumTitle != state.albumTitle { albumTitle = state.albumTitle }
        if durationMs != state.durationMs { durationMs = state.durationMs }
        progressMs = state.progressMs
        fetchedAt = Date()
        if isPaused != !state.isPlaying { isPaused = !state.isPlaying }
        if shuffleOn != state.shuffleState { shuffleOn = state.shuffleState }
        if repeatState != state.repeatState { repeatState = state.repeatState }
        if let volume = state.deviceVolumePercent, volumeTask == nil, volumePercent != volume {
            volumePercent = volume
        }
        if changedTrack {
            currentTrackLiked = nil
        }
        if currentTrackLiked == nil, !likedFetchInFlight, !trackId.isEmpty {
            likedFetchInFlight = true
            let likedTrackId = trackId
            let likedGeneration = sessionGeneration
            Task { @MainActor in
                do {
                    let liked = try await api.trackLiked(likedTrackId)
                    guard sessionGeneration == likedGeneration else { return }
                    likedFetchInFlight = false
                    if trackId == likedTrackId { currentTrackLiked = liked }
                } catch {
                    // Queda nil (boton atenuado): se reintenta en el siguiente sondeo.
                    if sessionGeneration == likedGeneration { likedFetchInFlight = false }
                }
            }
        }
        if changedTrack, queueWanted {
            Task { await refreshQueue() }
        }
        if state.artworkURL != artworkURL {
            artworkURL = state.artworkURL
            lastArtworkImage = nil
            if let url = state.artworkURL {
                Task { @MainActor in
                    await palette.load(Artwork(url: url))
                    if let image = await ImagePipeline.shared.image(url, pixels: 600), artworkURL == url, isActive {
                        lastArtworkImage = image
                        publishNowPlaying()
                    }
                }
            }
        }
        _ = changedTrack
        publishNowPlaying()
    }

    /// Huella de la ultima publicacion: sin cambios ni deriva >2s no se toca
    /// el centro de Now Playing (IPC estatico por sondeo fuera).
    private var publishedFingerprint: String?
    private var publishedElapsed: Double = -99

    private func publishNowPlaying(force: Bool = false) {
        guard isActive else { return }
        let fingerprint = [trackId, stateTitle, stateArtist, albumTitle ?? "", String(durationMs), isPaused ? "1" : "0", artworkURL?.absoluteString ?? "", shuffleOn ? "1" : "0", repeatState].joined(separator: "|")
        if !force, fingerprint == publishedFingerprint, abs(position() - publishedElapsed) < 2 { return }
        publishedFingerprint = fingerprint
        publishedElapsed = position()
        var info: [String: Any] = [:]
        info[MPMediaItemPropertyTitle] = stateTitle.isEmpty ? "Spotify" : stateTitle
        info[MPMediaItemPropertyArtist] = stateArtist
        if let albumTitle {
            info[MPMediaItemPropertyAlbumTitle] = albumTitle
        }
        info[MPNowPlayingInfoPropertyExternalContentIdentifier] = "spotify:\(trackId)"
        if durationMs > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = durationSec
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position()
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPaused ? 0.0 : 1.0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        info[MPMediaItemPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        if let lastArtworkImage {
            info[MPMediaItemPropertyArtwork] = ImagePipeline.nowPlayingArtwork(lastArtworkImage)
        }
        let commands = player.externalRemoteCommandCenter
        commands.changeShuffleModeCommand.currentShuffleType = shuffleOn ? .items : .off
        commands.changeRepeatModeCommand.currentRepeatType = repeatState == "track" ? .one : repeatState == "context" ? .all : .off
        // §82.60/§83: el global y el de la sesión clásica (el sistema pinta uno u otro).
        for center in player.externalNowPlayingCenters {
            center.nowPlayingInfo = info
            center.playbackState = isPaused ? .paused : .playing
        }
    }

    // MARK: Transporte (REST al dispositivo activo)

    func toggleFromUI() {
        _ = handle(.toggle)
    }

    func nextFromUI() {
        _ = handle(.next)
    }

    func previousFromUI() {
        _ = handle(.previous)
    }

    /// Búsqueda expresa (scrubber / botones ±): ancla optimista + REST.
    func seek(toSeconds seconds: TimeInterval) {
        guard isActive else { return }
        progressMs = max(0, seconds) * 1000
        fetchedAt = Date()
        publishNowPlaying()
        let ms = Int(max(0, seconds) * 1000)
        send { try await $0.seek(deviceId: $1, positionMs: ms) }
    }

    /// Lo que suena allí y lo que viene, para seguirlo en este iPhone.
    func upcomingTracks() async -> [SpotifyTrack] {
        guard isActive, !trackId.isEmpty else { return [] }
        let playing = SpotifyTrack(id: trackId, title: stateTitle, artistLine: stateArtist, albumTitle: albumTitle,
                                   durationMs: durationMs, artworkURL: artworkURL)
        guard let state = try? await api.queue(deviceId: deviceId) else { return [playing] }
        let first = state.currentlyPlaying.flatMap { $0.id == playing.id ? $0 : nil } ?? playing
        return [first] + state.queue
    }

    // MARK: Volumen, cola y me gusta (para las superficies)

    func pauseFromUI() {
        _ = handle(.pause)
    }

    func resumeFromUI() {
        _ = handle(.play)
    }

    func setShuffleFromUI(_ on: Bool) {
        _ = handle(.shuffle(on))
    }

    func cycleRepeatFromUI() {
        let next: RepeatMode = repeatState == "track" ? .off : repeatState == "context" ? .one : .all
        _ = handle(.repeatMode(next))
    }

    /// Volumen del dispositivo: optimista, con debounce de 250 ms (mus) y
    /// restauracion desde el sondeo si el aparato lo rechaza.
    func setVolume(_ percent: Int) {
        guard isActive, !deviceId.isEmpty else { return }
        let clamped = max(0, min(100, percent))
        volumePercent = clamped
        volumeGeneration += 1
        let generation = volumeGeneration
        volumeTask?.cancel()
        let api = self.api
        let target = deviceId
        volumeTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, volumeGeneration == generation else { return }
            do {
                try await api.setVolume(deviceId: target, percent: clamped)
                if volumeGeneration == generation { volumeTask = nil }
            } catch {
                if volumeGeneration == generation {
                    volumeTask = nil
                    await refreshNow()
                }
            }
        }
    }

    /// El panel de cola se abre/cierra: solo entonces se pide la cola (mus).
    func setQueueWanted(_ wanted: Bool) {
        queueWanted = wanted
        if wanted {
            Task { await refreshQueue() }
        }
    }

    func refreshQueue() async {
        guard isActive, !deviceId.isEmpty else { return }
        let generation = sessionGeneration
        let target = deviceId
        do {
            let state = try await api.queue(deviceId: target)
            guard isActive, sessionGeneration == generation else { return }
            queueNote = nil
            if state.queue != queueTracks || state.currentlyPlaying != queueCurrentlyPlaying {
                queueTracks = state.queue
                queueCurrentlyPlaying = state.currentlyPlaying
            }
        } catch {
            if sessionGeneration == generation {
                queueNote = error.localizedDescription
            }
        }
    }

    /// Añade una canción del catálogo al final de la cola del dispositivo.
    @discardableResult
    func addToQueue(_ track: SpotifyTrack) async -> Bool {
        guard isActive, !deviceId.isEmpty else { return false }
        let generation = sessionGeneration
        let target = deviceId
        do {
            try await api.addToQueue(deviceId: target, uri: track.uri)
            guard isActive, sessionGeneration == generation else { return false }
            await refreshQueue()
            return true
        } catch {
            if sessionGeneration == generation { queueNote = error.localizedDescription }
            return false
        }
    }

    /// Tocar una fila de la cola externa: si la cola viene de un contexto
    /// (playlist/album), se salta a ese tema dentro de su contexto como en la
    /// app de Spotify; sin contexto, como en mus, solo salta si es la primera.
    func playQueueItem(_ track: SpotifyTrack) async {
        guard isActive, !deviceId.isEmpty else { return }
        let generation = sessionGeneration
        let target = deviceId
        do {
            let fresh = try await api.queue(deviceId: target)
            guard isActive, sessionGeneration == generation else { return }
            if fresh.queue.first?.uri != track.uri {
                if let contextUri, !contextUri.isEmpty {
                    try await api.play(deviceId: target, contextUri: contextUri, offsetUri: track.uri)
                    guard isActive, sessionGeneration == generation else { return }
                    queueNote = nil
                    try? await Task.sleep(for: .milliseconds(1200))
                    guard isActive, sessionGeneration == generation else { return }
                    await refreshNow()
                    await refreshQueue()
                    return
                }
                queueNote = "Spotify can't jump to a specific song in the queue: press Next until you reach it."
                return
            }
            try await api.next(deviceId: target)
            guard isActive, sessionGeneration == generation else { return }
            queueNote = nil
            try? await Task.sleep(for: .milliseconds(1200))
            guard isActive, sessionGeneration == generation else { return }
            await refreshNow()
            await refreshQueue()
        } catch {
            if sessionGeneration == generation {
                queueNote = error.localizedDescription
            }
        }
    }

    /// Arrastrar una fila de la cola hasta arriba = ponerla siguiente (con
    /// contexto salta a ese tema; sin el, solo vale si ya es la primera).
    func dragQueueItem(_ track: SpotifyTrack, toDestination destination: Int) {
        guard isActive else { return }
        if destination == 0 {
            Task { await playQueueItem(track) }
        } else {
            queueNote = "The device queue can't be reordered by dragging: drag a song to the top to play it next."
        }
    }

    /// Me gusta de Spotify con reverso optimista si la API lo rechaza.
    func setLikedFromUI(_ liked: Bool) {
        guard isActive, !trackId.isEmpty else { return }
        let tid = trackId
        let generation = sessionGeneration
        currentTrackLiked = liked
        Task { @MainActor in
            do {
                try await api.setTrackLiked(tid, liked: liked)
            } catch {
                if trackId == tid, sessionGeneration == generation { currentTrackLiked = !liked }
            }
        }
    }

    /// El botón responde al toque; el sondeo que sigue corrige si el aparato no hizo caso.
    private func showPaused(_ paused: Bool) {
        progressMs = position() * 1000
        fetchedAt = Date()
        isPaused = paused
        publishNowPlaying()
    }

    /// Manda una orden al aparato y mira cómo quedó; si no llega, lo dice.
    private func send(_ order: @escaping @MainActor (SpotifyAPIClient, String) async throws -> Void) {
        let api = self.api
        let target = deviceId, name = deviceName
        let generation = sessionGeneration
        Task { @MainActor in
            do {
                let used = try await api.onDevice(target, name: name) { try await order(api, $0) }
                if sessionGeneration == generation, isActive, used != deviceId { deviceId = used }
            } catch is CancellationError {
            } catch let error as SpotifyError {
                // 403: el aparato ya estaba así (pausar lo pausado) o no admite esa orden.
                if case .http(403, _) = error {} else if sessionGeneration == generation { report?(error.localizedDescription) }
            } catch {
                if sessionGeneration == generation { report?(error.localizedDescription) }
            }
            guard sessionGeneration == generation else { return }
            await refreshSoon()
        }
    }

    private func handle(_ command: ExternalPlaybackCommand) -> Bool {
        guard isActive, !deviceId.isEmpty else { return false }
        switch command {
        case .play:
            showPaused(false)
            send { try await $0.play(deviceId: $1) }
        case .pause:
            showPaused(true)
            send { try await $0.pause(deviceId: $1) }
        case .toggle:
            return handle(isPaused ? .play : .pause)
        case .next:
            send { try await $0.next(deviceId: $1) }
        case .previous:
            // Como en mus: si llevas >3.5 s, anterior = al principio.
            if position() > 3.5 {
                seek(toSeconds: 0)
            } else {
                send { try await $0.previous(deviceId: $1) }
            }
        case .seek(let time):
            seek(toSeconds: time)
        case .shuffle(let on):
            shuffleOn = on
            send { try await $0.setShuffle(deviceId: $1, on: on) }
        case .repeatMode(let mode):
            repeatState = mode == .one ? "track" : mode == .all ? "context" : "off"
            let state = repeatState
            send { try await $0.setRepeat(deviceId: $1, mode: state) }
        }
        return true
    }

    private func refreshSoon() async {
        try? await Task.sleep(for: .milliseconds(600))
        await refreshNow()
    }
}

/// Barra del accesorio inferior cuando suena en otro aparato (la tele, Alexa, Spotify).
struct SpotifyExternalMiniBar: View {
    let controller: any RemoteSession
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    private var isInline: Bool { placement == .inline }

    var body: some View {
        HStack(spacing: 10) {
            ArtworkView(artwork: controller.artwork, size: isInline ? 28 : 44, cornerRadius: isInline ? 8 : 6)
            VStack(alignment: .leading, spacing: 1) {
                Text(controller.stateTitle.isEmpty ? controller.deviceName : controller.stateTitle)
                    .font(.subheadline.weight(.semibold)).lineLimit(1)
                if !isInline {
                    Text(controller.deviceName.isEmpty ? controller.stateArtist : "\(controller.stateArtist) · \(controller.deviceName)")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if !isInline {
                Button {
                    controller.previousFromUI()
                } label: {
                    Image(systemName: "backward.fill").frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Previous")
            }
            Button {
                controller.toggleFromUI()
            } label: {
                Image(systemName: controller.isPaused ? "play.fill" : "pause.fill").frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(controller.isPaused ? "Resume" : "Pause")
            if !isInline {
                Button {
                    controller.nextFromUI()
                } label: {
                    Image(systemName: "forward.fill").frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Next")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }
}
