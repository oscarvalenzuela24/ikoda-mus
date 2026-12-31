import KodaCore
#if os(iOS)
import UIKit
#endif
import MediaPlayer
import SwiftUI

/// The app's long-lived objects, shared through the environment.
@MainActor
@Observable
final class AppModel {
    let music: YouTubeMusic
    let player: Player
    let library: Library
    let lyrics = LyricsClient()
    /// Animated album covers; the loops live in Caches, which the system may clear.
    let motionArtwork: MotionArtwork
    /// Albums whose animated covers are known, by YouTube album id, read once at launch and added
    /// to as pages find them: an album page lays itself out around the tall loop from its first
    /// frame when it's known, rather than shifting when it arrives.
    @ObservationIgnored var albumMotion: [String: MotionArtwork.Covers] = [:]
    let sleepTimer: SleepTimer
    /// Everyone who uses Koda on this device; the library is the active profile's.
    let roster: ProfileRoster
    let profilePhotos: ProfilePhotos
    /// The active profile's Home, shared by the phone's tab and the Mac's page; a new one per profile.
    private(set) var home: HomeModel
    let settings = AppSettings()
    let downloads: Downloads
    /// La capa Spotify de mus: cuenta (OAuth PKCE), Web API (Connect/Alexa,
    /// catalogo, DJ) y el puente catalogo->motor de YouTube de Koda.
    let spotifyAuth: SpotifyAuth
    let spotifyAPI: SpotifyAPIClient
    let spotifyPlayback: SpotifyPlayback
    /// Catalogo de Spotify compartido por Home y la pestana (una carga, TTL).
    let spotifyCatalogue: SpotifyCatalogue
    /// Reproducir, descargar y Me gusta desde las pantallas de Spotify.
    let spotify = SpotifyActions()
    /// DJ de Spotify con voz dentro de la app (WKWebView + SDK en local, solo iOS).
    let spotifyDJ: SpotifyWebDJController?
    /// Sesion de Spotify sonando fuera (Alexa/app), reflejada en el reproductor.
    let spotifyExternal: SpotifyExternalSessionController?
    /// mus en la tele como salida de la musica (solo iPhone).
    let tv: TVSession?
    /// Lo que suena en otro aparato y se maneja desde aqui: la tele o un altavoz de Spotify.
    var remoteSession: (any RemoteSession)? {
        if let tv, tv.isActive { return tv }
        if let spotifyExternal, spotifyExternal.isActive { return spotifyExternal }
        return nil
    }
    let lastFM: LastFM
    /// Album and playlist track lists kept for listening with no connection (OfflinePages.swift).
    let offlinePages: OfflinePages
    /// The mix made from downloads (OfflineDJSession.swift), shown at the top of Radio.
    let offlineDJ = OfflineDJSession()
    /// Limusic on the computer as a remote and a place to carry on (Settings → Ordenador).
    let deviceLink: DeviceLink
    /// The video player, beside the songs' (Koda/Video).
    let videos: VideoPlayback
    /// The playing song on Discord; the Mac only, where the Discord app takes it from Koda directly.
    let discord: DiscordPresence?

