#if os(iOS)
import KodaCore
import MediaPlayer
import UIKit

/// Lo bueno de mus dentro de Koda: el clip 1x1/3x4 se genera desde la portada
/// estatica con el motor Smart Crop (decision automatica por portada) y se
/// registra igual que los loops de Apple, para Now Playing y la Lock Screen.
/// Es el motor primario de portadas en este fork: no depende del ajuste de
/// Animated Art (Apple), que queda como relleno opcional. Los videos no se
/// recortan nunca (su portada es un fotograma 16:9, no una caratula).
enum SmartCropFallback {
    /// Streaming-only clips (§82.34): purgeable cache, trimmed by the loader.
    nonisolated private static var directory: URL {
        URL.cachesDirectory.appending(path: "SmartCrop")
    }

    /// Downloaded songs' clips (§82.34): AppSupport, excluded from backup — they
    /// survive cache purges so the offline Lock Screen keeps its extended art.
    nonisolated private static let persistentDirectory: URL = {
        let dir = URL.applicationSupportDirectory.appending(path: "Koda/SmartCrop")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var dirCopy = dir
        try? dirCopy.setResourceValues(values)
        return dir
    }()

    nonisolated private static func storageDirectory(persist: Bool) -> URL {
        persist ? persistentDirectory : directory
    }

    /// Both homes, persistent first: serving checks everywhere, writing picks one.
    nonisolated private static var allDirectories: [URL] { [persistentDirectory, directory] }

    /// The clip on disk for a shape, wherever it is kept; its date is touched, since the 400 MB
    /// trim goes by last use. With the app open one decided without Vision doesn't count: asking
    /// for it makes the final one.
    nonisolated private static func kept(_ shape: MotionArtwork.Shape, hash: String, allowProvisional: Bool) -> URL? {
        let name = shape == .tall ? SmartCropFiles.tall(hash) : SmartCropFiles.square(hash)
        for directory in allDirectories {
            let file = directory.appendingPathComponent(name)
            guard exists(file) else { continue }
            if shape == .tall, !allowProvisional, exists(directory.appendingPathComponent(SmartCropFiles.provisional(hash))) { continue }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            return file
        }
        return nil
    }

    /// A clip made by an earlier version: shown until the new one can be made (offline, say).
    nonisolated private static func legacy(_ shape: MotionArtwork.Shape, hash: String) -> URL? {
        let name = shape == .tall ? SmartCropFiles.legacyTall(hash) : SmartCropFiles.legacySquare(hash)
        return allDirectories.map { $0.appendingPathComponent(name) }.first(where: exists)
    }

    nonisolated private static func exists(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }

    nonisolated private static func coverHash(of artwork: Artwork) -> String { SmartCropLoader.hash(for: artwork.url(pixels: 720)) }

    /// Makes the clips (`shape` nil = both) from the largest cover there is.
    nonisolated private static func make(for song: Song, shape: MotionArtwork.Shape?, persist: Bool) async {
        guard !song.isVideo, let artwork = song.artwork, let image = await ImagePipeline.shared.largest(artwork) else { return }
        _ = await SmartCropLoader.makeClips(image: image, hash: coverHash(of: artwork), directory: storageDirectory(persist: persist),
                                            allowBackground: true, shape: shape)
    }

    /// Una cancion RECIEN DESCARGADA (§82.34): su portada queda persistente para la Lock Screen
    /// offline. Lo llama el hook de descarga.
    static func generateForDownload(_ song: Song) async {
        await make(for: song, shape: nil, persist: true)
    }

    /// Whether a downloaded song's clips are still an earlier version's, or were never made.
    nonisolated static func needsMaking(_ song: Song) -> Bool {
        guard !song.isVideo, let artwork = song.artwork else { return false }
        return kept(.tall, hash: coverHash(of: artwork), allowProvisional: false) == nil
    }

    private static var preparing: Task<Void, Never>?

