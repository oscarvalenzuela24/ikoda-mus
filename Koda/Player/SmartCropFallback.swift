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

    private static func clips(for song: Song, allowBackground: Bool = false) async -> Made? {
        guard !song.isVideo, let artwork = song.artwork else { return nil }
        let url = artwork.url(pixels: 720)
        guard let image = await ImagePipeline.shared.image(url, pixels: 720) else { return nil }
        let hash = SmartCropLoader.hash(for: url)
        let made = await SmartCropLoader.makeClips(image: image, hash: hash, directory: directory, allowBackground: allowBackground)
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
    static func clipFile(for song: Song, shape: MotionArtwork.Shape, allowBackground: Bool = false) async -> URL? {
        guard let made = await clips(for: song, allowBackground: allowBackground) else { return nil }
        switch shape {
        case .tall: return made.tall
        default: return made.square
        }
    }

    /// Los `MPMediaItemAnimatedArtwork` del Lock Screen, PEREZOSOS como los de
    /// Apple: registrarlos no genera nada; el sistema pide la preview y el
    /// fichero solo cuando va a mostrarlos. Antes, cada cambio de cancion
    /// pagaba Vision+codificacion aunque nadie mirara el bloqueo: bateria.
    /// Si pide en segundo plano, el motor decide provisional (ambiental) y lo
    /// reevalua en primer plano con la marca .nv.
    static func lockArtwork(for song: Song) -> [String: MPMediaItemAnimatedArtwork] {
        guard !song.isVideo, let artwork = song.artwork else { return [:] }
        let hash = SmartCropLoader.hash(for: artwork.url(pixels: 720))
        return [
            MPNowPlayingInfoProperty1x1AnimatedArtwork: makeLazy(id: "smartcrop-\(hash)-square", song: song, shape: .square, hash: hash),
            MPNowPlayingInfoProperty3x4AnimatedArtwork: makeLazy(id: "smartcrop-\(hash)-tall", song: song, shape: .tall, hash: hash),
        ]
    }

    nonisolated private static func previewImage(for song: Song, shape: MotionArtwork.Shape, hash: String) async -> UIImage? {
        let dir = URL.cachesDirectory.appending(path: "SmartCrop")
        if shape == .tall {
            let fm = FileManager.default
            for suffix in ["b", "a"] {
                let jpeg = dir.appendingPathComponent("art-\(hash)_tall15\(suffix).jpg")
                if let data = try? Data(contentsOf: jpeg), let image = UIImage(data: data) {
                    return image
                }
            }
        }
        guard let url = song.artwork?.url(pixels: 720) else { return nil }
        let image = await ImagePipeline.shared.image(url, pixels: 720)
        guard shape == .tall, let image, let cg = image.cgImage else { return image }
        // Sin JPEG tall todavia: recorte central 3:4 en vez de la cuadrada entera (que el sistema cortaria mal).
        let cropWidth = min(cg.width, Int(Double(cg.height) * 3.0 / 4.0))
        guard cropWidth > 0, cropWidth < cg.width,
              let cropped = cg.cropping(to: CGRect(x: (cg.width - cropWidth) / 2, y: 0, width: cropWidth, height: cg.height)) else { return image }
        return UIImage(cgImage: cropped)
    }

    nonisolated private static func makeLazy(id: String, song: Song, shape: MotionArtwork.Shape, hash: String) -> MPMediaItemAnimatedArtwork {
        MPMediaItemAnimatedArtwork(artworkID: id) { _, completion in
            let reply = Reply(send: completion)
            Task {
                reply.send(await previewImage(for: song, shape: shape, hash: hash))
            }
        } videoAssetFileURLRequestHandler: { _, completion in
            let reply = Reply(send: completion)
            Task {
                reply.send(await clipFile(for: song, shape: shape, allowBackground: true))
            }
        }
    }

    /// Los handlers del sistema se llaman exactamente una vez, desde su cola.
    nonisolated private struct Reply<Value>: @unchecked Sendable {
        let send: (Value?) -> Void
    }

}
#endif
