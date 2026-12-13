import CryptoKit
import Foundation
#if os(iOS)
import UIKit
#endif

/// Fachada publica del motor Smart Crop de mus para la app: genera los clips
/// 1x1 y 3x4 (decision automatica por portada, sin selector) desde la imagen
/// estatica, en segundo plano, y devuelve los ficheros cacheados. Es el
/// respaldo universal cuando Apple Music no tiene loop animado para el album.
public enum SmartCropLoader {
    /// Clave estable de una URL de portada (misma cancion, mismo fichero).
    public static func hash(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    #if os(iOS)
    /// Genera (o reutiliza) los clips de una portada ya descargada.
    /// `makeClips` es sincrono y pesado: corre en un task desacoplado.
    public static func makeClips(image: UIImage, hash: String, directory: URL) async -> (square: URL?, tall: URL?) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let squareURL = directory.appendingPathComponent("art-\(hash)_1x1v3.mp4")
        let tallB = directory.appendingPathComponent("art-\(hash)_3x4v15b.mp4")
        let tallA = directory.appendingPathComponent("art-\(hash)_3x4v15a.mp4")
        let exists = { (u: URL) in FileManager.default.fileExists(atPath: u.path) }
        if exists(squareURL) && exists(tallB) {
            return (squareURL, tallB)
        }
        await Task.detached(priority: .utility) {
            ArtworkVideoMaker.makeClips(image: image, hash: hash, dir: directory)
        }.value
        let tall = exists(tallB) ? tallB : (exists(tallA) ? tallA : nil)
        return (exists(squareURL) ? squareURL : nil, tall)
    }
    #endif
}
