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

    private struct Made {
        var square: URL?
        var tall: URL?
        var hash: String
        var image: UIImage
    }

    /// El clip YA en disco para la forma pedida, sin pedir la fuente ni generar:
    /// si existe, la Lock Screen lo sirve tal cual (aunque la 720 ya no este en
    /// URLCache). Ojo §82.15: el tall provisional (`.nv`) TAMBIEN se sirve en
    /// segundo plano — es el estado normal tras generar en background y el
    /// loader lo devuelve igual; tratarlo como ausente devolvia tall=nil con
    /// preview extendida y el sistema caia al cuadrado con blur. En primer
    /// plano el provisional NO se cortocircuita: manda el flujo de generacion
    /// que lo finaliza con Vision completo (diseño `.nv` de mus). El rescate
    /// es POR FORMA: si falta la de ESA forma, manda la generacion de siempre.
    private static func existingClipFile(for shape: MotionArtwork.Shape, hash: String, allowProvisional: Bool) -> URL? {
        let fm = FileManager.default
        // §82.34: both homes are searched (persistent first) — a clip kept when the
        // song was downloaded serves anywhere; per-directory rules unchanged.
        for dir in allDirectories {
            func exists(_ name: String) -> Bool { fm.fileExists(atPath: dir.appendingPathComponent(name).path) }
            switch shape {
            case .tall:
                let anyTall = exists("art-\(hash)_3x4v16b.mp4")
                    ? dir.appendingPathComponent("art-\(hash)_3x4v16b.mp4")
                    : exists("art-\(hash)_3x4v16a.mp4") ? dir.appendingPathComponent("art-\(hash)_3x4v16a.mp4") : nil
                guard let anyTall else { continue }
                let isFinal = !exists("art-\(hash)_3x4v16a.nv")
                if isFinal || allowProvisional { return anyTall }
            default:
                if exists("art-\(hash)_1x1v3.mp4") { return dir.appendingPathComponent("art-\(hash)_1x1v3.mp4") }
            }
        }
        return nil
    }

    /// Sirve el clip tocando su fecha de uso: la poda de 400 MB es por ultimo
    /// uso, no por generacion (sin esto podia borrar el que suena ahora).
    private static func existingClipFileTouched(for shape: MotionArtwork.Shape, hash: String, allowProvisional: Bool) -> URL? {
        guard let file = existingClipFile(for: shape, hash: hash, allowProvisional: allowProvisional) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return file
    }

    private static func clips(for song: Song, allowBackground: Bool = false, shape: MotionArtwork.Shape? = nil, persist: Bool = false) async -> Made? {
        guard !song.isVideo, let artwork = song.artwork else { return nil }
        let url = artwork.url(pixels: 720)
        let hash = SmartCropLoader.hash(for: url)
        guard let image = await ImagePipeline.shared.image(url, pixels: 720) else { return nil }
        let made = await SmartCropLoader.makeClips(image: image, hash: hash, directory: storageDirectory(persist: persist), allowBackground: allowBackground, shape: shape)
        guard made.square != nil || made.tall != nil else { return nil }
        return Made(square: made.square, tall: made.tall, hash: hash, image: image)
    }

    /// Genera y guarda los clips de una cancion RECIEN DESCARGADA (§82.34): la
    /// portada extendida queda persistente para la Lock Screen offline. Lo llama
    /// el hook de descarga; sin portada no hace nada.
    static func generateForDownload(_ song: Song) async {
        _ = await clips(for: song, allowBackground: false, shape: nil, persist: true)
    }

    /// El fichero del clip para la forma pedida (exacta, sin cruzar formas):
    /// primero el que ya este en disco para esa forma; si falta, generacion de
    /// siempre; y si aun asi no sale (sin fuente ni red), lo que haya en disco
    /// en ese momento antes que un nil que cambie la preview a blur.
    static func clipFile(for song: Song, shape: MotionArtwork.Shape, allowBackground: Bool = false, persist: Bool = false) async -> URL? {
        guard !song.isVideo, let artwork = song.artwork else { return nil }
        let hash = SmartCropLoader.hash(for: artwork.url(pixels: 720))
        if let existing = existingClipFileTouched(for: shape, hash: hash, allowProvisional: SmartCropLoader.isBackgrounded) { return existing }
        guard let made = await clips(for: song, allowBackground: allowBackground, shape: shape, persist: persist) else {
            // Generar fallo (sin fuente/red): lo que haya en disco, provisional
            // incluido, antes que un nil que cambie la preview a blur.
            return existingClipFileTouched(for: shape, hash: hash, allowProvisional: true)
        }
        let chosen = shape == .tall ? made.tall : made.square
        return chosen ?? existingClipFileTouched(for: shape, hash: hash, allowProvisional: true)
    }

    /// Los `MPMediaItemAnimatedArtwork` del Lock Screen, PEREZOSOS como los de
    /// Apple: registrarlos no genera nada; el sistema pide la preview y el
    /// fichero solo cuando va a mostrarlos. Antes, cada cambio de cancion
    /// pagaba Vision+codificacion aunque nadie mirara el bloqueo: bateria.
    /// Si pide en segundo plano, el motor decide provisional (ambiental) y lo
    /// reevalua en primer plano con la marca .nv.
    static func lockArtwork(for song: Song, persist: Bool = false) -> [String: MPMediaItemAnimatedArtwork] {
        guard !song.isVideo, let artwork = song.artwork else { return [:] }
        let hash = SmartCropLoader.hash(for: artwork.url(pixels: 720))
        // Finalizar el provisional ambiental en primer plano al registrar (con
        // fuente local, sin red): sin esto el _a con blur se servia para siempre
        // si el unico pedido era el de la Lock en segundo plano. En segundo
        // plano no se toca (el motor sigue provisional a proposito); el sistema
        // seguira pidiendo los handlers y ahi manda la generacion normal.
        if !SmartCropLoader.isBackgrounded {
            let fm = FileManager.default
            let dir = storageDirectory(persist: persist)
            let hasProvisional = fm.fileExists(atPath: dir.appendingPathComponent("art-\(hash)_3x4v16a.nv").path)
                && (fm.fileExists(atPath: dir.appendingPathComponent("art-\(hash)_3x4v16a.mp4").path)
                    || fm.fileExists(atPath: dir.appendingPathComponent("art-\(hash)_3x4v16b.mp4").path))
            if hasProvisional {
                // Sin exigir fuente persistida: clips() obtiene la imagen igual
                // (local primero, red despues) — la red esta disponible en
                // primer plano, y exigir persistida dejaba canciones solo en
                // streaming atrapadas en el ambiental para siempre.
                Task.detached(priority: .utility) {
                    _ = await clips(for: song, allowBackground: false, shape: .tall, persist: persist)
                }
            }
        }
        return [
            MPNowPlayingInfoProperty1x1AnimatedArtwork: makeLazy(id: "smartcrop-\(hash)-square-\(assetStamp(hash: hash, shape: .square))", song: song, shape: .square, hash: hash, persist: persist),
            MPNowPlayingInfoProperty3x4AnimatedArtwork: makeLazy(id: "smartcrop-\(hash)-tall-\(assetStamp(hash: hash, shape: .tall))", song: song, shape: .tall, hash: hash, persist: persist),
        ]
    }

    /// Sello del clip en disco para el artworkID (§82.32, como Apple): el sistema
    /// solo re-pregunta cuando el ID cambia; provisional→final cambia el nombre
    /// (_a→_b) y por tanto el sello. Sin clip todavia, "none" (cambia al generarse).
    private static func assetStamp(hash: String, shape: MotionArtwork.Shape) -> String {
        let names: [String] = shape == .tall
            ? ["art-\(hash)_3x4v16b.mp4", "art-\(hash)_3x4v16a.mp4"]
            : ["art-\(hash)_1x1v3.mp4"]
        for dir in allDirectories {
            for name in names {
                let file = dir.appendingPathComponent(name)
                if let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) {
                    return "\(name)-\(values.fileSize ?? 0)x\(Int(values.contentModificationDate?.timeIntervalSince1970 ?? 0))"
                }
            }
        }
        return "none"
    }

    nonisolated private static func previewImage(for song: Song, shape: MotionArtwork.Shape, hash: String, persist: Bool = false) async -> UIImage? {
        let dir = storageDirectory(persist: persist)
        guard let url = song.artwork?.url(pixels: 720) else { return nil }
        if shape == .tall {
            let fm = FileManager.default
            // §82.34: existente en cualquier directorio sirve; se genera solo en el elegido.
            let existsMP4 = { (name: String) in allDirectories.contains { fm.fileExists(atPath: $0.appendingPathComponent(name).path) } }
            let tallMP4 = existsMP4("art-\(hash)_3x4v16b.mp4") || existsMP4("art-\(hash)_3x4v16a.mp4")
            let marker = existsMP4("art-\(hash)_3x4v16a.nv")
            func existingJPEG() -> UIImage? {
                for searchDir in allDirectories {
                    for suffix in ["b", "a"] {
                        let jpeg = searchDir.appendingPathComponent("art-\(hash)_tall16\(suffix).jpg")
                        if let data = try? Data(contentsOf: jpeg), let image = UIImage(data: data) { return image }
                    }
                }
                return nil
            }
            // Clip final en disco: su JPEG es la preview exacta (misma geometria, sin cambio despues).
            if tallMP4 && !marker, let img = existingJPEG() { return img }
            // Fuente obtenible (local persistida o red): generar el JPEG del clip
            // con la decision de ahora (provisional en bg, final en fg). Asi la
            // preview ya es el extendido que servira el video: nada de enseñar
            // un recorte central y cambiar a uno mas corto al llegar el clip.
            // OJO: en SEGUNDO plano ese JPEG ambient es solo el primer fotograma
            // de un clip que en primer plano se finalizara recortado — la preview
            // puede cambiar de geometria al finalizar (inherente: sin Vision en
            // background no se puede saber el recorte final).
            let source = await ImagePipeline.shared.image(url, pixels: 720)
            if let source,
               let jpegURL = await SmartCropLoader.tallJPEG(image: source, hash: hash, directory: dir, allowBackground: true),
               let data = try? Data(contentsOf: jpegURL), let img = UIImage(data: data) {
                return img
            }
            // Sin fuente generable: lo provisional en disco (el handler de video lo sirve de respaldo).
            if tallMP4, let img = existingJPEG() { return img }
            if let source, let cg = source.cgImage {
                // Ultimo recurso: recorte central 3:4.
                let cropWidth = min(cg.width, Int(Double(cg.height) * 3.0 / 4.0))
                guard cropWidth > 0, cropWidth < cg.width,
                      let cropped = cg.cropping(to: CGRect(x: (cg.width - cropWidth) / 2, y: 0, width: cropWidth, height: cg.height)) else { return source }
                return UIImage(cgImage: cropped)
            }
            return nil
        }
        return await ImagePipeline.shared.image(url, pixels: 720)
    }

    nonisolated private static func makeLazy(id: String, song: Song, shape: MotionArtwork.Shape, hash: String, persist: Bool = false) -> MPMediaItemAnimatedArtwork {
        MPMediaItemAnimatedArtwork(artworkID: id) { _, completion in
            let reply = Reply(send: completion)
            Task {
                reply.send(await previewImage(for: song, shape: shape, hash: hash, persist: persist))
            }
        } videoAssetFileURLRequestHandler: { _, completion in
            let reply = Reply(send: completion)
            Task {
                let allowBG = SmartCropLoader.isBackgrounded
                let file = await clipFile(for: song, shape: shape, allowBackground: allowBG, persist: persist)
                // Si lo servido era provisional ambiental y ahora estamos en
                // primer plano, finalizar el recorte real en segundo hilo para
                // que la proxima vez la Lock ya salga recortada (sin bloquear
                // esta respuesta, que el sistema ya tiene en pantalla).
                if !allowBG, shape == .tall, let file,
                   file.lastPathComponent.contains("_3x4v16a") {
                    Task.detached(priority: .utility) {
                        _ = await clipFile(for: song, shape: .tall, allowBackground: false, persist: persist)
                    }
                }
                reply.send(file)
            }
        }
    }

    /// Los handlers del sistema se llaman exactamente una vez, desde su cola.
    nonisolated private struct Reply<Value>: @unchecked Sendable {
        let send: (Value?) -> Void
    }

}
#endif
