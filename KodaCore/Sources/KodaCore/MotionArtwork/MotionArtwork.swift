import AVFoundation
import Foundation
import ImageIO
import os

private let log = Logger(subsystem: "Koda", category: "MotionArtwork")

/// Animated album covers, as Music shows them: found in Apple Music's public catalogue with
/// the anonymous token Music on the web uses, and kept as local video files, because the
/// Lock Screen will only take a file and a file loops without going back to the network.
///
/// No account and no listening history leave the device beyond the catalogue search itself;
/// on disk are the token, every lookup's answer (with a cover or without), the loops and
/// their still frames (oldest dropped past `budget`). Each song is asked about once in a long
/// while, and an album's cover once found serves every song on it. Every failure is the
/// still cover, never a playback problem.
public actor MotionArtwork {
    public typealias Shape = MotionArtworkCatalog.Shape
    public typealias Covers = MotionArtworkCatalog.Covers

    private let directory: URL
    /// Purgeable sibling for loops of songs that are only streaming (§82.34): they
    /// serve the Lock Screen now but are not kept; downloaded songs persist above.
    private let transientDirectory: URL
    /// Wi-Fi and Ethernet only, and never in Low Data Mode.
    private let unmetered: URLSession
    /// Cellular too, still never in Low Data Mode.
    private let anyNetwork: URLSession
    /// Loops kept on disk; past it the least recently shown go.
    private let budget: Int
    /// The album of a song that came without one, from YouTube: covers are matched by album.
    /// Throws when it can't be asked now, so a network failure isn't remembered as no album.
    public typealias AlbumFinder = @Sendable (_ videoId: String) async throws -> AlbumRef?
    private let findAlbum: AlbumFinder?

    private var token: String?
    private var lookups: [String: Lookup] = [:]
    private var lookupsLoaded = false
    private var inFlight: [String: Task<CoversOutcome, Never>] = [:]
    private var downloads: [String: Task<URL?, Never>] = [:]
    /// After a failure, no new lookups for a minute, so every skip doesn't become another request.
    private var quietUntil = Date.distantPast

    private struct Lookup: Codable {
        var covers: Covers?
        var until: Date
    }

    private var artists: [String: ArtistLookup] = [:]
    private var artistsLoaded = false
    private var artistsInFlight: [String: Task<AppleArtist?, Never>] = [:]

    private struct ArtistLookup: Codable {
        var artist: AppleArtist?
        var until: Date
    }

    /// An artist's page changes more than an album's cover: a new release, a new portrait.
    static let artistFoundFor: TimeInterval = 7 * 86400

    /// A found cover is trusted for half a year (Apple doesn't take them down); an album
    /// without one is asked again after two weeks, in case one was added.
    static let foundFor: TimeInterval = 180 * 86400
    static let missingFor: TimeInterval = 14 * 86400

    public init(directory: URL, transientDirectory: URL? = nil, budget: Int = 500 << 20, findAlbum: AlbumFinder? = nil) {
        self.directory = directory
        self.transientDirectory = transientDirectory ?? directory
        self.budget = budget
        self.findAlbum = findAlbum
        // §82.34: kept loops/posters persist like downloads (AppSupport, excluded
        // from backup) — in Caches iOS purged them between sessions and downloaded
        // loops simply vanished, reading as 'never downloaded'.
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var directoryCopy = directory
        try? directoryCopy.setResourceValues(excluded)
        func session(allowsCellular: Bool) -> URLSession {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.allowsConstrainedNetworkAccess = false
            configuration.allowsExpensiveNetworkAccess = allowsCellular
            // §82.32: the web token's script bundle is ~3.4 MB; 10 s starved it on
            // slower links and every lookup re-paid (and re-failed) the scrape.
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 120
            configuration.httpCookieAcceptPolicy = .never
            return URLSession(configuration: configuration)
        }
        unmetered = session(allowsCellular: false)
        anyNetwork = session(allowsCellular: true)
    }

    // MARK: Finding the cover

    /// What a lookup concluded (§82.31): `.found` the album's covers; `.none` — searched
    /// and concluded (the exact recording matched but its album publishes no motion art,
    /// remembered for weeks per song AND album; or a metadata miss, remembered briefly);
    /// `.retry` — transient (network not allowed now, a failed search in its quiet
    /// period, album metadata not resolvable yet): nothing is remembered, so the caller
    /// can re-ask and Apple art can still land during the same play.
    public enum CoversOutcome: Sendable {
        case found(Covers)
        case none
        case retry
    }

    /// The animated covers of the album `song` is on, or nil when it has none (most don't).
    public func covers(for song: Song, allowsCellular: Bool) async -> Covers? {
        if case .found(let covers) = await coversOutcome(for: song, allowsCellular: allowsCellular) { return covers }
        return nil
    }

    public func coversOutcome(for song: Song, allowsCellular: Bool) async -> CoversOutcome {
        loadLookups()
        // Known by its id first: the same song can reach the player without its album (some
        // lists leave it out), and the answer found when it had one still holds.
        if let known = lookups[song.id], known.until > .now, let covers = known.covers { return .found(covers) }
        // Another song from the same album already settled it: the cover (or its
        // definitive absence) is the album's, and a verified album answer beats a
        // per-song nil learned earlier from worse metadata (§82.31). Empty album ids
        // (imports) never key the shared album slot (§82.32).
        if let album = song.album?.id, !album.isEmpty, let known = lookups[Self.albumKey(album)], known.until > .now {
            if let covers = known.covers {
                remember(song.id, known)
                return .found(covers)
            }
            return .none
        }
        // A per-song nil (definitive or short-lived) still valid.
        if let known = lookups[song.id], known.until > .now { return .none }
        // Failure quiet period BEFORE any finder/search work (§82.31): the album finder
        // is YouTube (ungated) and used to write 14-day nils during catalogue cooldowns
        // without any Apple search running at all.
        guard Date.now >= quietUntil else { return .retry }
        var song = song
        // Album missing, or present with an empty title (imports build title: ""):
        // ask YouTube for the album. A finder nil is NOT proof of a lone upload (the
        // panel may simply lack the album link), so it stays uncached as `.retry`.
        if MotionArtworkCatalog.normalized(song.album?.title ?? "").isEmpty, let findAlbum {
            let found: AlbumRef?
            do { found = try await findAlbum(song.id) } catch { return .retry }
            guard let album = found else { return .retry }
            song.album = album
            if let known = lookups[Self.albumKey(album.id)], known.until > .now {
                if let covers = known.covers {
                    remember(song.id, known)
                    return .found(covers)
                }
                return .none
            }
        }
        // Sin album (ni resoluble por el finder) aun se busca (§82.33): la etapa
        // suelta empareja por titulo+artista+duracion con album unico con motion.
        guard MotionArtworkCatalog.isSearchable(song) else { return .retry }
        if let running = inFlight[song.id] { return await running.value }
        let task = Task { await lookUp(song, session: allowsCellular ? anyNetwork : unmetered) }
        inFlight[song.id] = task
        let outcome = await task.value
        inFlight[song.id] = nil
        return outcome
    }

    /// Every YouTube album whose animated covers are already found, by its `MPRE…` id.
    public func knownAlbumCovers() -> [String: Covers] {
        loadLookups()
        var found: [String: Covers] = [:]
        for (key, lookup) in lookups where key.hasPrefix("album:") {
            if let covers = lookup.covers { found[String(key.dropFirst("album:".count))] = covers }
        }
        return found
    }

    /// A YouTube album's animated covers as already found, without asking anything: for a page
    /// that lays itself out around the loop from the start rather than shifting when it arrives.
    public func knownCovers(album youTubeAlbum: String) -> Covers? {
        loadLookups()
        return lookups[Self.albumKey(youTubeAlbum)]?.covers
    }

    private enum Outcome {
        case found(Covers)
        /// The exact recording matched (in EITHER stage), but its album publishes no
        /// motion art: definitive, remembered per song and per album (missingFor).
        case definitiveNone
        /// The searches ran and nothing matched (metadata miss): NOT a conclusion.
        /// Never cached (§82.32): the 1-hour cache of §82.31 locked a song out of
        /// Apple art for an hour per miss with no retry — reported on device.
        case metadataMiss
        /// Transient (network policy, failure in quiet period): ask again later.
        case retry
    }

    private func lookUp(_ song: Song, session: URLSession) async -> CoversOutcome {
        switch await search(song, session: session) {
        case .found(let covers):
            let lookup = Lookup(covers: covers, until: .now + Self.foundFor)
            remember(song.id, lookup)
            if let album = song.album?.id, !album.isEmpty { remember(Self.albumKey(album), lookup) }
            log.info("Animated cover found for \(song.title, privacy: .public)")
            AutoMixLog.note("lock-art found title=\(song.title) album=\(covers.albumID) shapes=\(covers.masters.keys.map(\.rawValue).sorted().joined(separator: ","))")
            return .found(covers)
        case .definitiveNone:
            let lookup = Lookup(covers: nil, until: .now + Self.missingFor)
            remember(song.id, lookup)
            if let album = song.album?.id, !album.isEmpty { remember(Self.albumKey(album), lookup) }
            log.info("No animated cover (album matched) for \(song.title, privacy: .public)")
            AutoMixLog.note("lock-art definitive-none title=\(song.title)")
            return .none
        case .metadataMiss:
            log.info("No catalogue match for \(song.title, privacy: .public); uncached")
            AutoMixLog.note("lock-art metadata-miss title=\(song.title) album=\(song.album?.title ?? "-") artist=\(song.artistLine)")
            return .retry
        case .retry:
            AutoMixLog.note("lock-art retry title=\(song.title)")
            return .retry
        }
    }

    private func search(_ song: Song, session: URLSession) async -> Outcome {
        // Stage 1: title + artist. Stage 2 (§82.31): album in the term, wider limit.
        // §82.32: stage 2 runs whenever stage 1 found no covers — a stage-1 match on
        // the motionless single must not short-circuit the motion album at rank 11+.
        // §82.33: then the device's own storefront (same two stages), for albums
        // named or only present regionally. Definitive only when stages matched
        // something without motion art. Last, the loose stage for album-less songs.
        var stages = [MotionArtworkCatalog.searchURL(for: song), MotionArtworkCatalog.albumSearchURL(for: song)]
        if let region = MotionArtworkCatalog.deviceStorefront() {
            stages.append(MotionArtworkCatalog.searchURL(for: song, storefront: region))
            stages.append(MotionArtworkCatalog.albumSearchURL(for: song, storefront: region))
        }
        var matched = false
        for url in stages {
            guard let url else { continue }
            switch await catalogue(url, session: session) {
            case .json(let json):
                if let covers = MotionArtworkCatalog.covers(in: json, for: song) { return .found(covers) }
                if MotionArtworkCatalog.hasMatch(in: json, for: song) { matched = true }
            case .notNow:
                return .retry
            case .failed(let retryAfter):
                quietUntil = .now + Self.quiet(retryAfter)
                return .retry
            }
        }
        if !matched, MotionArtworkCatalog.normalized(song.album?.title ?? "").isEmpty,
           let url = MotionArtworkCatalog.searchURL(for: song) {
            switch await catalogue(url, session: session) {
            case .json(let json):
                if let covers = MotionArtworkCatalog.coversLoose(in: json, for: song) {
                    AutoMixLog.note("lock-art loose-found title=\(song.title) album=\(covers.albumID)")
                    return .found(covers)
                }
            case .notNow:
                return .retry
            case .failed(let retryAfter):
                quietUntil = .now + Self.quiet(retryAfter)
                return .retry
            }
        }
        return matched ? .definitiveNone : .metadataMiss
    }

    /// How long to stay quiet after a failed search: Apple's Retry-After when it sends
    /// one (429s), floored at a minute and capped at five (§82.31).
    private static func quiet(_ retryAfter: TimeInterval?) -> TimeInterval {
        min(max(retryAfter ?? 60, 60), 300)
    }

    private enum Fetched {
        case json(JSON)
        case notNow
        case failed(retryAfter: TimeInterval?)
    }

    /// One request to the catalogue with Music on the web's token, read again once if it was
    /// withdrawn early.
    private func catalogue(_ url: URL, session: URLSession) async -> Fetched {
        for attempt in 0..<2 {
            let bearer: String
            switch await webToken(session: session) {
            case .success(let found): bearer = found
            case .failure(let error): return failure(error, while: "reading Music on the web's token")
            }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            request.setValue("https://music.apple.com", forHTTPHeaderField: "Origin")
            request.setValue("https://music.apple.com/", forHTTPHeaderField: "Referer")
            do {
                let (data, response) = try await session.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 401 || status == 403 {
                    // The token was withdrawn early: forget it and read the current one, once.
                    forgetToken()
                    if attempt == 0 { continue }
                }
                if status == 429 {
                    // Rate limited (§82.31): honour Retry-After instead of re-asking in 60 s.
                    let retryAfter = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                    log.error("Catalogue answered HTTP 429")
                    return .failed(retryAfter: retryAfter)
                }
                guard (200..<300).contains(status) else {
                    log.error("Catalogue answered HTTP \(status)")
                    return .failed(retryAfter: nil)
                }
                guard let json = try? JSON(data: data) else {
                    log.error("Catalogue answer was not JSON")
                    return .failed(retryAfter: nil)
                }
                return .json(json)
            } catch {
                return failure(error, while: "asking the catalogue")
            }
        }
        return .failed(retryAfter: nil)
    }

    private func failure(_ error: Error, while doing: String) -> Fetched {
        if let urlError = error as? URLError, urlError.networkUnavailableReason != nil { return .notNow }
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return .notNow }
        log.error("Animated covers failed \(doing, privacy: .public): \(error.localizedDescription, privacy: .public)")
        return .failed(retryAfter: nil)
    }

    // MARK: Artists

    /// What Apple Music says about a YouTube artist (moving portrait, bio, colours, newest
    /// release), or nil when it has no artist that is them. `titles` are the YouTube artist's
    /// own song and album titles, read only when the catalogue has to be asked, to tell their
    /// Apple artist from others with the same name. Remembered for a week, or two when none.
    public func artist(_ channelID: String, name: String, allowsCellular: Bool,
                       titles: @escaping @Sendable () async -> [String]) async -> AppleArtist? {
        loadArtists()
        if let known = artists[channelID], known.until > .now { return known.artist }
        if let running = artistsInFlight[channelID] { return await running.value }
        // Past its week, what was found still shows until the catalogue answers otherwise.
        guard Date.now >= quietUntil else { return artists[channelID]?.artist }
        let session = allowsCellular ? anyNetwork : unmetered
        let task = Task { await lookUpArtist(channelID, name: name, titles: titles, session: session) }
        artistsInFlight[channelID] = task
        let found = await task.value
        artistsInFlight[channelID] = nil
        return found ?? artists[channelID]?.artist
    }

    /// The artist as last found, without asking anything: for a page that opens drawn.
    public func knownArtist(_ channelID: String) -> AppleArtist? {
        loadArtists()
        return artists[channelID]?.artist
    }

    private func lookUpArtist(_ channelID: String, name: String, titles: @Sendable () async -> [String],
                              session: URLSession) async -> AppleArtist? {
        guard let searchURL = MotionArtworkCatalog.artistSearchURL(name: name) else { return nil }
        let candidates: [String]
        switch await catalogue(searchURL, session: session) {
        case .json(let json): candidates = MotionArtworkCatalog.artistCandidates(in: json, name: name)
        case .notNow: return nil
        case .failed(let retryAfter):
            quietUntil = .now + Self.quiet(retryAfter)
            return nil
        }
        var found: AppleArtist?
        if let url = MotionArtworkCatalog.artistsURL(ids: candidates) {
            let known = await titles()
            // Without the YouTube artist's titles nothing can be confirmed; ask again next time.
            guard !known.isEmpty else { return nil }
            switch await catalogue(url, session: session) {
            case .json(let json): found = MotionArtworkCatalog.artist(in: json, candidates: candidates, titles: known)
            case .notNow: return nil
            case .failed(let retryAfter):
                quietUntil = .now + Self.quiet(retryAfter)
                return nil
            }
        }
        rememberArtist(channelID, ArtistLookup(artist: found, until: .now + (found == nil ? Self.missingFor : Self.artistFoundFor)))
        log.info("\(found == nil ? "No Apple artist" : found?.motion == nil ? "Apple artist found" : "Apple artist with motion found") for \(name, privacy: .public)")
        return found
    }

    private var artistsFile: URL { directory.appending(path: "artists.json") }

    private func loadArtists() {
        guard !artistsLoaded else { return }
        artistsLoaded = true
        guard let data = try? Data(contentsOf: artistsFile),
              let saved = try? JSONDecoder().decode([String: ArtistLookup].self, from: data) else { return }
        // A found artist outlives its week here so a page can open drawn; the catalogue is asked again anyway.
        artists = saved.filter { $0.value.artist != nil || $0.value.until > .now }
    }

    private func rememberArtist(_ channelID: String, _ lookup: ArtistLookup) {
        artists[channelID] = lookup
        if artists.count > 600 {
            let oldest = artists.sorted { $0.value.until < $1.value.until }.prefix(artists.count - 500)
            for (id, _) in oldest { artists[id] = nil }
        }
        let found = artists
        let file = artistsFile
        let directory = directory
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(found) else { return }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }

    // MARK: The loop file

    /// A local file of the album's `shape` loop, at least about `pixels` across, downloading it
    /// if no file that size is kept yet. Nil when it can't be had now.
    /// `persist` (§82.34): downloaded songs keep their loop in the persistent
    /// directory; streaming-only songs download to the purgeable transient one
    /// (served now, not kept — space).
    public func loop(_ covers: Covers, shape: Shape, pixels: Int, allowsCellular: Bool, persist: Bool = true) async -> URL? {
        if let kept = keptLoop(covers.albumID, shape: shape, pixels: pixels) {
            touch(kept)
            return kept
        }
        guard let master = covers.masters[shape] else { return nil }
        let key = "\(covers.albumID)-\(shape.rawValue)-\(persist ? "p" : "t")"
        if let running = downloads[key] { return await running.value }
        let session = allowsCellular ? anyNetwork : unmetered
        let task = Task { await download(master, albumID: covers.albumID, shape: shape, pixels: pixels, session: session, persist: persist) }
        downloads[key] = task
        let file = await task.value
        downloads[key] = nil
        return file
    }

    /// A loop already kept for the album and shape (either directory, persistent
    /// first on ties), if one is about as large as asked or larger.
    private func keptLoop(_ albumID: String, shape: Shape, pixels: Int) -> URL? {
        let wanted = Int(Double(min(pixels, MotionArtworkCatalog.largestWidth)) * 0.85)
        let prefix = "\(albumID)-\(shape.rawValue)-"
        var best: (URL, Int)?
        for dir in [directory, transientDirectory] {
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            for file in files {
                let name = file.deletingPathExtension().lastPathComponent
                guard file.pathExtension == "mp4", name.hasPrefix(prefix), let width = Int(name.dropFirst(prefix.count)) else { continue }
                if width >= wanted, best == nil || width < best!.1 { best = (file, width) }
            }
            if transientDirectory == directory { break }
        }
        return best?.0
    }

    private func download(_ master: URL, albumID: String, shape: Shape, pixels: Int, session: URLSession, persist: Bool) async -> URL? {
        do {
            let (ladder, _) = try await session.data(from: master)
            let variants = MotionArtworkCatalog.variants(master: master, playlist: String(decoding: ladder, as: UTF8.self))
            guard let variant = MotionArtworkCatalog.pick(variants, pixels: pixels) else {
                log.error("Animated cover's ladder had no usable rung")
                AutoMixLog.note("lock-loop fail album=\(albumID) shape=\(shape.rawValue) reason=ladder rungs=\(variants.count)")
                return nil
            }
            let (media, _) = try await session.data(from: variant.url)
            let mediaText = String(decoding: media, as: UTF8.self)
            let destDir = persist ? directory : transientDirectory
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let destination = destDir.appending(path: "\(albumID)-\(shape.rawValue)-\(variant.width).mp4")
            // The largest rung taken is about 25 MB; anything far past that isn't a cover.
            if let file = MotionArtworkCatalog.singleFile(media: variant.url, playlist: mediaText) {
                let (temporary, response) = try await session.download(from: file)
                defer { try? FileManager.default.removeItem(at: temporary) }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let size = (try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard (200..<300).contains(status), size > 0, size < 48 << 20 else {
                    log.error("Animated cover download answered HTTP \(status), \(size) bytes")
                    AutoMixLog.note("lock-loop fail album=\(albumID) shape=\(shape.rawValue) http=\(status) bytes=\(size)")
                    return nil
                }
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: temporary, to: destination)
                log.info("Kept a \(variant.width)px \(shape.rawValue, privacy: .public) loop, \(size) bytes")
                AutoMixLog.note("lock-loop kept album=\(albumID) shape=\(shape.rawValue) w=\(variant.width) bytes=\(size)")
                trim()
                return destination
            }
            // §82.33: segmented ladder (init + media segments) — concatenated in
            // playlist order they are one playable fragmented MP4. Some albums'
            // editorialVideo moved to segmented encodes; singleFile alone lost them.
            guard let stitched = try? await stitch(variant.url, playlist: mediaText, session: session, in: destDir) else {
                log.error("Animated cover isn't one file and segments did not stitch; keeping the still cover")
                AutoMixLog.note("lock-loop fail album=\(albumID) shape=\(shape.rawValue) reason=stitch")
                return nil
            }
            defer { try? FileManager.default.removeItem(at: stitched) }
            let size = (try? stitched.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size > 0, size < 48 << 20 else { return nil }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: stitched, to: destination)
            log.info("Stitched a \(variant.width)px \(shape.rawValue, privacy: .public) loop, \(size) bytes")
            AutoMixLog.note("lock-loop stitched album=\(albumID) shape=\(shape.rawValue) w=\(variant.width) bytes=\(size)")
            trim()
            return destination
        } catch {
            _ = failure(error, while: "downloading a loop")
            AutoMixLog.note("lock-loop fail album=\(albumID) shape=\(shape.rawValue) err=\(error.localizedDescription)")
            return nil
        }
    }

    /// Downloads a segmented ladder's init + media segments in playlist order and
    /// concatenates them into one file (§82.33). Same size cap as the single-file path.
    private func stitch(_ media: URL, playlist: String, session: URLSession, in dir: URL) async throws -> URL {
        var parts: [URL] = []
        for raw in playlist.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-MAP:") {
                if let uri = line.split(separator: "\"").dropFirst().first.map(String.init),
                   let url = URL(string: uri, relativeTo: media)?.absoluteURL, MotionArtworkCatalog.isMediaURL(url) {
                    parts.append(url)
                }
            } else if !line.isEmpty, !line.hasPrefix("#") {
                if let url = URL(string: line, relativeTo: media)?.absoluteURL, MotionArtworkCatalog.isMediaURL(url) {
                    parts.append(url)
                }
            }
        }
        guard !parts.isEmpty else { throw URLError(.badServerResponse) }
        // Byte-range style misrouted here (same URI repeated): it IS one file —
        // download it once, never concatenate copies of the whole file (§82.34).
        if Set(parts).count == 1, let only = parts.first { parts = [only] }
        let temporary = dir.appending(path: "stitch-\(UUID().uuidString).mp4")
        FileManager.default.createFile(atPath: temporary.path, contents: nil)
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        var total = 0
        for part in parts {
            let (data, response) = try await session.data(from: part)
            guard (200..<300).contains((response as? HTTPURLResponse)?.statusCode ?? 0) else { throw URLError(.badServerResponse) }
            total += data.count
            guard total < 48 << 20 else { throw URLError(.badServerResponse) }
            try handle.write(contentsOf: data)
        }
        return temporary
    }

    // MARK: The still frame

    /// The loop's first frame as an image, for the Lock Screen to show while the loop loads:
    /// kept beside the loops, so it is fetched once per album and shape.
    /// `persist` (§82.34): downloaded songs' posters land in the persistent
    /// directory; streaming-only posters serve from (and write to) the transient.
    public func previewImage(_ covers: Covers, shape: Shape, pixels: Int, allowsCellular: Bool, persist: Bool = true) async -> Data? {
        let name = "\(covers.albumID)-\(shape.rawValue)-preview.jpg"
        // A kept poster in EITHER directory serves (§82.34) — persistent first.
        for dir in [directory, transientDirectory] {
            let file = dir.appending(path: name)
            if let kept = try? Data(contentsOf: file), !kept.isEmpty {
                // §82.32: a kept poster is validated, not trusted — an undecodable or
                // wrong-aspect file used to poison this shape forever (the system
                // silently rejects animated artwork whose preview aspect is wrong).
                if Self.validStill(kept, shape: shape) {
                    touch(file)
                    return kept
                }
                try? FileManager.default.removeItem(at: file)
            }
            if transientDirectory == directory { break }
        }
        let file = (persist ? directory : transientDirectory).appending(path: name)
        if let url = covers.preview(shape, pixels: min(max(pixels, 1), MotionArtworkCatalog.largestWidth)) {
            let session = allowsCellular ? anyNetwork : unmetered
            if let (data, response) = try? await session.data(from: url),
               (200..<300).contains((response as? HTTPURLResponse)?.statusCode ?? 0), !data.isEmpty,
               Self.validStill(data, shape: shape) {
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: file, options: .atomic)
                return data
            }
        }
        // No (usable) template: the first frame of an already-kept loop IS the
        // poster (§82.32) — better than no Apple shape at all.
        if let loop = keptLoop(covers.albumID, shape: shape, pixels: 1),
           let data = Self.firstFrameJPEG(loop, shape: shape) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
            return data
        }
        return nil
    }

    /// A decodable still at (about) the shape's aspect — the system's one contract
    /// for preview frames (§82.32).
    private static func validStill(_ data: Data, shape: Shape) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as NSDictionary?,
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, w > 0, h > 0 else { return false }
        let ratio = Double(w) / Double(h)
        return abs(ratio - shape.aspect) / shape.aspect <= 0.02
    }

    private static func firstFrameJPEG(_ loop: URL, shape: Shape) -> Data? {
        let asset = AVURLAsset(url: loop)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        guard let cg = try? generator.copyCGImage(at: .zero, actualTime: nil) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        let data = out as Data
        return validStill(data, shape: shape) ? data : nil
    }

    /// Whether a loop file for this shape is already kept (any size).
    public func hasKeptLoop(_ covers: Covers, shape: Shape) -> Bool {
        keptLoop(covers.albumID, shape: shape, pixels: 1) != nil
    }

    /// Stamp of the kept poster+loop behind a shape, for the animated artworkID
    /// (§82.32): the system re-asks handlers only when the ID changes, so the ID
    /// must change exactly when usable assets land (mus learned this empirically).
    public func assetStamp(_ covers: Covers, shape: Shape) -> String {
        func stamp(_ file: URL) -> String {
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return "0" }
            return "\(values.fileSize ?? 0)x\(Int(values.contentModificationDate?.timeIntervalSince1970 ?? 0))"
        }
        let name = "\(covers.albumID)-\(shape.rawValue)-preview.jpg"
        let preview = [directory, transientDirectory]
            .map { $0.appending(path: name) }
            .first { (try? $0.resourceValues(forKeys: [.fileSizeKey])) != nil } ?? directory.appending(path: name)
        let loop = keptLoop(covers.albumID, shape: shape, pixels: 1).map(stamp) ?? "0"
        return "\(stamp(preview))x\(loop)"
    }

    private func touch(_ file: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: file.path)
    }

    /// Past the budget, the loops shown longest ago go first.
    private func trim() {
        trim(directory, budget: budget)
        // §82.34: streaming-only loops are transient and trimmed tighter.
        if transientDirectory != directory { trim(transientDirectory, budget: 150 << 20) }
    }

    private func trim(_ dir: URL, budget: Int) {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else { return }
        var loops = files.filter { ["mp4", "jpg"].contains($0.pathExtension) }.map { file -> (URL, Int, Date) in
            let values = try? file.resourceValues(forKeys: Set(keys))
            return (file, values?.fileSize ?? 0, values?.contentModificationDate ?? .distantPast)
        }
        loops.sort { $0.2 < $1.2 }
        var total = loops.reduce(0) { $0 + $1.1 }
        for (file, size, _) in loops where total > budget {
            try? FileManager.default.removeItem(at: file)
            total -= size
        }
    }

    // MARK: Remembered lookups

    private var lookupsFile: URL { directory.appending(path: "lookups.json") }

    /// Every answer survives a relaunch: a kept loop plays offline and on cellular without
    /// asking the catalogue again, and songs without one aren't asked about on every launch.
    private func loadLookups() {
        guard !lookupsLoaded else { return }
        lookupsLoaded = true
        guard let data = try? Data(contentsOf: lookupsFile),
              let saved = try? JSONDecoder().decode([String: Lookup].self, from: data) else {
            Self.markLookupsPurged(directory: directory)
            return
        }
        lookups = saved.filter { $0.value.until > .now }
        // §82.32: nils written before the outcome split (14 days for EVERY miss)
        // are dropped once — positives stay. A sidecar version marks it done, so
        // definitive nils written by current code are never purged again.
        if (try? String(contentsOf: Self.lookupsVersionFile(directory: directory), encoding: .utf8)) != "2" {
            lookups = lookups.filter { $0.value.covers != nil }
            Self.markLookupsPurged(directory: directory)
        }
    }

    private static func lookupsVersionFile(directory: URL) -> URL {
        directory.appending(path: "lookups.version")
    }

    private static func markLookupsPurged(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? "2".write(to: lookupsVersionFile(directory: directory), atomically: true, encoding: .utf8)
    }

    private func remember(_ songID: String, _ lookup: Lookup) {
        lookups[songID] = lookup
        if lookups.count > 8000 {
            let oldest = lookups.sorted { $0.value.until < $1.value.until }.prefix(lookups.count - 6000)
            for (id, _) in oldest { lookups[id] = nil }
        }
        let found = lookups
        let file = lookupsFile
        let directory = directory
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(found) else { return }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }

    private static func albumKey(_ youTubeAlbum: String) -> String { "album:\(youTubeAlbum)" }

    // MARK: The token

    private var tokenFile: URL { directory.appending(path: "token") }

    private func forgetToken() {
        token = nil
        try? FileManager.default.removeItem(at: tokenFile)
    }

    private func webToken(session: URLSession) async -> Result<String, Error> {
        if let token, MotionArtworkCatalog.isUsableToken(token, now: .now) { return .success(token) }
        if let saved = try? String(contentsOf: tokenFile, encoding: .utf8), MotionArtworkCatalog.isUsableToken(saved, now: .now) {
            token = saved
            return .success(saved)
        }
        do {
            let page = try await webPage(URL(string: "https://music.apple.com")!, session: session)
            guard let path = MotionArtworkCatalog.scriptPath(inPage: page),
                  let scriptURL = URL(string: "https://music.apple.com" + path) else {
                log.error("Music on the web named no script bundle; no animated covers")
                return .failure(URLError(.cannotParseResponse))
            }
            let script = try await webPage(scriptURL, session: session)
            guard let found = MotionArtworkCatalog.webToken(inScript: script, now: .now) else {
                log.error("Music on the web's script held no usable token; no animated covers")
                return .failure(URLError(.cannotParseResponse))
            }
            token = found
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? found.write(to: tokenFile, atomically: true, encoding: .utf8)
            return .success(found)
        } catch {
            return .failure(error)
        }
    }

    /// A page of Music on the web. It redirects its root to a storefront path; a redirect
    /// anywhere other than music.apple.com is refused rather than followed.
    private func webPage(_ url: URL, session: URLSession) async throws -> String {
        let (data, response) = try await session.data(from: url, delegate: StayOnMusicWeb.shared)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let final = http.url, MotionArtworkCatalog.isWebURL(final) else {
            throw URLError(.badServerResponse)
        }
        return String(decoding: data, as: UTF8.self)
    }
}

private final class StayOnMusicWeb: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = StayOnMusicWeb()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let url = request.url, MotionArtworkCatalog.isWebURL(url) else { return nil }
        return request
    }
}
