import Foundation
import KodaCore
import MediaPlayer
import SwiftUI

/// La sesion de Spotify cuando suena FUERA (Alexa/Echo por Connect, o la app
/// de Spotify), reflejada en el reproductor de Koda como en mus: misma puerta
/// que el DJ web (`externalSessionOwnsNowPlaying` + `externalCommandHandler`
/// del Player), pero alimentada por REST (`/me/player` cada 5 s, 10 s pausado;
/// interpolacion entre sondeos). Es observadora: nunca arranca ni para la
/// reproduccion externa por su cuenta salvo peticion expresa del usuario
/// (transportes, "Detener", o ceder cuando Koda suena). Al sonar una cancion
/// de Koda, la detiene y pausa el dispositivo (AppModel.onSongStarted).
/// El arbitro es AppModel: activar esto detiene el DJ web antes de reclamar.
@MainActor
@Observable
final class SpotifyExternalSessionController {
    private(set) var isActive = false
    private(set) var deviceId = ""
    private(set) var deviceName = ""
    private(set) var trackId = ""
    private(set) var stateTitle = ""
    private(set) var stateArtist = ""
    private(set) var albumTitle: String?
    private(set) var artworkURL: URL?
    private(set) var isPaused = true
    private(set) var durationMs: Double = 0
    private(set) var shuffleOn = false
    private(set) var repeatState = "off"
    var lastError: String?

    /// Paleta de la portada externa (tinte/progreso/mesh la siguen).
    let palette = PaletteModel()

    private let auth: SpotifyAuth
    private let api: SpotifyAPIClient
    private let player: Player

    /// Referencia debil al DJ web para la exclusion mutua (la pone AppModel).
    weak var webDJ: SpotifyWebDJController?

    private var pollTask: Task<Void, Never>?
    private var progressMs: Double = 0
    private var fetchedAt: Date = .distantPast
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

    /// Empieza a reflejar la sesion de `deviceId` (ya sonando o recien enviada).
    func begin(deviceId: String, name: String = "") {
        webDJ?.stop()
        self.deviceId = deviceId
        if !name.isEmpty { deviceName = name }
        player.externalSessionOwnsNowPlaying = true
        player.externalCommandHandler = { [weak self] command in
            self?.handle(command) ?? false
        }
        player.pause(from: "Spotify en dispositivo")
        isActive = true
        emptyPolls = 0
        startPolling()
        refresh()
    }

    /// Deja de reflejar. Con `pauseDevice`, tambien pausa el aparato (al volver a Koda).
    func stop(pauseDevice: Bool = false) {
        guard isActive else { return }
        isActive = false
        pollTask?.cancel()
        pollTask = nil
        if pauseDevice, !deviceId.isEmpty {
            let api = self.api
            let target = deviceId
            Task { try? await api.pause(deviceId: target) }
        }
        player.externalCommandHandler = nil
        player.externalSessionOwnsNowPlaying = false
        deviceId = ""
        trackId = ""
        stateTitle = ""
        stateArtist = ""
        albumTitle = nil
        artworkURL = nil
        lastArtworkImage = nil
        durationMs = 0
        progressMs = 0
        isPaused = true
    }

    /// Adopcion al volver a la app: si Spotify ya suena fuera, se refleja.
    /// Nunca sobre una cancion local sonando, ni sobre el DJ web, ni su propio device.
    func refreshFromSystem() async {
        guard !isActive, webDJ?.isActive != true, webDJ?.isStarting != true,
              auth.isConnected, !player.wantsToPlay,
              let state = try? await api.currentlyPlaying(), state.isPlaying,
              !state.deviceId.isEmpty, state.deviceName != "Koda DJ" else { return }
        begin(deviceId: state.deviceId, name: state.deviceName)
        apply(state)
    }

