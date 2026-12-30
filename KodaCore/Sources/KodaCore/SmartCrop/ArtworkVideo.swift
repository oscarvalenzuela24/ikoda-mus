#if os(iOS)
import AVFoundation
import UIKit

// Los clips que pide MPMediaItemAnimatedArtwork (iOS 26+), hechos de la portada estática. Una
// sola decisión por portada (ArtworkHybridV12): entera con su propio color cuando el fondo es
// liso, o recortada donde menos se pierde. Nunca con blur. El vertical es ESTÁTICO (decisión de
// producto): la vista previa es el mismo lienzo que el vídeo, y el bucle no salta.
//   art-<hash>_1x1v4.mp4   cuadrado, con zoom suave
//   art-<hash>_3x4v17.mp4  vertical; con `.nv` al lado mientras se decidió sin Vision

/// Los nombres de los ficheros de una portada, en un solo sitio.
public enum SmartCropFiles {
    public static func square(_ hash: String) -> String { "art-\(hash)_1x1v4.mp4" }
    public static func tall(_ hash: String) -> String { "art-\(hash)_3x4v17.mp4" }
    public static func tallPreview(_ hash: String) -> String { "art-\(hash)_tall17.jpg" }
    /// Decidido sin Vision: se usa, y se rehace con la app abierta.
    public static func provisional(_ hash: String) -> String { "art-\(hash)_3x4v17.nv" }

    /// Lo de versiones anteriores: vale de respaldo hasta que lo nuevo está hecho. El vertical
    /// difuminado no: se rehace.
    public static func legacySquare(_ hash: String) -> String { "art-\(hash)_1x1v3.mp4" }
    public static func legacyTall(_ hash: String) -> String { "art-\(hash)_3x4v16b.mp4" }
    static func legacy(_ hash: String) -> [String] {
        [legacySquare(hash), legacyTall(hash), "art-\(hash)_3x4v16a.mp4", "art-\(hash)_3x4v16a.nv",
         "art-\(hash)_tall16a.jpg", "art-\(hash)_tall16b.jpg"]
    }
}

enum ArtworkComposer {
    nonisolated(unsafe) static let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    /// Vision usa la GPU, que iOS retira a las apps en segundo plano.
    nonisolated(unsafe) private static let bgLock = NSLock()
    nonisolated(unsafe) private static var _backgrounded = false
    static var isBackgrounded: Bool { bgLock.lock(); defer { bgLock.unlock() }; return _backgrounded }
    static func setBackgrounded(_ v: Bool) { bgLock.lock(); _backgrounded = v; bgLock.unlock() }

    /// La portada en sRGB y sin barras ni marco fino: lo que se analiza es lo que se dibuja.
    static func normalized(_ image: UIImage) -> CGImage? {
        let f = UIGraphicsImageRendererFormat.default(); f.scale = 1
        let srcAI = image.cgImage?.alphaInfo
        f.opaque = !(srcAI == .premultipliedLast || srcAI == .premultipliedFirst || srcAI == .last || srcAI == .first) // con alfa: no componer sobre negro
        f.preferredRange = .standard
        var size = image.size
        let longest = max(size.width, size.height)
        if longest > 2048 {
            let sc = 2048 / longest
            size = CGSize(width: (size.width * sc).rounded(), height: (size.height * sc).rounded())
        }
        return UIGraphicsImageRenderer(size: size, format: f).image { ctx in ctx.cgContext.interpolationQuality = .high; image.draw(in: CGRect(origin: .zero, size: size)) }.cgImage.map { ArtworkHybridV12.trimmedContent($0) }
    }

    static func decision(for cg: CGImage) -> ArtworkHybridV12.Decision {
        ArtworkHybridV12.analyze(cg, targetAspect: 0.75, allowVision: !isBackgrounded, shouldCancel: { isBackgrounded })
    }

