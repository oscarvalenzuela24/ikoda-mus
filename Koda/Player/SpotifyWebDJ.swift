import Foundation
import KodaCore
import MediaPlayer
import SwiftUI
import WebKit
#if os(iOS)
import UIKit
#endif

/// El DJ de Spotify SONANDO LOCAL con voz, como en mus: una WKWebView oculta
/// dedicada solo al DJ corre el Web Playback SDK (que ES un dispositivo
/// Spotify Connect), y la sesión —musica y voz— la sirve el propio Spotify.
/// Nada de esto toca el audio de Koda: al arrancar se pausa el AVPlayer, el
/// Player cede el Lock Screen (`externalSessionOwnsNowPlaying`) y los comandos
/// del sistema se ofrecen aquí primero (`externalCommandHandler`); el
/// transporte va por REST como en mus (pause/next/prev/seek al dispositivo
/// SDK), con `resume()` del SDK solo como compañero de la activacion.
///
/// Trasplantado de la maquinaria probada de mus acotado al DJ: callback del
/// SDK registrado antes de cargar el script, elemento de audio silencioso en
/// bucle (sesión WebKit admitida), activacion de elemento ESPERADA antes del
/// PUT de play (sin eso iOS bloquea el audio en silencio), PUT con un reintento
/// ante 403/404, token repuesto por puente en cada llamada del SDK, estado por
/// eventos + sondeo escaso, y escalera de errores de segmento (activar ->
/// siguiente -> parar y avisar). Implementacion propia para este fork.
@MainActor
@Observable
final class SpotifyWebDJController {
    private(set) var isActive = false
    private(set) var isStarting = false
    private(set) var hasWebView = false
    private(set) var stateTitle = ""
    private(set) var stateArtist = ""
    private(set) var isPaused = true
    var lastError: String?
    /// Lo que se le pidió tocar: el DJ, o una lista que Spotify solo deja sonar en su reproductor.
    /// Nil cuando la música llegó desde otro dispositivo.
    private(set) var contextURI: String?
    private(set) var sourceName = "DJ de Spotify"
    /// Está sonando el DJ, no otra cosa de Spotify.
    var isDJ: Bool { isActive && contextURI == SpotifyPlayback.djContextURI }
    @ObservationIgnored private var stoppedAt = Date.distantPast
    @ObservationIgnored private var emptyStates = 0

    /// Con este nombre ven a este iPhone Rustify y la app de Spotify. Los anteriores siguen un
    /// tiempo en la lista de dispositivos de la cuenta.
    static let phoneName = "mus (iPhone)"
    static func isThisPhone(_ name: String) -> Bool { [phoneName, "mus DJ", "Koda DJ"].contains(name) }

    /// Me gusta de la canción actual del DJ (nil = aún sin saber).
    private(set) var currentTrackLiked: Bool?
    @ObservationIgnored private var likedFetchInFlight = false
    /// Id de Spotify de la canción del momento (nil/vacio hasta el primer estado):
    /// alimenta la misma superficie que la sesión externa (letra portadora).
    private(set) var trackId = ""
    /// Paleta de la portada del DJ, para que el reproductor se pinte con ella
    /// como manda la sesión externa.
    let palette = PaletteModel()

    private let auth: SpotifyAuth
    private let api: SpotifyAPIClient
    private let player: Player

    /// Referencia debil a la sesión externa REST (la pone AppModel): al
    /// arrancar aquí, aquella se detiene primero (una sola duena del Lock).
    weak var externalSession: SpotifyExternalSessionController?
    /// mus en la tele: cede como la externa.
    weak var tv: TVSession?

    /// Generacion del arranque: parar invalida lo que este en vuelo.
    private var startGeneration = 0

    private var webView: WKWebView?
    private var bridge: DJBridge?
    private(set) var sdkDeviceId: String?
    private var readyContinuation: CheckedContinuation<String, Error>?
    private var tokenForceRefresh = false
    private var supplyChain: Task<Void, Never>?
    private var authRetries = 0
    private var activateWaiters: [CheckedContinuation<Void, Never>] = []
    private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var spotifyFrames: [WKFrameInfo] = []
    private var playbackFailures = 0

    private var lastPositionMs: Double = 0
    private var lastDurationMs: Double = 0
    private var fetchedAt: Date = .distantPast
    private var lastAlbumName: String?
    private var lastArtworkURL: URL?
    private var lastArtworkImage: PlatformImage?

    var artwork: Artwork? { lastArtworkURL.map { Artwork(url: $0) } }
    var albumTitle: String? { lastAlbumName }
    var durationSec: Double { lastDurationMs / 1000 }

    /// Posicion interpolada entre sondeos (espejo de la sesión externa).
    func position(at date: Date = Date()) -> TimeInterval {
        let base = lastPositionMs / 1000
        let advanced = isPaused ? 0 : date.timeIntervalSince(fetchedAt)
        let value = base + advanced
        return durationSec > 0 ? min(value, durationSec) : value
    }

    /// Primer plano o no: en segundo plano el sondeo JS se estira a 20 s
    /// (los eventos del SDK ya avisan de cada cambio de canción).
    @ObservationIgnored private var isForeground = true
    nonisolated(unsafe) private var foregroundObservers: [NSObjectProtocol] = []