    var isNowPlayingPresented = false
    /// A song list is selecting (iPhone): the mini player steps away with the tab bar, as
    /// Music's does, or it sat over the selection's action bar.
    var isSelectingSongs = false
    /// The panel Now Playing should show when it next opens or is already open: the Mac's
    /// player bar and menu bar open lyrics and the queue directly.
    var requestedPanel: NowPlayingView.Panel?
    /// The Mac's lyrics or queue beside the page, as Music shows them; nil when closed.
    var sidePanel: MacSidePanel?
    /// Profile and Settings, opened from Home or from the Mac's Settings menu item.
    var isProfilePresented = false
    /// File → New Playlist… on the Mac: the window asks for the name.
    var isNamingPlaylist = false
    /// A sidebar place for the Mac's window to go to, asked for from elsewhere, e.g. Settings.
    var requestedMacSection: MacSection?
    /// The playing song's colours, kept ready for Now Playing while it is closed.
    let nowPlayingPalette = PaletteModel()
    /// New releases of Koda: installed on the Mac, announced on the iPhone.
    let updates = UpdateCenter()
    /// Set to switch tabs from anywhere, e.g. "Go to artist" inside Now Playing.
    var selectedTab: AppTab = .home
    /// A page to open on the current tab's stack.
    var pendingRoute: Route?
    /// Songs waiting for the listener to pick a playlist for them.
    var playlistTarget: PlaylistTarget?
    /// A shared link that could not be opened, shown as an alert.
    var linkError: String?
    /// The sheet that adds a profile, asked for from a toolbar menu, the profile page or the Mac's sidebar.
    var isAddingProfile = false
    /// The pane the Mac's Settings window should show when it next opens or is already open.
    var requestedSettingsPane: MacSettingsPane?
    /// Onboarding over the app: the whole welcome on a first launch, or only taste setup when
    /// asked for again from Settings.
    var onboarding: OnboardingView.Start?
    /// Signed-in profiles' cookies (see Accounts.swift).
    let keychain: AccountKeychain
    /// The active profile's library is being brought in step with its account.
    var isSyncingAccount = false
    /// Session changes and writes to the account, one at a time and in the order asked, so a
    /// like is always sent as the profile it was made in, even after a quick switch.
    @ObservationIgnored var accountWork: Task<Void, Never>?
    /// The Keychain was locked when the active profile's session was read; read it again when the app comes back.
    @ObservationIgnored var needsSessionRead = false
    @ObservationIgnored var lastAccountSync: [UUID: Date] = [:]
    @ObservationIgnored var syncTask: Task<Void, Never>?
    /// Numbers each sync, so one that was overtaken doesn't clear `isSyncingAccount` for the next.
    @ObservationIgnored var syncRound = 0
    /// Each signed-in profile's `AccountMirror`, read from its folder on first use.
    @ObservationIgnored var mirrors: [UUID: AccountMirror] = [:]
    /// When a play has been heard long enough to go to the account's YouTube history.
    @ObservationIgnored var historyThreshold = HeardThreshold()
    /// Channels subscribed to or left from Koda this run, by id: newer than any page loaded
    /// before the change, so every page shows the same answer.
    var subscriptions: [String: Bool] = [:]
    /// The channels the active account subscribes to (the Mac's sidebar, the iPhone's Library);
    /// nil until asked for, empty signed out.
    var subscribedChannels: [ChannelRef]?
    var channelsByUpload: [ChannelRef] = []
    /// The active profile's video feeds, kept while the app runs: switching modes or sidebar
    /// places shows them at once instead of asking YouTube again.
    @ObservationIgnored private var videoFeeds: [VideoFeedModel.Kind: VideoFeedModel] = [:]
    /// Videos rated from Koda this run, by id, for the same reason.
    var videoRatings: [String: LikeStatus] = [:]
    /// Videos known to be in the account's Watch Later (true) or taken out (false): saved or
    /// removed from Koda this run, or seen on the Watch Later page. YouTube's other pages don't say.
    var watchLater: [String: Bool] = [:]
    /// The muted preview a video thumbnail plays while the pointer rests on it (Mac).
    let videoPreview = VideoHoverPreview()
    /// The video being reported to the account's YouTube history, and whose account it is.
    @ObservationIgnored var videoHistory: (session: VideoWatchSession, profile: UUID)?
    /// The widgets (iPhone and Mac), kept in step from here.
    @ObservationIgnored private var widgetBridge: WidgetBridge?
    #if os(iOS)
    /// The iPhone's downloads Live Activity.
    @ObservationIgnored private var downloadActivity: DownloadActivityController?
    #endif

    struct PlaylistTarget: Identifiable {
        let id = UUID()
        let songs: [Song]
        /// The Mac's New Playlist… asks only for a name; everything else opens the playlist checklist.
        var onlyNew = false
    }

