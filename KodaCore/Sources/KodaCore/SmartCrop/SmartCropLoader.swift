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

    /// Avisa al motor de que la app paso a segundo plano (o volvio): alli no
    /// hay Vision, y una portada sin decidir sale provisional.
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

    /// Genera (o reutiliza) los clips de una portada ya descargada, compartiendo el trabajo entre
    /// quienes piden la misma a la vez. Uno provisional (decidido sin Vision) se sirve con la
    /// pantalla bloqueada y se rehace en primer plano.
    public static func makeClips(image: UIImage, hash: String, directory: URL, allowBackground: Bool = false, shape: MotionArtwork.Shape? = nil) async -> (square: URL?, tall: URL?) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func made(allowProvisional: Bool) -> (square: URL?, tall: URL?) {
            let square = directory.appendingPathComponent(SmartCropFiles.square(hash))
            let tall = directory.appendingPathComponent(SmartCropFiles.tall(hash))
            let marker = directory.appendingPathComponent(SmartCropFiles.provisional(hash))
            let fm = FileManager.default
            let servesTall = fm.fileExists(atPath: tall.path) && (allowProvisional || !fm.fileExists(atPath: marker.path))
            return (fm.fileExists(atPath: square.path) ? square : nil, servesTall ? tall : nil)
        }
        func isReady(_ clips: (square: URL?, tall: URL?)) -> Bool {
            switch shape {
            case .square?: clips.square != nil
            case .tall?: clips.tall != nil
            default: clips.square != nil && clips.tall != nil
            }
        }
        let ready = made(allowProvisional: isBackgrounded)
        if isReady(ready) { return ready }
        var waited = 0
        while await inFlight.claim(hash) == false {
            guard waited < 150 else { return made(allowProvisional: true) }
            try? await Task.sleep(for: .milliseconds(200))
            waited += 1
        }
        let since = made(allowProvisional: isBackgrounded)
        if !isReady(since) {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                renderQueue.addOperation {
                    autoreleasepool {
                        ArtworkVideoMaker.makeClips(image: image, hash: hash, dir: directory, allowBackground: allowBackground, shape: shape)
                    }
                    done.resume()
                }
            }
        }
        await inFlight.release(hash)
        if await inFlight.claimPrune() {
            prune(directory: directory, maxBytes: 400_000_000)
        }
        return made(allowProvisional: true)
    }

    /// La imagen del vertical sin codificar el video, para enseñarla ya en la Lock Screen.
    public static func tallPreview(image: UIImage) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { ArtworkVideoMaker.makeTallPreview(image: image) }.value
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
