import CryptoKit
import Foundation
#if os(iOS)
import UIKit
#endif

/// Fachada publica del motor Smart Crop de mus para la app: genera los clips
/// 1x1 y 3x4 (decision automatica por portada, sin selector) desde la imagen
/// estatica, en segundo plano, y devuelve los ficheros cacheados. En este fork
/// es el motor primario de portadas animadas (los loops de Apple son opcionales).
public enum SmartCropLoader {
    /// Clave estable de una URL de portada (misma cancion, mismo fichero).
    public static func hash(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    /// Avisa al motor de que la app paso a segundo plano (o volvio): en
    /// background se usa el render por software y no se genera en GPU.
    public static func setBackgrounded(_ value: Bool) {
        #if os(iOS)
        ArtworkComposer.setBackgrounded(value)
        #endif
    }

    /// Si el motor esta en modo segundo plano (decisiones provisionales):
    /// el llamante decide si un clip provisional `.nv` se sirve tal cual
    /// (background) o se finaliza regenerando (primer plano).
    public static var isBackgrounded: Bool {
        #if os(iOS)
        ArtworkComposer.isBackgrounded
        #else
        false
        #endif
    }

    #if os(iOS)
    /// Generaciones en vuelo por hash: Now Playing, la pantalla completa y la
    /// Lock Screen piden lo mismo a la vez y no deben generar tres veces.
    private actor InFlight {
        private var claimed: Set<String> = []

        /// True si esta llamada pasa a ser la duena de la generacion.
        func claim(_ key: String) -> Bool {
            if claimed.contains(key) { return false }
            claimed.insert(key)
            return true
        }

        func isClaimed(_ key: String) -> Bool {
            claimed.contains(key)
        }

        func release(_ key: String) {
            claimed.remove(key)
        }

        private var lastPrune: Date = .distantPast

        /// La poda no hace falta en cada generacion: una vez al minuto basta.
        func claimPrune() -> Bool {
            let now = Date()
            guard now.timeIntervalSince(lastPrune) > 60 else { return false }
            lastPrune = now
            return true
        }
    }

    private static let inFlight = InFlight()

    /// Encoding blocks its thread while the writer drains, so it runs outside Swift's
    /// shared pool, and two at a time: a batch of downloads must not heat the phone or
    /// starve the rest of the app.
    private static let renderQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "mus.artwork.render"
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .utility
        return queue
    }()

    /// Genera (o reutiliza) los clips de una portada ya descargada.
    /// `makeClips` es sincrono y pesado: corre en un task desacoplado,
    /// compartido entre llamantes simultaneos de la misma portada. Un clip
    /// marcado provisional (`.nv`: decidido sin Vision completo o en segundo
    /// plano) no se da por final: se regenera al pedirlo de nuevo.
    public static func makeClips(image: UIImage, hash: String, directory: URL, allowBackground: Bool = false, shape: MotionArtwork.Shape? = nil) async -> (square: URL?, tall: URL?) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let squareURL = directory.appendingPathComponent("art-\(hash)_1x1v3.mp4")
        let tallB = directory.appendingPathComponent("art-\(hash)_3x4v16b.mp4")
        let tallA = directory.appendingPathComponent("art-\(hash)_3x4v16a.mp4")
        let marker = directory.appendingPathComponent("art-\(hash)_3x4v16a.nv")
        let fm = FileManager.default
        let exists = { (u: URL) in fm.fileExists(atPath: u.path) }
        // Final = existe y NO esta marcado provisional. El ambiental final
        // (_a sin marca) tambien cuenta: no hay que regenerarlo en cada play.
        let finalTall = !exists(marker) ? (exists(tallB) ? tallB : (exists(tallA) ? tallA : nil)) : nil
        // Only what was asked for has to be there.
        let hasSquare = exists(squareURL)
        let ready = switch shape {
        case .square?: hasSquare
        case .tall?: finalTall != nil
        default: hasSquare && finalTall != nil
        }
        if ready {
            return (hasSquare ? squareURL : nil, finalTall)
        }
        if await inFlight.claim(hash) == false {
            // Otro llamante (Now Playing / pantalla completa / Lock Screen)
            // esta generando esta misma portada: se espera a que libere y, si
            // no produjo todo, se reclama una vez mas para generarlo aqui.
            var waited = 0
            while await inFlight.isClaimed(hash), waited < 150 {
                try? await Task.sleep(for: .milliseconds(200))
                waited += 1
            }
            let anyTall = exists(tallB) ? tallB : (exists(tallA) ? tallA : nil)
            // En primer plano el provisional NO vale como final (lo finaliza la
            // regeneracion de abajo); en segundo plano se sirve tal cual.
            let tall = (ArtworkComposer.isBackgrounded || !exists(marker)) ? anyTall : nil
            if exists(squareURL), tall != nil {
                return (squareURL, tall)
            }
            guard await inFlight.claim(hash) else {
                return (exists(squareURL) ? squareURL : nil, tall)
            }
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            renderQueue.addOperation {
                autoreleasepool {
                    ArtworkVideoMaker.makeClips(image: image, hash: hash, dir: directory, allowBackground: allowBackground, shape: shape)
                }
                done.resume()
            }
        }
        let tall = exists(tallB) ? tallB : (exists(tallA) ? tallA : nil)
        let result: (square: URL?, tall: URL?) = (exists(squareURL) ? squareURL : nil, tall)
        await inFlight.release(hash)
        if await inFlight.claimPrune() {
            prune(directory: directory, maxBytes: 400_000_000)
        }
        return result
    }

    /// El JPEG tall (primer fotograma del clip) sin codificar el video: para
    /// que la preview de la Lock Screen tenga ya la geometria final.
    public static func tallJPEG(image: UIImage, hash: String, directory: URL, allowBackground: Bool = false) async -> URL? {
        await Task.detached(priority: .utility) {
            ArtworkVideoMaker.makeTallJPEG(image: image, hash: hash, dir: directory, allowBackground: allowBackground)
        }.value
    }

    /// Borra los clips mas viejos si la cache pasa de `maxBytes` (400 MB).
    /// Solo ficheros de clips (`art-*`), nunca la tienda de decisiones.
    private static func prune(directory: URL, maxBytes: Int64) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory,
                                                      includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return }
        var entries: [(url: URL, size: Int64, modified: Date)] = []
        var total: Int64 = 0
        // Los marcadores .nv nunca se podan: borrarlos promoveria un provisional a final.
        for file in files where file.lastPathComponent.hasPrefix("art-") && !file.lastPathComponent.hasSuffix(".nv") {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            total += size
            entries.append((file, size, values?.contentModificationDate ?? .distantPast))
        }
        guard total > maxBytes else { return }
        for entry in entries.sorted(by: { $0.modified < $1.modified }) {
            // Lo recien generado puede estar sirviendose ahora: no se toca.
            guard entry.modified < Date().addingTimeInterval(-120) else { continue }
            if total <= maxBytes { break }
            do { try fm.removeItem(at: entry.url); total -= entry.size } catch { continue }
        }
    }
    #endif
}