    init() {
        let directory = URL.applicationSupportDirectory.appending(path: "Koda")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let keychain = AccountKeychain(directory: directory)
        self.keychain = keychain
        music = YouTubeMusic(accounts: AccountSessions(store: keychain))
        // A song that reached the player without its album is asked about once, so it can have its cover too.
        // Loops/posters persistentes en AppSupport (§82.34): en Caches iOS los purgaba
        // entre sesiones y los loops 'descargados' desaparecian.
        motionArtwork = MotionArtwork(directory: directory.appending(path: "MotionArtwork"),
                                      transientDirectory: URL.cachesDirectory.appending(path: "MotionArtworkTransient")) { [music] id in
            try await music.songDetails(id)?.album
        }
        player = Player(music: music, storageDirectory: directory)
        offlinePages = OfflinePages(directory: directory.appending(path: "Pages"))
        let spotifyAuth = SpotifyAuth(directory: directory)
        self.spotifyAuth = spotifyAuth
        let spotifyAPI = SpotifyAPIClient(auth: spotifyAuth)
        self.spotifyAPI = spotifyAPI
        self.spotifyPlayback = SpotifyPlayback(api: spotifyAPI, music: music, directory: directory.appending(path: "Spotify/Matches"))
        self.spotifyCatalogue = SpotifyCatalogue(api: spotifyAPI, directory: directory.appending(path: "Spotify/Catalogue"))
        settings.onArtworkSettingsChanged = { [weak pl = player] in pl?.refreshAnimatedArtwork() }
        if spotifyAuth.isConnected {
            Task { await spotifyAuth.refreshProfile() }
        }
        videos = VideoPlayback(music: music)
        let spotifyDJController = Platform.isMac ? nil : SpotifyWebDJController(auth: spotifyAuth, api: spotifyAPI, player: player)
        self.spotifyDJ = spotifyDJController
        let externalController = Platform.isMac ? nil : SpotifyExternalSessionController(auth: spotifyAuth, api: spotifyAPI, player: player)
        self.spotifyExternal = externalController
        externalController?.webDJ = spotifyDJController
        spotifyDJController?.externalSession = externalController
        #if os(iOS)
        let tvSession: TVSession? = TVSession(player: player, name: UIDevice.current.name)
        #else
        let tvSession: TVSession? = nil
        #endif
        self.tv = tvSession
        externalController?.tv = tvSession
        spotifyDJController?.tv = tvSession
        tvSession?.stopOthers = { [weak spotifyDJController, weak externalController] in
            spotifyDJController?.stop()
            externalController?.stop(pauseDevice: true)
        }
        tvSession?.isDJHere = { [weak spotifyDJController] in spotifyDJController?.isActive == true }
        tvSession?.startDJHere = { [weak spotifyDJController] in
            Task { await spotifyDJController?.start() }
        }
        tvSession?.authorizeDJ = { [spotifyAuth] in try await spotifyAuth.authorizeTelevision(challenge: $0) }
        // Desconexion SIEMPRE por el mismo camino (manual o auto invalid_grant/client):
        // DJ y sesion externa paran y el catalogo se invalida.
        spotifyAuth.onDisconnected = { [weak spotifyDJController, weak externalController, weak spotifyCatalogue] in
            spotifyDJController?.stop()
            externalController?.stop()
            spotifyCatalogue?.invalidate()
        }
        // Before profiles the name lived in the defaults and the library at the top of the folder;
        // the roster moves both into the first profile.
        roster = ProfileRoster(root: directory, legacyName: UserDefaults.standard.string(forKey: "koda.profile.name"))
        profilePhotos = ProfilePhotos(roster: roster)
        library = Library(directory: roster.folder(for: roster.activeID))
        home = HomeModel(profile: roster.activeID)
        sleepTimer = SleepTimer(player: player)
        sleepTimer.remote = { [weak tvSession, weak externalController] in
            if let tvSession, tvSession.isActive { return tvSession }
            if let externalController, externalController.isActive { return externalController }
            return nil
        }
        sleepTimer.dj = spotifyDJController
        let settings = settings
        // Songs can be gigabytes; they come back from YouTube, so they stay out of iCloud backups.
        var audioDirectory = directory.appending(path: "Audio")
        try? FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? audioDirectory.setResourceValues(values)
        let audio = AudioStore(directory: audioDirectory, cacheLimit: settings.cacheLimit.rawValue)
        player.audioStore = audio
        let lyricsClient = lyrics
        downloads = Downloads(store: audio, music: music, onDownloaded: { [motionArtwork, player] song in
            // Foto y letra quedan en disco para escuchar sin conexion. La foto
            // primero y persistida como fichero (antes solo URLCache evictable a
            // 600px, y Smart Crop pedia la variante 720: offline no habia portada).
            if let artwork = song.artwork {
                // Sin warm a 600: image() ya sirve desde el fichero persistido al
                // momento de necesitarlo (decodificarlo aqui era CPU/cache gratis).
                _ = await ImagePipeline.shared.persist(artwork: artwork)
            }
            _ = await lyricsClient.lyrics(for: song, sources: settings.lyricsSources)
            // Y si el album trae Animated Art de Apple, su loop vertical y su
            // poster quedan guardados con la descarga: en la Lock Screen sale
            // el arte ya hecho tambien sin conexion. Perezoso y deduplicado por
            // album dentro de MotionArtwork; respeta el ajuste (Off = ni se busca).
            if settings.animatedArt != .off, song.album != nil,
               let covers = await motionArtwork.covers(for: song, allowsCellular: settings.animatedArt.allowsCellular) {
                // Todas las formas a 1080 (§82.31): a 720 el keptLoop exigia el
                // 85% y el handler de la Lock pedia mas y descargaba en fondo
                // (o devolvia nil y el sistema caia al cuadrado).
                for shape in covers.masters.keys.sorted { $0.rawValue < $1.rawValue } {
                    _ = await motionArtwork.loop(covers, shape: shape, pixels: 1080, allowsCellular: settings.animatedArt.allowsCellular)
                    _ = await motionArtwork.previewImage(covers, shape: shape, pixels: 720, allowsCellular: settings.animatedArt.allowsCellular)
                }
            }
            // Portada extendida guardada con la descarga (§82.34): clips Smart Crop
            // persistentes para la Lock offline; las de streaming no se guardan.
            await SmartCropFallback.generateForDownload(song)
            // Measured while the file is fresh, so AutoMix and the offline DJ are ready for it.
            _ = await player.analysis(of: song)
        })
        // Barrido de portadas persistidas huerfanas al arrancar (de descargas ya
        // borradas o cuyo hook aterrizo tras el borrado): hashes de las guardadas,
        // calculado en el task (no en el arranque: un SHA por cancion en main).
        let songsAtLaunch = downloads.songs
        Task.detached(priority: .utility) {
            let keepHashes = Set(songsAtLaunch.compactMap { $0.artwork.map { SmartCropLoader.hash(for: $0.url(pixels: 720)) } })
            if !keepHashes.isEmpty || FileManager.default.fileExists(atPath: ImagePipeline.persistedDirectory.path) {
                await ImagePipeline.shared.sweepPersisted(keeping: keepHashes)
            }
        }
        spotifyPlayback.willPlay = { [weak spotifyDJController, weak externalController] in
            spotifyDJController?.stop()
            externalController?.stop(pauseDevice: true)
        }
        player.onUnplayable = { [spotifyPlayback] song in spotifyPlayback.forget(song) }
        player.onResume = { [weak videos] in videos?.pause() }
        tvSession?.remote.library = library
        tvSession?.onSongStarted = { [library] song in
            if settings.savesListeningHistory { library.recordPlay(song) }
        }
        offlineDJ.restoreTransitions(player)
        #if os(iOS)
        let deviceName = UIDevice.current.name
        #else
        let deviceName = "mus"
        #endif
        deviceLink = DeviceLink(player: player, name: deviceName)
        player.onSongStarted = { [library, videos, offlineDJ, weak spotifyDJController, weak externalController] song in
            offlineDJ.songStarted(song)
            // Koda suena: fuera cede la escena al momento (el DJ web para, y
            // la sesion externa se pausa en su dispositivo para no duplicar).
            spotifyDJController?.stop()
            externalController?.stop(pauseDevice: true)
            // A song and a video never play over each other.
            videos.pause()
            if settings.savesListeningHistory { library.recordPlay(song) }
        }
        videos.onWatch = { [library, weak spotifyDJController, weak externalController, weak tvSession] video in
            spotifyDJController?.stop()
            externalController?.stop(pauseDevice: true)
            tvSession?.stop()
            if settings.savesListeningHistory { library.recordWatch(video) }
        }
        videos.resumePosition = { [library] id in library.videoProgress[id]?.resumeAt }
        videos.onProgress = { [library] id, position, duration in
            if settings.savesListeningHistory { library.setProgress(position, of: duration, for: id) }
        }
        videos.autoplays = { settings.autoplaysVideos }
        videos.defaultQuality = { settings.videoQuality }
        videos.skipsSponsors = { settings.skipsSponsors }
        videos.pauseMusic = { [player] in
            if player.wantsToPlay { player.togglePlayPause(from: "a video starting") }
        }
        player.onListened = { [library] song, seconds in
            if settings.savesListeningHistory { library.addListening(seconds, to: song) }
        }
        player.isUnwanted = { [library] song in library.isHidden(song) }
        let lastFM = LastFM(directory: directory)
        self.lastFM = lastFM
        player.onItemStarted = { [lastFM, player] item in
            let song = item.song
            lastFM.started(item.id, artist: song.scrobbleArtist, track: song.title, album: song.album?.title ?? "",
                           duration: song.duration ?? player.duration, isVideo: song.isVideo)
        }
        lastFM.isPaused = !settings.savesListeningHistory
        // Plays that waited out a network failure or a rate limit go when it's over.
        Task { [lastFM] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(300))
                lastFM.syncSoon()
            }
        }
        player.onItemHeard = { [lastFM, player] item, seconds in
            let song = item.song
            lastFM.heard(seconds, of: item.id, artist: song.scrobbleArtist, track: song.title, album: song.album?.title ?? "",
                         duration: song.duration ?? player.duration, isVideo: song.isVideo)
        }
        // Paused listening history keeps the song off Discord too, as it does Last.fm.
        discord = Platform.isMac
            ? DiscordPresence(isAllowed: { [settings] in settings.sharesOnDiscord && settings.savesListeningHistory }, player: player)
            : nil
        if Platform.isMac, UserDefaults.standard.object(forKey: "volume") != nil {
            player.volume = UserDefaults.standard.float(forKey: "volume")
        }
        player.artworkLoader = { @MainActor url in
            guard let image = await ImagePipeline.shared.image(url, pixels: 600) else { return nil }
            return ImagePipeline.nowPlayingArtwork(image)
        }
        spotify.app = self
        spotifyExternal?.report = { [weak self] in self?.spotify.say($0) }
        let songStarted = player.onSongStarted
        player.onSongStarted = { [weak self] song in
            songStarted?(song)
            self?.prepareCovers()
        }
        player.animatedArtworkLoader = { @MainActor [weak self] song in
            guard let self else { return AnimatedArtworkPublication(artwork: [:], applePending: false) }
            return await LockScreenAnimatedArt.artwork(for: song, app: self)
        }
        // Descargas completas sin letra guardada (hook perdido al cerrar): recalientar en segundo plano.
        // Acotado a 20 al arrancar: con bibliotecas enormes, recalientar todo de golpe
        // compite en red con el primer toque (resolver/stream) y lo puede sonar a fallo.
        let downloadedSongs = downloads.songs.filter { downloads.state(of: $0) == .downloaded }
        let lyricSources = settings.lyricsSources
        if !downloadedSongs.isEmpty {
            Task.detached(priority: .utility) {
                // Hasta 20 fetches por arranque recorriendo TODAS: las ya
                // guardadas no gastan cupo (con prefix(20) previo, la 21+ no se
                // recalentaba nunca). Igual criterio que la foto de abajo.
                var fetched = 0
                for song in downloadedSongs where fetched < 20 {
                    if await lyricsClient.isCached(song: song, sources: lyricSources) == false {
                        _ = await lyricsClient.lyrics(for: song, sources: lyricSources)
                        fetched += 1
                    }
                }
            }
        }
        // Lo mismo con la foto de las ya descargadas (las descargadas antes de que
        // se persistiera nunca pasaron por el hook): filtrar las que no tienen
        // fichero y acotar a 20 por arranque; lo persistido sale del filtro, asi
        // que cada arranque avanza hasta cubrir la biblioteca sin machacar la red.
        let downloadedArtworkSongs = downloadedSongs
        if !downloadedArtworkSongs.isEmpty {
            Task.detached(priority: .utility) {
                // Filtrar por fichero ausente fuera del arranque (stat+hash por
                // cancion): hasta 20 persistencias por arranque, progresivo.
                var persisted = 0
                for song in downloadedArtworkSongs where persisted < 20 {
                    if let artwork = song.artwork, !ImagePipeline.hasPersisted(artwork: artwork) {
                        _ = await ImagePipeline.shared.persist(artwork: artwork)
                        persisted += 1
                    }
                }
                #if os(iOS)
                // Las portadas de la Lock Screen de versiones anteriores se rehacen unas pocas
                // por arranque; mientras, sirven las que ya estaban.
                try? await Task.sleep(for: .seconds(20))
                var remade = 0
                for song in downloadedArtworkSongs where remade < 15 && SmartCropFallback.needsMaking(song) {
                    guard !SmartCropLoader.isBackgrounded else { return }
                    await SmartCropFallback.generateForDownload(song)
                    remade += 1
                }
                #endif
            }
        }
        connectAccounts()
        Task { [weak self, motionArtwork] in
            guard settings.animatedArt != .off else { return } // sin loops de Apple no hace falta el indice
            let known = await motionArtwork.knownAlbumCovers()
            self?.albumMotion.merge(known) { found, _ in found }
        }
        widgetBridge = WidgetBridge(player: player, library: library)
        updates.beforeRelaunch = { [weak self] in self?.saveState() }
        offlineDJ.app = self
        updates.start()
        #if os(iOS)
        downloadActivity = DownloadActivityController(downloads: downloads)
        #endif
        if settings.mode == .video { selectedTab = .videos }
        // Someone upgrading already has a library; the welcome is for a new install.
        if !settings.hasSeenOnboarding {
            if library.liked.isEmpty, library.recent.isEmpty, roster.profiles.count == 1, !roster.active.isSignedIn {
                onboarding = .welcome
            } else {
                settings.hasSeenOnboarding = true
            }
        }
    }

    /// Make another profile the active one: its library replaces this one's everywhere at once,
    /// with no network, so a switch works offline and lands on the next frame. The queue keeps
    /// playing; what is listened to from here on counts for the new profile. Its account, if it
    /// has one, signs requests from here on and its library is brought in step behind.
    func switchProfile(to id: UUID) {
        guard id != roster.activeID, let profile = roster.profile(id) else { return }
        let leaving = roster.active
        forgetVideoState()
        library.open(directory: roster.folder(for: id))
        home = HomeModel(profile: id)
        roster.setActive(id)
        moveSession(from: leaving, to: profile)
    }

    /// Delete a profile and what it keeps on this device; another takes over if it was active.
    func deleteProfile(_ id: UUID) {
        guard let profile = roster.profile(id) else { return }
        var next: KodaProfile?
        let deleted = roster.delete(id) { nextID in
            library.open(directory: roster.folder(for: nextID))
            home = HomeModel(profile: nextID)
            next = roster.profile(nextID)
        }
        guard deleted else { return }
        forgetVideoState()
        Snapshot.remove("home-\(id.uuidString)")
        forgetAccount(of: id)
        if let next { moveSession(from: profile, to: next) }
    }

    /// A video feed, made once per profile and kept.
    func videoFeed(_ kind: VideoFeedModel.Kind) -> VideoFeedModel {
        if let feed = videoFeeds[kind] { return feed }
        let feed = VideoFeedModel(kind: kind)
        videoFeeds[kind] = feed
        return feed
    }

    /// The channels the account subscribes to, from YouTube's sidebar (A to Z); none signed out.
    /// `channelsByUpload` is the same list with those that posted lately first, for the Mac sidebar.
    func loadSubscribedChannels() async {
        let profile = roster.active
        guard profile.isSignedIn, !profile.isExpired else {
            channelsByUpload = []
            return subscribedChannels = []
        }
        await accountWork?.value
        // The Subscriptions page's feed when it's loaded, so opening it costs nothing more.
        let shown = videoFeeds[.subscriptions]?.videos ?? []
        async let guide = try? music.subscribedChannels()
        async let fetched = shown.isEmpty ? try? music.videoSubscriptions() : nil
        let found = await guide
        let channels = found ?? subscribedChannels ?? []
        let page = await fetched
        let feed = shown.isEmpty ? page?.videos ?? [] : shown
        guard roster.activeID == profile.id else { return }
        subscribedChannels = channels
        channelsByUpload = ChannelRef.byLatestUpload(channels, feed: feed)
    }

    /// Another profile's feeds, subscriptions and ratings aren't this one's.
    private func forgetVideoState() {
        videoFeeds = [:]
        subscribedChannels = nil
        channelsByUpload = []
        subscriptions = [:]
        videoRatings = [:]
        watchLater = [:]
    }

    /// Open a page from outside a navigation stack: closes Now Playing and pushes it on the current tab.
    func open(_ route: Route) {
        isNowPlayingPresented = false
        pendingRoute = route
    }

    /// Open Now Playing on one of its panels.
    /// Manda una reproduccion concreta a un dispositivo y la refleja aqui.
    func sendToDevice(deviceId: String, name: String? = nil, uris: [String]? = nil, contextUri: String? = nil, offsetUri: String? = nil, positionMs: Int? = nil) async throws {
        let used = try await spotifyAPI.onDevice(deviceId, name: name ?? "", repeatable: true) {
            try await spotifyAPI.play(deviceId: $0, uris: uris, contextUri: contextUri, offsetUri: offsetUri, positionMs: positionMs)
        }
        spotifyExternal?.adopt(deviceId: used, name: name ?? "")
    }

    /// Transfiere la sesion de Spotify a un dispositivo (mus: PUT /me/player)
    /// y la refleja aqui.
    func transferToDevice(deviceId: String, name: String? = nil) async throws {
        let used = try await spotifyAPI.onDevice(deviceId, name: name ?? "", repeatable: true) {
            try await spotifyAPI.transfer(deviceIds: [$0], play: true)
        }
        spotifyExternal?.adopt(deviceId: used, name: name ?? "")
    }

    /// DJ en un dispositivo Spotify (Alexa/app): refleja la sesion aqui.
    func playDJOnDevice(_ device: SpotifyDevice) async throws {
        let used = try await spotifyAPI.onDevice(device.id, name: device.name, repeatable: true) {
            try await spotifyPlayback.playDJ(onDevice: $0, player: player)
        }
        spotifyExternal?.adopt(deviceId: used, name: device.name)
    }

    /// Destino elegido por el toque: con la sesion externa activa manda alla
    /// (contexto+offset en playlists, uris desde el toque en listas, tope 100
    /// como mus); sin externo, el camino local de siempre. Los botones que
    /// dicen "aqui"/"sin voz" NO pasan por aqui (intencion local explicita).
    /// Si el envio REST falla se propaga el error, sin caer a local en silencio
    /// (mus), SALVO que el aparato ya no exista (404/sin dispositivo): ahi se
    /// suelta su reflejo y suena aqui, para no dejar al usuario sin musica por
    /// una sesion externa caducada.
    @discardableResult
    func playSpotifyTracks(_ tracks: [SpotifyTrack], startIndex: Int = 0, contextUri: String? = nil) async throws -> Bool {
        if let ext = spotifyExternal, ext.isActive, !ext.deviceId.isEmpty, spotifyDJ?.isActive != true {
            do {
                if let contextUri, tracks.indices.contains(startIndex) {
                    do {
                        try await sendToDevice(deviceId: ext.deviceId, name: ext.deviceName, contextUri: contextUri, offsetUri: tracks[startIndex].uri)
                    } catch SpotifyError.http(let code, _) where [400, 403, 404].contains(code) {
                        // Listas que Spotify no deja abrir a otras apps: sus canciones, una a una.
                        try await sendToDevice(deviceId: ext.deviceId, name: ext.deviceName, uris: tracks[startIndex...].prefix(100).map(\.uri))
                    }
                } else {
                    let uris = Array(tracks.dropFirst(max(0, startIndex)).prefix(100)).map(\.uri)
                    guard !uris.isEmpty else { return false }
                    try await sendToDevice(deviceId: ext.deviceId, name: ext.deviceName, uris: uris)
                }
                return true
            } catch let error as SpotifyError {
                let deviceGone: Bool
                switch error {
                case .noDevice, .deviceGone: deviceGone = true
                case .http(let code, _): deviceGone = code == 404
                default: deviceGone = false
                }
                guard deviceGone else { throw error }
                spotify.say("«\(ext.deviceName)» no responde: suena en este iPhone.")
                ext.stop()
            }
        }
        return await spotifyPlayback.playTracks(tracks, player: player, startIndex: startIndex)
    }

    /// Al volver a la app: si Spotify ya suena fuera, se adopta en el reproductor.
    func refreshExternalOnForeground() async {
        await spotifyExternal?.refreshFromSystem()
    }

    /// Una sesion externa refleja: el reproductor abre aunque no haya cola local.
    /// El DJ web (sin cancion de Koda) tambien abre el reproductor en modo musica.
    var nowPlayingExternalActive: Bool { remoteSession != nil || spotifyDJ?.isActive == true }

    func showNowPlaying(_ panel: NowPlayingView.Panel) {
        guard player.current != nil || nowPlayingExternalActive else { return }
        requestedPanel = panel
        isNowPlayingPresented = true
    }

    /// The Lock Screen covers of what plays and what comes next, made while the app is open.
    func prepareCovers() {
        #if os(iOS)
        guard settings.smartArtworkEnabled, remoteSession == nil, let current = player.current else { return }
        SmartCropFallback.prepare([current] + player.upcoming.prefix(8).map(\.song)) { [downloads] in downloads.state(of: $0) == .downloaded }
        #endif
    }

    /// Lyrics or the queue: beside the page on the Mac (the same one again closes it), in Now
    /// Playing on the iPhone.
    func toggleLyricsOrQueue(_ panel: MacSidePanel) {
        guard player.current != nil || nowPlayingExternalActive else { return }
        if Platform.isMac {
            sidePanel = sidePanel == panel ? nil : panel
        } else {
            showNowPlaying(panel == .lyrics ? .lyrics : .queue)
        }
    }

    /// Switch tabs from the menu bar, closing Now Playing if it covers them.
    func go(to tab: AppTab) {
        isNowPlayingPresented = false
        settings.mode = tab.mode
        selectedTab = tab
    }

    enum Collection {
        case album(AlbumSummary)
        case playlist(PlaylistSummary)
    }

    /// Play an album or playlist from its card, without opening its page.
    func playCollection(_ collection: Collection, shuffled: Bool = false) {
        Task {
            do {
                let songs = switch collection {
                case .album(let album): try await albumPage(album).songs
                case .playlist(let playlist): try await playlistPage(playlist.id).songs
                }
                guard !songs.isEmpty else { return }
                player.play(songs, startAt: shuffled ? Int.random(in: 0..<songs.count) : 0, shuffled: shuffled)
            } catch {
                linkError = error.friendlyMessage
            }
        }
    }

    /// The playlist checklist for the songs: tick or untick each playlist, Koda's and the account's.
    func addToPlaylist(_ songs: [Song]) {
        guard !songs.isEmpty else { return }
        playlistTarget = PlaylistTarget(songs: songs)
    }

    /// A new playlist from the songs (on the Mac, the small sheet that asks for its name).
    func newPlaylist(with songs: [Song]) {
        guard !songs.isEmpty else { return }
        playlistTarget = PlaylistTarget(songs: songs, onlyNew: true)
    }

    /// Open a YouTube, YouTube Music or koda:// link: a song plays with its radio, anything else opens its page.
    @discardableResult
    func open(_ url: URL) -> Bool {
        // The share extension hands a link over inside one of Koda's own.
        let url = YouTubeLink.unwrapped(url)
        guard let link = YouTubeLink(url) else { return false }
        // From YouTube itself, with Video Mode on, a video is one to watch and a channel a
        // channel; from YouTube Music, or with videos off, they are a song and an artist.
        if settings.videoModeEnabled, YouTubeLink.isVideoSite(url) {
            switch link {
            case .song(let videoId):
                showVideoSide()
                open(.video(Video(id: videoId, title: "")))
                return true
            case .artist(let channelId):
                showVideoSide()
                open(.channel(id: channelId, name: ""))
                return true
            case .album, .playlist:
                break
            }
        }
        openLink(link)
        return true
    }

    /// The iPhone's video tabs, for a page that belongs there; the Mac has one sidebar for both.
    private func showVideoSide() {
        if !Platform.isMac, settings.mode != .video { go(to: .videos) }
    }

    func openLink(_ link: YouTubeLink) {
        switch link {
        case .song(let videoId):
            Task { await playLinkedSong(videoId) }
        case .album(let browseId):
            open(.album(AlbumSummary(id: browseId, title: "", artistLine: "")))
        case .playlist(let id):
            open(.playlist(PlaylistSummary(id: id, title: "")))
        case .artist(let channelId):
            open(.artist(ArtistSummary(id: channelId, name: "")))
        }
    }

    /// A video id alone carries no title or artist; its radio starts with the song itself, which has both.
    private func playLinkedSong(_ videoId: String) async {
        do {
            let radio = try await music.radio(for: videoId)
            guard let seed = radio.songs.first(where: { $0.id == videoId }) ?? radio.songs.first else {
                linkError = "That song isn't available."
                return
            }
            player.play([seed] + radio.songs.filter { $0.id != seed.id })
            isNowPlayingPresented = true
        } catch {
            linkError = error.friendlyMessage
        }
    }

    /// The app is leaving the screen: write what is only kept in memory.
    func saveState() {
        player.persistQueueNow()
        spotifyPlayback.flush()
        library.flush()
        downloads.store.flush()
        Task { await lyrics.flushCache() }
        if Platform.isMac { UserDefaults.standard.set(player.volume, forKey: "volume") }
    }
}

/// The iPhone's tabs: Home, Library and Search in music mode; Videos, Subscriptions, the
/// watched list and Search in video mode.
enum AppTab: Hashable {
    case home, radio, library, spotify, search
    case videos, subscriptions, watched, videoSearch

    var mode: AppSettings.Mode {
        switch self {
        case .home, .radio, .library, .spotify, .search: .music
        case .videos, .subscriptions, .watched, .videoSearch: .video
        }
    }
}
