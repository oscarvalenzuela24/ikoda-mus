#if os(iOS)
import KodaCore
import MediaPlayer
import UIKit

/// Lo bueno de mus dentro de Koda: cuando Apple Music no tiene loop animado
/// para el album, generamos el clip 1x1/3x4 desde la portada estatica con el
/// motor Smart Crop (decision automatica por portada) y lo registramos igual
/// que los loops de Apple, para Now Playing y la Lock Screen.
enum SmartCropFallback {
    private static var directory: URL {
        URL.cachesDirectory.appending(path: "SmartCrop")
    }

    private struct Made {
        var square: URL?
        var tall: URL?
        var image: UIImage
    }

    private static func clips(for song: Song) async -> Made? {
        guard let artwork = song.artwork else { return nil }
        let url = artwork.url(pixels: 720)
        guard let image = await ImagePipeline.shared.image(url, pixels: 720) else { return nil }
        let hash = SmartCropLoader.hash(for: url)
        let made = await SmartCropLoader.makeClips(image: image, hash: hash, directory: directory)
        guard made.square != nil || made.tall != nil else { return nil }
        return Made(square: made.square, tall: made.tall, image: image)
    }

    /// El fichero del clip para la forma pedida (o el otro si falta).
    static func clipFile(for song: Song, shape: MotionArtwork.Shape) async -> URL? {
        guard let made = await clips(for: song) else { return nil }
        switch shape {
        case .tall: return made.tall ?? made.square
        default: return made.square ?? made.tall
        }
    }

    /// Los `MPMediaItemAnimatedArtwork` del Lock Screen desde Smart Crop.
    static func lockArtwork(for song: Song) async -> [String: MPMediaItemAnimatedArtwork] {
        guard let made = await clips(for: song) else { return [:] }
        let hash = SmartCropLoader.hash(for: song.artwork?.url(pixels: 720) ?? song.artwork!.url)
        var out: [String: MPMediaItemAnimatedArtwork] = [:]
        if let square = made.square {
            out[MPNowPlayingInfoProperty1x1AnimatedArtwork] = make(id: "smartcrop-\(hash)-square", preview: made.image, file: square)
        }
        if let tall = made.tall {
            out[MPNowPlayingInfoProperty3x4AnimatedArtwork] = make(id: "smartcrop-\(hash)-tall", preview: made.image, file: tall)
        }
        return out
    }

    nonisolated private static func make(id: String, preview: UIImage, file: URL) -> MPMediaItemAnimatedArtwork {
        MPMediaItemAnimatedArtwork(artworkID: id) { _, completion in
            completion(preview)
        } videoAssetFileURLRequestHandler: { _, completion in
            completion(file)
        }
    }
}
#endif