    // MARK: Sondeo

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isActive else { break }
                await self.refreshNow()
                try? await Task.sleep(for: .seconds(self.isPaused ? 10 : 5))
            }
        }
    }

    func refresh() {
        Task { await refreshNow() }
    }

    private func refreshNow() async {
        guard isActive else { return }
        do {
            guard let state = try await api.currentlyPlaying() else {
                emptyPolls += 1
                if emptyPolls >= 4 { stop() }
                return
            }
            emptyPolls = 0
            if !state.deviceId.isEmpty, state.deviceId != deviceId {
                deviceId = state.deviceId
            }
            if !state.deviceName.isEmpty { deviceName = state.deviceName }
            apply(state)
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func apply(_ state: SpotifyPlaybackState) {
        guard isActive else { return }
        let changedTrack = state.trackId != trackId
        trackId = state.trackId
        stateTitle = state.title
        stateArtist = state.artistLine
        albumTitle = state.albumTitle
        durationMs = state.durationMs
        progressMs = state.progressMs
        fetchedAt = Date()
        isPaused = !state.isPlaying
        shuffleOn = state.shuffleState
        repeatState = state.repeatState
        if state.artworkURL != artworkURL {
            artworkURL = state.artworkURL
            if let url = state.artworkURL {
                Task { @MainActor in
                    await palette.load(Artwork(url: url))
                    if let image = await ImagePipeline.shared.image(url, pixels: 600) {
                        lastArtworkImage = image
                        publishNowPlaying()
                    }
                }
            }
        }
        _ = changedTrack
        publishNowPlaying()
    }

    private func publishNowPlaying() {
        guard isActive else { return }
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
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = isPaused ? .paused : .playing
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

    /// Busqueda expresa (scrubber / botones ±): ancla optimista + REST.
    func seek(toSeconds seconds: TimeInterval) {
        guard isActive else { return }
        progressMs = max(0, seconds) * 1000
        fetchedAt = Date()
        publishNowPlaying()
        let api = self.api
        let target = deviceId
        let ms = Int(max(0, seconds) * 1000)
        Task {
            try? await api.seek(deviceId: target, positionMs: ms)
            await refreshNow()
        }
    }

    private func handle(_ command: ExternalPlaybackCommand) -> Bool {
        guard isActive, !deviceId.isEmpty else { return false }
        let api = self.api
        let target = deviceId
        switch command {
        case .play:
            Task { try? await api.play(deviceId: target); await refreshSoon() }
        case .pause:
            Task { try? await api.pause(deviceId: target); await refreshSoon() }
        case .toggle:
            if isPaused {
                Task { try? await api.play(deviceId: target); await refreshSoon() }
            } else {
                Task { try? await api.pause(deviceId: target); await refreshSoon() }
            }
        case .next:
            Task { try? await api.next(deviceId: target); await refreshSoon() }
        case .previous:
            // Como en mus: si llevas >3.5 s, anterior = al principio.
            if position() > 3.5 {
                seek(toSeconds: 0)
            } else {
                Task { try? await api.previous(deviceId: target); await refreshSoon() }
            }
        case .seek(let time):
            seek(toSeconds: time)
        case .shuffle(let on):
            shuffleOn = on
            Task { try? await api.setShuffle(deviceId: target, on: on) }
        case .repeatMode(let mode):
            repeatState = mode == .one ? "track" : mode == .all ? "context" : "off"
            let state = repeatState
            Task { try? await api.setRepeat(deviceId: target, mode: state) }
        }
        return true
    }

    private func refreshSoon() async {
        try? await Task.sleep(for: .milliseconds(600))
        await refreshNow()
    }
}

/// Barra del accesorio inferior cuando suena fuera (sin cancion local activa).
struct SpotifyExternalMiniBar: View {
    let controller: SpotifyExternalSessionController

    var body: some View {
        HStack(spacing: 10) {
            ArtworkView(artwork: controller.artwork, size: 44, cornerRadius: 6)
            VStack(alignment: .leading, spacing: 1) {
                Text(controller.stateTitle.isEmpty ? "Spotify" : controller.stateTitle)
                    .font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(controller.deviceName.isEmpty ? controller.stateArtist : "\(controller.stateArtist) · \(controller.deviceName)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button {
                controller.previousFromUI()
            } label: {
                Image(systemName: "backward.fill")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Anterior")
            Button {
                controller.toggleFromUI()
            } label: {
                Image(systemName: controller.isPaused ? "play.fill" : "pause.fill")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(controller.isPaused ? "Reanudar" : "Pausar")
            Button {
                controller.nextFromUI()
            } label: {
                Image(systemName: "forward.fill")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Siguiente")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }
}
