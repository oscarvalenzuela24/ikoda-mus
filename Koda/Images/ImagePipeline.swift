import ImageIO
import KodaCore
import MediaPlayer
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Loads artwork once, at the size it is drawn.
///
/// Decoding a 544px cover for a 48pt row wastes memory a long shelf cannot
/// afford, so images are downsampled while decoding and cached per size.
/// Downloads go through `URLCache`, so a relaunch draws from disk.
actor ImagePipeline {
    static let shared = ImagePipeline()

    private let session: URLSession
    // NSCache is thread-safe; it is read without hopping onto the actor for a view's first frame.
    private nonisolated(unsafe) let memory = NSCache<NSString, PlatformImage>()
    private var inFlight: [String: Task<PlatformImage?, Never>] = [:]
    private var persistInFlight: [String: Task<Bool, Never>] = [:]

    init() {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 16 << 20, diskCapacity: 300 << 20, directory: URL.cachesDirectory.appending(path: "artwork"))
        config.requestCachePolicy = .returnCacheDataElseLoad
        session = URLSession(configuration: config)
        memory.totalCostLimit = 80 << 20
    }

    /// Bytes of artwork kept on disk: URLCache + portadas persistidas de descargas.
    func diskUsage() -> Int {
        var total = session.configuration.urlCache?.currentDiskUsage ?? 0
        if let files = try? FileManager.default.contentsOfDirectory(at: Self.persistedDirectory, includingPropertiesForKeys: [.fileSizeKey]) {
            for file in files {
                total += (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            }
        }
        return total
    }

    /// Borra las portadas persistidas huerfanas (de descargas ya borradas):
    /// conserva solo los hashes que se le pasan (los de las canciones guardadas).
    func sweepPersisted(keeping hashes: Set<String>) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: Self.persistedDirectory, includingPropertiesForKeys: []) else { return }
        for file in files where file.lastPathComponent.hasPrefix("art-") && file.pathExtension == "jpg" {
            let hash = String(file.lastPathComponent.dropFirst(4).dropLast(4))
            if !hashes.contains(hash) { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// Forget every downloaded cover; they download again as they are shown.
    func clear() {
        session.configuration.urlCache?.removeAllCachedResponses()
        memory.removeAllObjects()
    }

    /// A cached image, without waiting; for the first frame of a view.
    nonisolated func cached(_ url: URL, pixels: Int) -> PlatformImage? {
        memory.object(forKey: Self.key(url, pixels) as NSString)
    }

    func image(_ url: URL, pixels: Int) async -> PlatformImage? {
        let key = Self.key(url, pixels)
        if let hit = memory.object(forKey: key as NSString) { return hit }
        if let running = inFlight[key] { return await running.value }
        // Leer+decodificar fuera del actor: la portada persistida se sirve primero
        // (cualquier variante, sin red) y el decode no serializa los demas loads.
        let session = self.session
        let task = Task<PlatformImage?, Never>.detached(priority: .utility) {
            if let local = Self.localImage(for: url, pixels: pixels) { return local }
            guard let (data, response) = try? await session.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return Self.downsample(data, pixels: pixels)
        }
        inFlight[key] = task
        let image = await task.value
        inFlight[key] = nil
        if let image {
            memory.setObject(image, forKey: key as NSString, cost: Self.cost(image))
        }
        return image
    }

    /// La portada tan grande como la haya (YouTube Music las tiene de unos 1400 px), para los
    /// clips de la Lock Screen. Con datos reducidos o sin red, la que se tenga. Si la canción está
    /// descargada con una pequeña, la grande la sustituye.
    func largest(_ artwork: Artwork) async -> PlatformImage? {
        let canonical = artwork.url(pixels: 720)
        let file = Self.persistedFile(forCanonical: canonical)
        let kept = Self.largeSize
        if let saved = Self.localImage(for: canonical, pixels: kept), max(saved.size.width, saved.size.height) >= 1000 { return saved }
        var request = URLRequest(url: artwork.url(pixels: kept))
        request.allowsConstrainedNetworkAccess = false
        request.timeoutInterval = 15
        if let (data, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200,
           let image = Self.downsample(data, pixels: kept) {
            if FileManager.default.fileExists(atPath: file.path) { try? data.write(to: file, options: .atomic) }
            return image
        }
        return await image(canonical, pixels: 720)
    }

    private static let largeSize = 1440

    // MARK: Portada persistida de descargas

    /// Donde viven los bytes de la foto de cada cancion descargada (AppSupport/Koda,
    /// junto al Audio): sin esto, "descargada" solo guardaba la URL y la foto
    /// dependia de una URLCache evictable y, encima, de la variante exacta pedida.
    nonisolated static var persistedDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "Koda/Artwork")
    }

    /// La misma imagen a 720 px, venga en la variante que venga (misma regla de
    /// hosts que `Artwork.url(pixels:)`): clave unica por portada.
    private nonisolated static func canonical720(_ url: URL) -> URL {
        let string = url.absoluteString
        if string.contains("i.scdn.co/image/") { return Artwork(url: url).url(pixels: 720) }
        guard string.contains("googleusercontent.com") || string.contains("ggpht.com"),
              let separator = string.lastIndex(of: "=") else { return url }
        let head = string[..<separator]
        var directives = String(string[separator...])
        directives = directives.replacingOccurrences(of: #"w\d+-h\d+"#, with: "w720-h720", options: .regularExpression)
        directives = directives.replacingOccurrences(of: #"(?<![a-z])s\d+"#, with: "s720", options: .regularExpression)
        return URL(string: head + directives) ?? url
    }

    private nonisolated static func persistedFile(forCanonical url: URL) -> URL {
        persistedDirectory.appending(path: "art-\(SmartCropLoader.hash(for: url)).jpg")
    }

    /// Hay bytes guardados de esta portada (marcador de reintento: lo que falta,
    /// se vuelve a intentar; no hace falta ningun flag aparte).
    nonisolated static func hasPersisted(artwork: Artwork) -> Bool {
        FileManager.default.fileExists(atPath: persistedFile(forCanonical: artwork.url(pixels: 720)).path)
    }

    /// La imagen persistida para cualquier variante/tamano pedido, sin red.
    nonisolated static func localImage(for url: URL, pixels: Int) -> PlatformImage? {
        let file = persistedFile(forCanonical: canonical720(url))
        guard let data = try? Data(contentsOf: file), !data.isEmpty else { return nil }
        return downsample(data, pixels: pixels)
    }

    /// Descarga y guarda la portada en grande, bajo su clave de siempre. Idempotente:
    /// si el fichero ya existe no toca la red (dedupe por album incluido).
    func persist(artwork: Artwork) async -> Bool {
        let canonical = artwork.url(pixels: 720)
        let file = Self.persistedFile(forCanonical: canonical)
        if FileManager.default.fileExists(atPath: file.path) { return true }
        // Dedupe en vuelo: dos canciones del mismo album que terminan a la vez
        // no descargan ni escriben la misma portada dos veces (el await de red
        // suspende el actor y sin esto la segunda pasaba el chequeo de fichero).
        let key = canonical.absoluteString
        if let running = persistInFlight[key] { return await running.value }
        let large = artwork.url(pixels: Self.largeSize)
        let task = Task<Bool, Never> {
            guard let (data, response) = try? await session.data(from: large),
                  (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else { return false }
            try? FileManager.default.createDirectory(at: Self.persistedDirectory, withIntermediateDirectories: true)
            do {
                try data.write(to: file, options: .atomic)
                return true
            } catch {
                return false
            }
        }
        persistInFlight[key] = task
        let result = await task.value
        persistInFlight[key] = nil
        return result
    }

    /// The request handler runs on a MediaPlayer queue, so it must not be main-actor isolated.
    nonisolated static func nowPlayingArtwork(_ image: PlatformImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
    }

    /// Bytes the decoded image holds: images are made one point per pixel.
    private nonisolated static func cost(_ image: PlatformImage) -> Int {
        Int(image.size.width * image.size.height * 4)
    }

    private static func key(_ url: URL, _ pixels: Int) -> String { "\(pixels)|\(url.absoluteString)" }

    private nonisolated static func downsample(_ data: Data, pixels: Int) -> PlatformImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return PlatformImage(cgImage: cg)
    }
}