    /// Tan grande como la portada dé: estirar una pequeña solo pesa más.
    static func tallSize(for cg: CGImage) -> CGSize {
        min(cg.width, cg.height) >= 1000 ? CGSize(width: 1080, height: 1440) : CGSize(width: 720, height: 960)
    }

    static func tall(_ cg: CGImage, decision: ArtworkHybridV12.Decision) -> CGImage? {
        let size = tallSize(for: cg)
        if let share = decision.fillTopShare, let whole = SmartCropFill.compose(cg, canvas: size, topShare: share) { return whole }
        return aspectFill(cg, size: size, offX: decision.offX, offY: decision.offY)
    }

    /// `offX`/`offY`: desde dónde se recorta, en píxeles de la portada, con el origen abajo a la izquierda.
    private static func aspectFill(_ cg: CGImage, size: CGSize, offX: CGFloat, offY: CGFloat) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: bitmapInfo) else { return nil }
        ctx.interpolationQuality = .high
        let sc = max(size.width / CGFloat(max(1, cg.width)), size.height / CGFloat(max(1, cg.height)))
        let w = CGFloat(cg.width) * sc, h = CGFloat(cg.height) * sc
        let x = min(max(0, offX * sc), max(0, w - size.width)), y = min(max(0, offY * sc), max(0, h - size.height))
        ctx.draw(cg, in: CGRect(x: -x, y: -y, width: w, height: h))
        return ctx.makeImage()
    }

    /// La portada al tamaño mayor del zoom: cada fotograma solo la encoge un poco.
    static func squareCover(_ cg: CGImage, side: CGFloat) -> CGImage? {
        let large = (side * (1 + zoom)).rounded(.up)
        let size = CGSize(width: large, height: large)
        let sc = max(large / CGFloat(max(1, cg.width)), large / CGFloat(max(1, cg.height)))
        return aspectFill(cg, size: size, offX: (CGFloat(cg.width) - large / sc) / 2, offY: (CGFloat(cg.height) - large / sc) / 2)
    }

    private static let zoom: CGFloat = 0.07

    static func drawSquare(_ cover: CGImage, in ctx: CGContext, side: CGFloat, phase: Double) {
        let e = CGFloat(0.5 - 0.5 * cos(2 * Double.pi * phase))   // 0→1→0: el bucle cierra sin salto
        let drawn = side * (1 + zoom * e)
        ctx.interpolationQuality = .medium
        ctx.draw(cover, in: CGRect(x: (side - drawn) / 2, y: (side - drawn) / 2, width: drawn, height: drawn))
    }
}

