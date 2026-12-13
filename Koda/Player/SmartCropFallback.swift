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
    private static var directory: URL {
        URL.cachesDirectory.appending(path: "SmartCrop")
    }

    private struct Made {
        var square: URL?
        var tall: URL?
        var tallJPEG: URL?
        var hash: String
        var image: UIImage
    }

    private static func clips(for song: Song) async -> Made? {
        guard !song.isVideo, let artwork = song.artwork else { return nil }
        let url = artwork.url(pixels: 720)
        guard let image = await ImagePipeline.shared.image(url, pixels: 720) else { return nil }
        let hash = SmartCropLoader.hash(for: url)
        let made = await SmartCropLoader.makeClips(image: image, hash: hash, directory: directory)
        guard made.square != nil || made.tall != nil else { return nil }
        let fm = FileManager.default
        let tallJPEG: URL?
        if fm.fileExists(atPath: directory.appendingPathComponent("art-\(hash)_tall15b.jpg").path) {
            tallJPEG = directory.appendingPathComponent("art-\(hash)_tall15b.jpg")
        } else if fm.fileExists(atPath: directory.appendingPathComponent("art-\(hash)_tall15a.jpg").path) {
            tallJPEG = directory.appendingPathComponent("art-\(hash)_tall15a.jpg")
        } else {
            tallJPEG = nil
        }
        return Made(square: made.square, tall: made.tall, tallJPEG: tallJPEG, hash: hash, image: image)
    }

    /// El fichero del clip para la forma pedida (o el otro si falta).
    static func clipFile(for song: Song, shape: MotionArtwork.Shape) async -> URL? {
        guard let made = await clips(for: song) else { return nil }
        switch shape {
        case .tall: return made.tall ?? made.square
        default: return made.square ?? made.tall
        }
    }

    /// Los `MPMediaItemAnimatedArtwork` del Lock Screen desde Smart Crop. La
    /// preview alta usa el primer fotograma 3:4 ya renderizado, no la cuadrada.
    static func lockArtwork(for song: Song) async -> [String: MPMediaItemAnimatedArtwork] {
        guard let made = await clips(for: song) else { return [:] }
        var out: [String: MPMediaItemAnimatedArtwork] = [:]
        if let square = made.square {
            out[MPNowPlayingInfoProperty1x1AnimatedArtwork] = make(id: "smartcrop-\(made.hash)-square", preview: made.image, previewFile: nil, file: square)
        }
        if let tall = made.tall {
            out[MPNowPlayingInfoProperty3x4AnimatedArtwork] = make(id: "smartcrop-\(made.hash)-tall", preview: made.image, previewFile: made.tallJPEG, file: tall)
        }
        return out
    }

    nonisolated private static func make(id: String, preview: UIImage, previewFile: URL?, file: URL) -> MPMediaItemAnimatedArtwork {
        MPMediaItemAnimatedArtwork(artworkID: id) { _, completion in
            if let previewFile, let data = try? Data(contentsOf: previewFile), let img = PlatformImage(data: data) {
                completion(img)
            } else {
                completion(preview)
            }
        } videoAssetFileURLRequestHandler: { _, completion in
            completion(file)
        }
    }
}
#endif