    init(auth: SpotifyAuth, api: SpotifyAPIClient, player: Player) {
        self.auth = auth
        self.api = api
        self.player = player
        #if os(iOS)
        let center = NotificationCenter.default
        foregroundObservers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.isForeground = false }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.isForeground = true
                    if self.isActive { self.fetchState() }
                    // Con la app dormida Spotify da al iPhone por desconectado.
                    if self.sdkDeviceId == nil { self.reconnect() }
                }
            },
        ]
        #endif
    }

    deinit {
        #if os(iOS)
        for token in foregroundObservers {
            NotificationCenter.default.removeObserver(token)
        }
        #endif
    }

    // MARK: WebView

    func webViewOrCreate() -> WKWebView {
        if let webView { return webView }
        let bridge = DJBridge()
        bridge.owner = self
        self.bridge = bridge
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.userContentController.add(bridge, name: "musDJ")
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        #endif
        // Every frame, not just ours: the SDK sounds from a Spotify iframe, and that frame's
        // card is the one on the Lock Screen (it read "Spotify Embedded Player").
        configuration.userContentController.addUserScript(
            WKUserScript(source: Self.nowPlayingScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = bridge
        view.loadHTMLString(Self.pageHTML, baseURL: nil)
        webView = view
        hasWebView = true
        return view
    }

    /// Deja el SDK cargado y listo, para que el arranque al tocar sea en gesto.
    func preload() {
        _ = webViewOrCreate()
    }

    /// Vuelve a presentar este iPhone a Spotify; el SDK no lo hace solo.
    /// `fresh`: cortando antes, porque conectado de más no vuelve a avisar de que está listo.
    private func reconnect(fresh: Bool = false) {
        guard hasWebView, auth.isConnected else { return }
        Task { await evaluate("window.__musDJ && window.__musDJ.\(fresh ? "renew" : "reconnect")()") }
    }

    /// iOS cerró el proceso de la página: se carga otra vez, o el reproductor no volvería nunca.
    fileprivate func pageDied() {
        sdkDeviceId = nil
        if isActive { stop(pausingSpotify: false) }
        webView?.loadHTMLString(Self.pageHTML, baseURL: nil)
    }

    /// Solo efectos laterales: el resultado JS no cruza (no es `Sendable`).
    private func evaluate(_ script: String) async {
        guard let webView else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            webView.evaluateJavaScript(script) { _, _ in
                continuation.resume()
            }
        }
    }

    // MARK: Arranque y parada

    /// Arranca la sesión DJ en el dispositivo SDK local (con voz). Secuencia
    /// de mus: esperar dispositivo -> activar elemento (esperado) -> ceder el
    /// Lock Screen y pausar Koda -> PUT del contexto DJ (un reintento).
    func start(context: String = SpotifyPlayback.djContextURI, title: String = "DJ de Spotify") async {
        await start(.context(context), title: title)
    }

    enum Source {
        /// Una lista, un álbum o el DJ.
        case context(String)
        /// Canciones sueltas, por su uri.
        case songs([String])
        /// Lo que ya sonaba en otro aparato, donde iba.
        case session(context: String?)

        var contextURI: String? {
            switch self {
            case .context(let uri): uri
            case .songs: nil
            case .session(let uri): uri
            }
        }
    }

    private func order(_ source: Source, on deviceId: String?) async throws {
        switch source {
        case .context(let uri): try await api.play(deviceId: deviceId, contextUri: uri)
        case .songs(let uris): try await api.play(deviceId: deviceId, uris: Array(uris.prefix(100)))
        case .session: if let deviceId { try await api.transfer(deviceIds: [deviceId], play: true) }
        }
    }

    func start(_ source: Source, title: String) async {
        guard !isStarting else { return }
        let context = source.contextURI
        if isActive {
            // Ya es suya la música: solo cambia lo que toca.
            guard context == nil || contextURI != context else { return resumeFromUI() }
            do {
                try await order(source, on: sdkDeviceId)
                contextURI = context
                sourceName = title
            } catch {
                lastError = error.localizedDescription
            }
            return
        }
        isStarting = true
        sourceName = title
        defer { isStarting = false }
        let generation = startGeneration
        lastError = nil
        authRetries = 0
        tokenForceRefresh = false
        let wasPlayingLocal = player.wantsToPlay
        // La externa se para mas abajo, justo antes de reclamar el Lock Screen:
        // si el arranque falla aquí (token/ready), Alexa no se queda pausada en silencio.
        _ = webViewOrCreate()
        do {
            _ = try await auth.accessToken()
            guard startGeneration == generation else { return }
            var deviceId = try await waitForReady(timeout: 15, generation: generation)
            guard startGeneration == generation else { return }
            _ = await evaluate("window.__musShouldSound = true")
            await activate()
            guard startGeneration == generation else { return }
            // Sin pausar allí: la sesión de Spotify es una sola y se viene entera; esa pausa podía
            // llegar tarde y pararla aquí.
            externalSession?.stop()
            tv?.stop()
            takeOver()
            // Lock normal desde ya: limpia cualquier animada local residual al reclamar.
            publishNowPlaying()
            do {
                try await order(source, on: deviceId)
            } catch let error as SpotifyError {
                if case .http(let code, _) = error, code == 403 || code == 404 {
                    // Recién conectado, Spotify tarda un momento en admitir este iPhone.
                    try? await Task.sleep(for: .seconds(1))
                    guard startGeneration == generation else { return }
                    do {
                        try await order(source, on: deviceId)
                    } catch SpotifyError.http(404, _) {
                        // Lo olvidó sin avisar (la app estuvo dormida): se presenta de nuevo.
                        sdkDeviceId = nil
                        reconnect(fresh: true)
                        deviceId = try await waitForReady(timeout: 10, generation: generation)
                        try? await Task.sleep(for: .seconds(1))
                        guard startGeneration == generation else { return }
                        try await order(source, on: deviceId)
                    }
                } else {
                    throw error
                }
            }
            guard startGeneration == generation else {
                // Parado a mitad de camino (otra sesión mando): lo ya arrancado se pausa.
                let startedDeviceId = deviceId
                Task { try? await api.pause(deviceId: startedDeviceId) }
                return
            }
            isActive = true
            contextURI = context
            playbackFailures = 0
            emptyStates = 0
            startPolling()
            fetchState()
        } catch {
            if startGeneration == generation {
                player.externalCommandHandler = nil
                player.externalSessionOwnsNowPlaying = false
                lastError = error.localizedDescription
                if wasPlayingLocal, player.current != nil { player.resume() }
            }
        }
    }

    private func takeOver() {
        player.externalSessionOwnsNowPlaying = true
        player.externalCommandHandler = { [weak self] command in
            self?.handle(command) ?? false
        }
        player.pause(from: "Spotify aquí")
    }

    /// Desde Rustify o la app de Spotify pasaron la música a este iPhone.
    private func adoptIncoming(_ data: [String: Any]) {
        // Lo recién parado aún manda algún estado sonando: eso no es una llegada.
        guard data["paused"] as? Bool == false, data["track"] is [String: Any], sdkDeviceId != nil,
              tv?.isChosen != true, Date().timeIntervalSince(stoppedAt) > 5 else { return }
        externalSession?.stop()
        takeOver()
        contextURI = nil
        sourceName = "Spotify"
        lastError = nil
        playbackFailures = 0
        emptyStates = 0
        isActive = true
        startPolling()
        applyState(data)
        let generation = startGeneration
        Task { @MainActor in
            _ = await evaluate("window.__musShouldSound = true")
            await activate()
            guard startGeneration == generation, isActive else { return }
            _ = await evaluate("window.__musDJ && window.__musDJ.resume()")
        }
    }

    /// El reproductor ya no tiene nada: la música se pasó a otro dispositivo. Se suelta sin
    /// mandarle una pausa y, si suena en otro sitio, el reproductor pasa a enseñarlo.
    private func leftForAnotherDevice() {
        stop(pausingSpotify: false)
        Task {
            // Spotify tarda unos segundos en decir dónde está ahora.
            for _ in 0..<4 {
                await externalSession?.refreshFromSystem()
                if externalSession?.isActive == true || isActive || isStarting { return }
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }

    /// Para la sesión: pausa SDK + REST, y el Lock Screen vuelve a Koda.
    func stop(pausingSpotify: Bool = true) {
        startGeneration += 1
        guard isActive || isStarting else { return }
        isActive = false
        stoppedAt = Date()
        contextURI = nil
        tokenForceRefresh = false
        if let pending = readyContinuation {
            readyContinuation = nil
            pending.resume(throwing: SpotifyError.cancelled)
        }
        resumeAllActivations()
        pollTask?.cancel()
        pollTask = nil
        // Una pausa de la página pausa la sesión entera: si la música acaba de irse a otro aparato,
        // la pararía allí.
        let pause = pausingSpotify ? " window.__musDJ && window.__musDJ.pause()" : ""
        Task { _ = await evaluate("window.__musShouldSound = false;" + pause) }
        if pausingSpotify, let sdkDeviceId {
            let api = self.api
            let deviceId = sdkDeviceId
            Task { try? await api.pause(deviceId: deviceId) }
        }
        player.externalCommandHandler = nil
        player.externalSessionOwnsNowPlaying = false
        clearWebNowPlaying()
        lastAlbumName = nil
        lastDurationMs = 0
        lastPositionMs = 0
        stateTitle = ""
        stateArtist = ""
        isPaused = true
        currentTrackLiked = nil
        likedFetchInFlight = false
        trackId = ""
        fetchedAt = .distantPast
        palette.reset()
        lastArtworkURL = nil
        lastArtworkImage = nil
    }

    private func waitForReady(timeout: TimeInterval, generation: Int) async throws -> String {
        if let sdkDeviceId { return sdkDeviceId }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            readyContinuation = continuation
            Task { @MainActor in
                // A media espera sin respuesta, un empujón.
                try? await Task.sleep(for: .seconds(timeout / 2))
                if startGeneration == generation, sdkDeviceId == nil, readyContinuation != nil { reconnect(fresh: true) }
                try? await Task.sleep(for: .seconds(timeout / 2))
                guard startGeneration == generation, let pending = readyContinuation else { return }
                readyContinuation = nil
                let diag = await evaluateValue("window.__musDJDiag ? window.__musDJDiag() : 'sin-diag'")
                pending.resume(throwing: SpotifyError.http(-2, "El reproductor Spotify del DJ no respondió" + (diag.map { " [\($0)]" } ?? "")))
            }
        }
    }

    /// Valor JS como String (convierte dentro del handler: cruza seguro).
    private func evaluateValue(_ script: String) async -> String? {
        guard let webView else { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            webView.evaluateJavaScript(script) { value, _ in
                continuation.resume(returning: value as? String)
            }
        }
    }

    /// Activa el elemento del SDK (y el bucle silencioso) y ESPERA a que
    /// asiente: disparar el PUT sin esperar es el fallo silencioso conocido.
    private func activate() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let first = activateWaiters.isEmpty
            activateWaiters.append(continuation)
            guard first else { return }
            Task { _ = await evaluate("window.__musDJ && window.__musDJ.activate()") }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2.5))
                resumeAllActivations()
            }
        }
    }

    private func resumeAllActivations() {
        let waiters = activateWaiters
        activateWaiters = []
        waiters.forEach { $0.resume() }
    }

    // MARK: Transporte (REST al dispositivo SDK, como en mus dentro del DJ)

    /// Play/pause desde la mini-barra del DJ.
    func toggleFromUI() {
        _ = handle(.toggle)
    }

    // Espejo de la sesión externa: el reproductor en modo musica manda sobre
    // el DJ con las mismas llamadas que manda sobre Alexa/app.
    func nextFromUI() {
        _ = handle(.next)
    }

    func previousFromUI() {
        _ = handle(.previous)
    }

    func pauseFromUI() {
        _ = handle(.pause)
    }

    func resumeFromUI() {
        _ = handle(.play)
    }

    /// Búsqueda expresa (scrubber / botones ±): ancla optimista + REST al SDK.
    func seek(toSeconds seconds: TimeInterval) {
        guard isActive else { return }
        let clamped = durationSec > 0 ? min(max(0, seconds), durationSec) : max(0, seconds)
        lastPositionMs = clamped * 1000
        fetchedAt = Date()
        publishNowPlaying()
        let api = self.api
        let deviceId = sdkDeviceId
        let ms = Int(clamped * 1000)
        Task { @MainActor in
            try? await api.seek(deviceId: deviceId, positionMs: ms)
            _ = await evaluate("window.__musDJ && window.__musDJ.fetchState()")
        }
    }

    /// Me gusta de la canción del DJ (al cambiar de canción, con reverso optimista).
    private func fetchLikedIfNeeded() {
        guard isActive, !trackId.isEmpty, currentTrackLiked == nil, !likedFetchInFlight else { return }
        likedFetchInFlight = true
        let likedTrackId = trackId
        let generation = startGeneration
        Task { @MainActor in
            do {
                let liked = try await api.trackLiked(likedTrackId)
                guard startGeneration == generation else { return }
                likedFetchInFlight = false
                if trackId == likedTrackId { currentTrackLiked = liked }
            } catch {
                if startGeneration == generation { likedFetchInFlight = false }
            }
        }
    }

    func setLikedFromUI(_ liked: Bool) {
        guard isActive, !trackId.isEmpty else { return }
        let tid = trackId
        let generation = startGeneration
        currentTrackLiked = liked
        Task { @MainActor in
            do {
                try await api.setTrackLiked(tid, liked: liked)
            } catch {
                if trackId == tid, startGeneration == generation { currentTrackLiked = !liked }
            }
        }
    }

    private func handle(_ command: ExternalPlaybackCommand) -> Bool {
        guard isActive || isStarting else { return false }
        // Arrancando (handler instalado, PUT en vuelo): se tragan los comandos.
        // Devolver false dejaba pasar el resume local y sonaban los dos.
        guard isActive else { return true }
        switch command {
        case .play:
            resumeDJ()
        case .pause:
            pauseDJ()
        case .toggle:
            isPaused ? resumeDJ() : pauseDJ()
        case .next:
            let api = self.api
            let deviceId = sdkDeviceId
            Task { try? await api.next(deviceId: deviceId) }
        case .previous:
            let api = self.api
            let deviceId = sdkDeviceId
            Task { try? await api.previous(deviceId: deviceId) }
        case .seek(let time):
            seek(toSeconds: time)
        case .shuffle, .repeatMode:
            break // Sin sentido en una sesión DJ: se traga el comando.
        }
        return true
    }

    /// El botón responde al toque; el siguiente estado del reproductor manda.
    private func showPaused(_ paused: Bool) {
        lastPositionMs = position() * 1000
        fetchedAt = Date()
        isPaused = paused
        publishNowPlaying()
    }

    private func resumeDJ() {
        showPaused(false)
        let generation = startGeneration
        Task { @MainActor in
            _ = await evaluate("window.__musShouldSound = true")
            await activate()
            guard startGeneration == generation, isActive else { return }
            _ = await evaluate("window.__musDJ && window.__musDJ.resume()")
            try? await api.play(deviceId: sdkDeviceId)
        }
    }

    private func pauseDJ() {
        showPaused(true)
        Task { @MainActor in
            _ = await evaluate("window.__musShouldSound = false; window.__musDJ && window.__musDJ.pause()")
            try? await api.pause(deviceId: sdkDeviceId)
        }
    }

    // MARK: Estado (eventos del SDK + sondeo escaso)

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.fetchState()
                // En segundo plano (escuchando con la pantalla apagada) 20 s bastan:
                // los cambios de canción llegan por eventos del SDK al instante.
                try? await Task.sleep(for: .seconds(self?.isForeground == false ? 20 : 4))
                guard let self, self.isActive else { break }
            }
        }
    }

    private func fetchState() {
        Task { _ = await evaluate("window.__musDJ && window.__musDJ.fetchState()") }
    }

    fileprivate func handleBridge(name: String, body: [String: Any]) {
        guard name == "musDJ", let type = body["type"] as? String else { return }
        let data = body["data"] as? [String: Any] ?? [:]
        switch type {
        case "ready":
            guard let deviceId = data["device_id"] as? String else { return }
            sdkDeviceId = deviceId
            authRetries = 0
            if let continuation = readyContinuation {
                readyContinuation = nil
                continuation.resume(returning: deviceId)
            }
        case "token":
            supplyToken(id: data["id"] as? Int ?? 0)
        case "activated":
            resumeAllActivations()
        case "not_ready":
            if let dead = data["device_id"] as? String, dead == sdkDeviceId {
                // Dispositivo muerto: parar del todo. Quedarse isActive con
                // deviceId nil mandaba el transporte al dispositivo activo que
                // hubiera (y bloqueaba adoptar la externa de verdad).
                if isActive { stop() }
                sdkDeviceId = nil
                Task {
                    try? await Task.sleep(for: .seconds(3))
                    if sdkDeviceId == nil { reconnect() }
                }
            }
        case "state":
            applyState(data)
        case "command":
            // Lock Screen buttons pressed on the page's own Now Playing card.
            switch data["name"] as? String {
            case "play": _ = handle(.play)
            case "pause": _ = handle(.pause)
            case "next": _ = handle(.next)
            case "previous": _ = handle(.previous)
            case "seek": if let time = data["time"] as? Double { _ = handle(.seek(time)) }
            default: break
            }
        case "error":
            handleSDKError(kind: data["kind"] as? String ?? "", message: data["message"] as? String ?? "")
        default:
            break
        }
    }

    /// Suministro de token SERIE y por id: el SDK puede pedir dos veces y un
    /// solo slot global perderia el primer callback para siempre (sin ready).
    /// Si el token falla se para con el error a la vista, nunca cb("") en bucle.
    private func supplyToken(id: Int) {
        let force = tokenForceRefresh
        tokenForceRefresh = false
        let previous = supplyChain
        // Se contesta aunque entretanto se haya parado la música: el SDK espera esa respuesta para
        // seguir conectado, y sin ella este iPhone desaparecía de la lista de dispositivos.
        supplyChain = Task { @MainActor in
            if let previous { _ = await previous.value }
            do {
                let token = try await auth.accessToken(forceRefresh: force)
                guard let encoded = try? JSONEncoder().encode(token),
                      let literal = String(data: encoded, encoding: .utf8) else { return }
                _ = await evaluate("window.__musTokenCbFor && window.__musTokenCbFor(\(id), \(literal))")
            } catch {
                guard isActive || isStarting else { return }
                lastError = error.localizedDescription
                stop()
            }
        }
    }

    private func handleSDKError(kind: String, message: String) {
        switch kind {
        case "auth":
            authRetries += 1
            lastError = message.isEmpty ? "Spotify no autorizó al DJ" : "Spotify no autorizó al DJ: \(message)"
            if authRetries >= 3 {
                stop()
            } else {
                tokenForceRefresh = true
                Task { _ = await evaluate("window.__musDJ && window.__musDJ.reconnect()") }
            }
        case "account":
            lastError = "Este equipo no puede reproducir el DJ (¿Premium activo?)"
            stop()
        case "init", "load":
            // La webview se queda (recrear rompia el anfitrion): se recarga la pagina.
            lastError = "El reproductor del DJ no arrancó" + (message.isEmpty ? "" : ": \(message)")
            failReadyWait(code: -3, message: "SDK \(kind): \(message)")
            stop()
            sdkDeviceId = nil
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                _ = await evaluate("location.reload()")
            }
        case "playback", "autoplay":
            playbackLadder()
        default:
            break
        }
    }

    private func failReadyWait(code: Int, message: String) {
        guard let pending = readyContinuation else { return }
        readyContinuation = nil
        pending.resume(throwing: SpotifyError.http(code, message))
    }

    /// Escalera de mus ante un segmento malo: activar+resumir, saltar, parar.
    private func playbackLadder() {
        playbackFailures += 1
        if playbackFailures <= 1 {
            let generation = startGeneration
            Task { @MainActor in
                await activate()
                guard startGeneration == generation, isActive else { return }
                _ = await evaluate("window.__musDJ && window.__musDJ.resume()")
            }
        } else if playbackFailures == 2 {
            let api = self.api
            let deviceId = sdkDeviceId
            Task { try? await api.next(deviceId: deviceId) }
        } else {
            lastError = "El DJ tuvo un problema con un segmento. Toca DJ otra vez."
            stop()
        }
    }

    private func applyState(_ data: [String: Any]) {
        guard isActive || isStarting else { return adoptIncoming(data) }
        if data.isEmpty {
            emptyStates += 1
            if isActive, emptyStates >= 4 { leftForAnotherDevice() }
            return
        }
        emptyStates = 0
        if let paused = data["paused"] as? Bool, paused != isPaused { isPaused = paused }
        if !isPaused { playbackFailures = 0 }
        let snapshotTrack = data["track"] as? [String: Any]
        // Snapshot sin pista (transicion/voz): no reanclar la interpolacion ni
        // pisar titulo/artista con el fallback generico (la letra quedaba con la
        // canción anterior para siempre si esto se repetia).
        if snapshotTrack != nil || data["paused"] != nil { fetchedAt = Date() }
        lastPositionMs = (data["position"] as? NSNumber)?.doubleValue ?? lastPositionMs
        var durationMs = (data["duration"] as? NSNumber)?.doubleValue ?? 0
        if let track = snapshotTrack {
            if let id = track["id"] as? String, !id.isEmpty, id != trackId {
                trackId = id
                currentTrackLiked = nil
                lastAlbumName = nil
                lastArtworkURL = nil
                lastArtworkImage = nil
                lastDurationMs = 0
                fetchLikedIfNeeded()
            }
            if let name = track["name"] as? String, !name.isEmpty, name != stateTitle { stateTitle = name }
            let artists = ((track["artists"] as? [String]) ?? []).joined(separator: ", ")
            if !artists.isEmpty, artists != stateArtist { stateArtist = artists }
            if let trackDuration = (track["duration_ms"] as? NSNumber)?.doubleValue, trackDuration > 0 {
                durationMs = trackDuration
            }
            if let album = track["album"] as? [String: Any] {
                lastAlbumName = album["name"] as? String
                if let image = album["image"] as? String, let url = URL(string: image), url != lastArtworkURL {
                    lastArtworkURL = url
                    lastArtworkImage = nil
                    Task { @MainActor in
                        await palette.load(Artwork(url: url))
                        if let image = await ImagePipeline.shared.image(url, pixels: 600), lastArtworkURL == url, isActive || isStarting {
                            lastArtworkImage = image
                            publishNowPlaying()
                        }
                    }
                }
            }
        }
        if durationMs > 0 { lastDurationMs = durationMs }
        publishNowPlaying()
    }

    private func publishNowPlaying() {
        guard isActive || isStarting else { return }
        var info: [String: Any] = [:]
        info[MPMediaItemPropertyTitle] = stateTitle.isEmpty ? sourceName : stateTitle
        info[MPMediaItemPropertyArtist] = stateArtist.isEmpty ? "Spotify" : stateArtist
        if let lastAlbumName {
            info[MPMediaItemPropertyAlbumTitle] = lastAlbumName
        }
        if lastDurationMs > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = lastDurationMs / 1000
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position()
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPaused ? 0.0 : 1.0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        info[MPMediaItemPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        if let lastArtworkImage {
            info[MPMediaItemPropertyArtwork] = ImagePipeline.nowPlayingArtwork(lastArtworkImage)
        }
        // §82.60/§83: el global y el de la sesión clásica (el sistema pinta uno u otro).
        for center in player.externalNowPlayingCenters {
            center.nowPlayingInfo = info
            center.playbackState = isPaused ? .paused : .playing
        }
        publishWebNowPlaying()
    }

    /// The DJ sounds from WebKit's process, and iOS gives the Lock Screen to whoever makes
    /// the sound: the page has to describe the song itself, or nothing of ours shows.
    private func publishWebNowPlaying() {
        let card: [String: Any] = [
            "title": stateTitle.isEmpty ? sourceName : stateTitle,
            "artist": stateArtist.isEmpty ? "Spotify" : stateArtist,
            "album": lastAlbumName ?? "",
            "artwork": lastArtworkURL?.absoluteString ?? "",
            "duration": lastDurationMs / 1000,
            "position": position(),
            "paused": isPaused,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: card),
              let json = String(data: data, encoding: .utf8) else { return }
        let script = "window.__musNowPlaying && window.__musNowPlaying(\(json))"
        Task { _ = await evaluate(script) }
        for frame in spotifyFrames {
            webView?.evaluateJavaScript(script, in: frame, in: .page, completionHandler: nil)
        }
    }

    private func clearWebNowPlaying() {
        let script = "window.__musNowPlaying && window.__musNowPlaying(null)"
        Task { _ = await evaluate(script) }
        for frame in spotifyFrames {
            webView?.evaluateJavaScript(script, in: frame, in: .page, completionHandler: nil)
        }
    }

    /// The frames inside our page, as they announce themselves. Old ones (a reloaded page)
    /// fail quietly, so only the latest few are kept.
    fileprivate func remember(frame: WKFrameInfo) {
        spotifyFrames = Array((spotifyFrames + [frame]).suffix(4))
        publishNowPlaying()
    }

    private static let nowPlayingScript = """
    window.__musNowPlaying = function(c){
      var ms = navigator.mediaSession;
      if (!ms) return;
      window.__musCard = c;
      if (!c) { try { ms.metadata = null; ms.playbackState = 'none'; } catch(e){} return; }
      try {
        ms.metadata = new MediaMetadata({ title: c.title, artist: c.artist, album: c.album,
          artwork: c.artwork ? [{ src: c.artwork, sizes: '640x640' }] : [] });
        ms.playbackState = c.paused ? 'paused' : 'playing';
        document.title = c.title + ' — ' + c.artist;
      } catch(e){}
      try {
        if (c.duration > 0) ms.setPositionState({ duration: c.duration, position: Math.min(c.position, c.duration), playbackRate: 1 });
      } catch(e){}
      var on = function(action, name){
        try { ms.setActionHandler(action, function(d){
          window.webkit.messageHandlers.musDJ.postMessage({type:'command', data:{ name: name, time: d && d.seekTime }});
        }); } catch(e){}
      };
      on('play','play'); on('pause','pause'); on('nexttrack','next'); on('previoustrack','previous'); on('seekto','seek');
    };
    setInterval(function(){
      var c = window.__musCard, ms = navigator.mediaSession;
      if (c && ms && (!ms.metadata || ms.metadata.title !== c.title)) {
        try {
          ms.metadata = new MediaMetadata({ title: c.title, artist: c.artist, album: c.album,
            artwork: c.artwork ? [{ src: c.artwork, sizes: '640x640' }] : [] });
        } catch(e){}
      }
    }, 2000);
    if (window.top !== window) {
      try { window.webkit.messageHandlers.musDJ.postMessage({type:'frame', data:{}}); } catch(e){}
    }
    """

    // MARK: Pagina (SDK + puente, acotada al DJ)

    private static let pageHTML = """
    <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=320"></head><body>
    <script>
    window.__musShouldSound = false;
    window.__musTokenCb = null;
    function musPost(type, data){ try { window.webkit.messageHandlers.musDJ.postMessage({type:type, data:data||{}}); } catch(e){} }
    var musTokenSeq = 0;
    window.__musTokenCbs = [];
    window.__musTokenCbFor = function(id, token){
      var list = window.__musTokenCbs || [];
      for (var i=0;i<list.length;i++){
        if (list[i].id === id){ var cb = list[i].cb; list.splice(i,1); try{ cb(token); }catch(e){} return; }
      }
    };
    window.__musDJDiag = function(){
      return JSON.stringify({spotify: typeof window.Spotify, player: !!musPlayer, ready: typeof musDeviceId !== 'undefined' && !!musDeviceId, visibility: document.visibilityState, href: location.href});
    };
    function musSnapshot(s){
      if (!s) return null;
      var t = s.track_window && s.track_window.current_track;
      return {
        paused: !!s.paused, position: s.position||0, duration: s.duration||(t?t.duration_ms:0),
        track: t ? { id:t.id, name:t.name, uri:t.uri, duration_ms:t.duration_ms||0,
          artists:(t.artists||[]).map(function(a){return a.name;}),
          album: t.album ? { name:t.album.name, image:((t.album.images || []).slice().sort(function(a,b){ return (b.width||0)-(a.width||0); })[0] || {}).url || null } : null } : null
      };
    }
    var musPlayer = null, musSilentEl = null;
    function musSilentStart(){
      try {
        if (!musSilentEl) {
          var rate = 8000, bytes = rate * 10;
          var buf = new ArrayBuffer(44 + bytes);
          var v = new DataView(buf);
          function ws(o, str){ for (var i=0;i<str.length;i++) v.setUint8(o+i, str.charCodeAt(i)); }
          ws(0,'RIFF'); v.setUint32(4, 36+bytes, true); ws(8,'WAVE'); ws(12,'fmt ');
          v.setUint32(16,16,true); v.setUint16(20,1,true); v.setUint16(22,1,true);
          v.setUint32(24,rate,true); v.setUint32(28,rate,true); v.setUint16(32,1,true); v.setUint16(34,8,true);
          ws(36,'data'); v.setUint32(40,bytes,true);
          for (var i=0;i<bytes;i++) v.setUint8(44+i, 128);
          var url = URL.createObjectURL(new Blob([buf], {type:'audio/wav'}));
          var a = document.createElement('audio');
          a.loop = true; a.preload = 'auto'; a.volume = 0.01;
          a.style.cssText = 'position:fixed;left:0;top:0;width:100%;height:100%;opacity:0;pointer-events:none;';
          a.src = url; document.body.appendChild(a); musSilentEl = a;
        }
        if (musSilentEl.paused) { var p = musSilentEl.play(); if (p && p.catch) p.catch(function(){}); }
      } catch(e){}
    }
    window.__musDJ = {
      activate: function(){
        musSilentStart();
        var p = null;
        try { if (musPlayer && musPlayer.activateElement) p = musPlayer.activateElement(); } catch(e){}
        var settle = Promise.race([Promise.resolve(p).catch(function(){}), new Promise(function(r){ setTimeout(r, 2300); })]);
        settle.then(function(){
          if (window.__musShouldSound) { try { musPlayer && musPlayer.resume(); } catch(e){} }
          musPost('activated', {});
        });
        return settle;
      },
      fetchState: function(){
        try {
          if (musPlayer && musPlayer.getCurrentState) {
            musPlayer.getCurrentState().then(function(s){ musPost('state', musSnapshot(s)); }).catch(function(){});
          }
        } catch(e){}
      },
      pause: function(){ try { musPlayer && musPlayer.pause(); } catch(e){} },
      resume: function(){ try { musPlayer && musPlayer.resume(); } catch(e){} },
      reconnect: function(){ try { musPlayer && musPlayer.connect(); } catch(e){} },
      renew: function(){ try { if (!musPlayer) return; musPlayer.disconnect(); setTimeout(function(){ try { musPlayer.connect(); } catch(e){} }, 300); } catch(e){} }
    };
    function musInitPlayer(){
      if (musPlayer) return;
      musPlayer = new Spotify.Player({
        name: '\(phoneName)',
        getOAuthToken: function(cb){ var id = ++musTokenSeq; window.__musTokenCbs.push({id:id, cb:cb}); musPost('token', {id:id}); },
        volume: 0.9
      });
      musPlayer.addListener('ready', function(e){ musPost('ready', {device_id: e.device_id}); });
      musPlayer.addListener('not_ready', function(e){ musPost('not_ready', {device_id: e.device_id}); });
      musPlayer.addListener('player_state_changed', function(s){ musPost('state', musSnapshot(s)); });
      musPlayer.addListener('initialization_error', function(e){ musPost('error', {kind:'init', message:String((e&&e.message)||e)}); });
      musPlayer.addListener('authentication_error', function(e){ musPost('error', {kind:'auth', message:String((e&&e.message)||e)}); });
      musPlayer.addListener('account_error', function(e){ musPost('error', {kind:'account', message:String((e&&e.message)||e)}); });
      musPlayer.addListener('playback_error', function(e){ musPost('error', {kind:'playback', message:String((e&&e.message)||e)}); });
      musPlayer.addListener('autoplay_failed', function(e){ musPost('error', {kind:'autoplay', message:String((e&&e.message)||e)}); });
      musPlayer.connect();
    }
    window.onSpotifyWebPlaybackSDKReady = musInitPlayer;
    (function(){
      if (window.Spotify && window.Spotify.Player) { musInitPlayer(); return; }
      var s = document.createElement('script');
      s.src = 'https://sdk.scdn.co/spotify-player.js'; s.async = true;
      s.onerror = function(){ musPost('error', {kind:'load', message:'SDK no cargo'}); };
      document.head.appendChild(s);
    })();
    </script></body></html>
    """
}