    /// The covers of the songs that come next, decided while the app is open: Vision doesn't run
    /// with the phone locked, which is just when they show.
    static func prepare(_ songs: [Song], isDownloaded: @escaping @MainActor (Song) -> Bool) {
        preparing?.cancel()
        guard !SmartCropLoader.isBackgrounded, !songs.isEmpty else { return }
        preparing = Task(priority: .utility) {
            // Skipping through songs prepares only where it stops.
            try? await Task.sleep(for: .seconds(1.5))
            for song in songs {
                guard !Task.isCancelled, !SmartCropLoader.isBackgrounded else { return }
                if needsMaking(song) { await make(for: song, shape: .tall, persist: isDownloaded(song)) }
            }
        }
    }

    /// The clip for exactly this shape: the one on disk, else made now, else whatever there is
    /// rather than nil, which turns the Lock Screen into a blurred square.
    nonisolated private static func clipFile(for song: Song, shape: MotionArtwork.Shape, persist: Bool) async -> URL? {
        guard !song.isVideo, let artwork = song.artwork else { return nil }
        let hash = coverHash(of: artwork)
        if let file = kept(shape, hash: hash, allowProvisional: SmartCropLoader.isBackgrounded) { return file }
        await make(for: song, shape: shape, persist: persist)
        return kept(shape, hash: hash, allowProvisional: true) ?? legacy(shape, hash: hash)
    }

    /// Los `MPMediaItemAnimatedArtwork` del Lock Screen, PEREZOSOS como los de Apple: el sistema
    /// pide la preview y el fichero solo cuando va a mostrarlos.
    static func lockArtwork(for song: Song, persist: Bool = false) -> [String: MPMediaItemAnimatedArtwork] {
        guard !song.isVideo, let artwork = song.artwork else { return [:] }
        let hash = coverHash(of: artwork)
        return [
            MPNowPlayingInfoProperty1x1AnimatedArtwork: makeLazy(id: "smartcrop-\(hash)-square-\(assetStamp(hash: hash, shape: .square))", song: song, shape: .square, persist: persist),
            MPNowPlayingInfoProperty3x4AnimatedArtwork: makeLazy(id: "smartcrop-\(hash)-tall-\(assetStamp(hash: hash, shape: .tall))", song: song, shape: .tall, persist: persist),
        ]
    }

    /// Sello del clip en disco para el artworkID (§82.32, como Apple): el sistema solo re-pregunta
    /// cuando el ID cambia. Sin clip todavia, "none".
    private static func assetStamp(hash: String, shape: MotionArtwork.Shape) -> String {
        let name = shape == .tall ? SmartCropFiles.tall(hash) : SmartCropFiles.square(hash)
        for directory in allDirectories {
            let file = directory.appendingPathComponent(name)
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { continue }
            let isProvisional = shape == .tall && exists(directory.appendingPathComponent(SmartCropFiles.provisional(hash)))
            return "v17-\(size)\(isProvisional ? "p" : "")"
        }
        return "none"
    }

    nonisolated private static func previewImage(for song: Song, shape: MotionArtwork.Shape) async -> UIImage? {
        guard let artwork = song.artwork else { return nil }
        guard shape == .tall else { return await ImagePipeline.shared.image(artwork.url(pixels: 720), pixels: 720) }
        let hash = coverHash(of: artwork)
        // The clip's own frame, so nothing changes when the video arrives.
        if let clip = kept(.tall, hash: hash, allowProvisional: SmartCropLoader.isBackgrounded),
           let image = UIImage(contentsOfFile: clip.deletingLastPathComponent().appendingPathComponent(SmartCropFiles.tallPreview(hash)).path) {
            return image
        }
        guard let source = await ImagePipeline.shared.largest(artwork) else { return nil }
        return await SmartCropLoader.tallPreview(image: source) ?? source
    }

    nonisolated private static func makeLazy(id: String, song: Song, shape: MotionArtwork.Shape, persist: Bool) -> MPMediaItemAnimatedArtwork {
        MPMediaItemAnimatedArtwork(artworkID: id) { _, completion in
            let reply = Reply(send: completion)
            Task { reply.send(await previewImage(for: song, shape: shape)) }
        } videoAssetFileURLRequestHandler: { _, completion in
            let reply = Reply(send: completion)
            Task { reply.send(await clipFile(for: song, shape: shape, persist: persist)) }
        }
    }

    /// Los handlers del sistema se llaman exactamente una vez, desde su cola.
    nonisolated private struct Reply<Value>: @unchecked Sendable {
        let send: (Value?) -> Void
    }

}
#endif