public enum ArtworkVideoMaker {
    /// Forma pedida (nil = ambas): solo se genera esa.
    public static func makeClips(image: UIImage, hash: String, dir: URL, allowBackground: Bool = false, shape: MotionArtwork.Shape? = nil) {
        if ArtworkComposer.isBackgrounded && !allowBackground { return }
        guard let cg = ArtworkComposer.normalized(image) else { return }
        let fm = FileManager.default
        func file(_ name: String) -> URL { dir.appendingPathComponent(name) }
        if shape != .square {
            let tall = file(SmartCropFiles.tall(hash)), marker = file(SmartCropFiles.provisional(hash))
            let isMade = fm.fileExists(atPath: tall.path)
            let isProvisional = fm.fileExists(atPath: marker.path)
            if !isMade || (isProvisional && !ArtworkComposer.isBackgrounded) {
                let decision = ArtworkComposer.decision(for: cg)
                // Otra decisión provisional no mejora la que ya está.
                if !(isMade && decision.provisional), let canvas = ArtworkComposer.tall(cg, decision: decision) {
                    if decision.provisional { try? Data().write(to: marker) }
                    if encode(size: CGSize(width: canvas.width, height: canvas.height), fps: 2, seconds: 5, bitRate: 8_000_000, out: tall, draw: { ctx, _ in
                        ctx.draw(canvas, in: CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height))
                    }) {
                        writePreview(canvas, to: file(SmartCropFiles.tallPreview(hash)))
                        if !decision.provisional { try? fm.removeItem(at: marker) }
                    }
                }
            }
        }
        if ArtworkComposer.isBackgrounded && !allowBackground { return }
        if shape != .tall, !fm.fileExists(atPath: file(SmartCropFiles.square(hash)).path) {
            let side: CGFloat = 720
            if let cover = ArtworkComposer.squareCover(cg, side: side) {
                _ = encode(size: CGSize(width: side, height: side), fps: 20, seconds: 5, bitRate: 3_000_000,
                           out: file(SmartCropFiles.square(hash))) { ArtworkComposer.drawSquare(cover, in: $0, side: side, phase: $1) }
            }
        }
        // Con las dos formas nuevas ya hechas, las de antes sobran.
        if fm.fileExists(atPath: file(SmartCropFiles.tall(hash)).path), fm.fileExists(atPath: file(SmartCropFiles.square(hash)).path) {
            for name in SmartCropFiles.legacy(hash) { try? fm.removeItem(at: file(name)) }
        }
    }

    /// Solo la imagen del vertical, que la Lock Screen enseña mientras llega el vídeo: mismo
    /// lienzo, así que al llegar no cambia nada.
    public static func makeTallPreview(image: UIImage) -> UIImage? {
        guard let cg = ArtworkComposer.normalized(image) else { return nil }
        return ArtworkComposer.tall(cg, decision: ArtworkComposer.decision(for: cg)).map { UIImage(cgImage: $0) }
    }

    private static func writePreview(_ canvas: CGImage, to url: URL) {
        guard let data = UIImage(cgImage: canvas).jpegData(compressionQuality: 0.92) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private static func encode(size: CGSize, fps: Int, seconds: Int, bitRate: Int, out: URL, draw: (CGContext, Double) -> Void) -> Bool {
        let fm = FileManager.default
        let tmpOut = out.deletingLastPathComponent().appendingPathComponent(out.lastPathComponent + ".tmp-" + UUID().uuidString + ".mp4")
        guard let writer = try? AVAssetWriter(outputURL: tmpOut, fileType: .mp4) else { return false }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitRate,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: 40,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        guard let pool = adaptor.pixelBufferPool else { writer.cancelWriting(); try? fm.removeItem(at: tmpOut); return false }

        let frames = fps * seconds
        var written = 0, abort = false
        for f in 0..<frames {
            var ticks = 0
            while !input.isReadyForMoreMediaData {
                ticks += 1
                if ticks > 1000 || writer.status != .writing { abort = true; break }
                Thread.sleep(forTimeInterval: 0.002)
            }
            if abort { break }
            var pb: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let buffer = pb else { abort = true; break }
            CVPixelBufferLockBaseAddress(buffer, [])
            guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer),
                                      width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: ArtworkComposer.srgb, bitmapInfo: ArtworkComposer.bitmapInfo) else {
                CVPixelBufferUnlockBaseAddress(buffer, [])
                abort = true
                break
            }
            draw(ctx, Double(f) / Double(frames))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            if adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(f), timescale: Int32(fps))) { written += 1 }
        }
        input.markAsFinished()
        // El último fotograma dura como los demás: sin esto el bucle se lo salta.
        writer.endSession(atSourceTime: CMTime(value: Int64(frames), timescale: Int32(fps)))
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { [writer] in
            _ = writer // retenerlo hasta que el sistema confirme el fin
            sem.signal()
        }
        if sem.wait(timeout: .now() + 10) == .timedOut {
            writer.cancelWriting()
            if sem.wait(timeout: .now() + 20) == .timedOut { try? fm.removeItem(at: tmpOut); return false }
        }
        guard writer.status == .completed, written == frames, !abort else {
            try? fm.removeItem(at: tmpOut)
            return false
        }
        do {
            _ = try fm.replaceItemAt(out, withItemAt: tmpOut)
        } catch {
            try? fm.removeItem(at: out)
            try? fm.moveItem(at: tmpOut, to: out)
        }
        return fm.fileExists(atPath: out.path)
    }
}

#endif