/// Puente JS -> Swift. WebKit entrega en el hilo principal en la practica;
/// el salto a MainActor del controlador hace el resto.
private final class DJBridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    nonisolated(unsafe) weak var owner: SpotifyWebDJController?

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        owner?.pageDied()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let owner, let body = message.body as? [String: Any] else { return }
        let name = message.name
        if body["type"] as? String == "frame" {
            let frame = message.frameInfo
            Task { @MainActor in owner.remember(frame: frame) }
            return
        }
        Task { @MainActor in
            owner.handleBridge(name: name, body: body)
        }
    }
}

/// Mini-barra del accesorio inferior cuando el DJ web suena sin canción de Koda en cola.
struct SpotifyDJMiniBar: View {
    let controller: SpotifyWebDJController
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    private var isInline: Bool { placement == .inline }

    var body: some View {
        HStack(spacing: 10) {
            ArtworkView(artwork: controller.artwork, size: isInline ? 28 : 36, cornerRadius: isInline ? 8 : 10)
            VStack(alignment: .leading, spacing: 1) {
                Text(controller.stateTitle.isEmpty ? controller.sourceName : controller.stateTitle)
                    .font(.subheadline.weight(.semibold)).lineLimit(1)
                if !isInline {
                    Text(controller.stateArtist.isEmpty ? "Spotify" : controller.stateArtist)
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
            .accessibilityLabel(controller.isPaused ? "Resume DJ" : "Pause DJ")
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
    }
}

/// La webview del DJ, siempre en la jerarquia (raiz) aunque invisible:
/// fuera de la jerarquia iOS la suspende y el audio se corta.
struct SpotifyDJWebHost: View {
    let controller: SpotifyWebDJController

    var body: some View {
        SpotifyDJWebRepresentable(controller: controller)
    }
}

#if os(iOS)
private struct SpotifyDJWebRepresentable: UIViewRepresentable {
    let controller: SpotifyWebDJController

    func makeUIView(context: Context) -> WKWebView {
        controller.webViewOrCreate()
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#else
private struct SpotifyDJWebRepresentable: NSViewRepresentable {
    let controller: SpotifyWebDJController

    func makeNSView(context: Context) -> WKWebView {
        controller.webViewOrCreate()
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#endif
