import CoreGraphics
import Foundation

/// Portadas cuyo borde es de un solo color (IGOR, Brat, Midnights): en 3:4 se ven perfectas
/// enteras, con ese mismo color en lo que falta. Solo cuenta un fondo de verdad: con textura,
/// degradado o una franja pegada al borde, extender se nota y se recorta. Umbrales ajustados
/// mirando 50 portadas reales. Sin Vision: vale también con la pantalla bloqueada.
enum SmartCropFill {
    /// Cuánto de lo que falta va arriba; el resto, abajo. Nil si la portada no lo admite.
    static func topShare(for image: CGImage) -> CGFloat? {
        guard let pixels = Pixels(image, width: size, height: size) else { return nil }
        guard let top = edge({ pixels[$1, $0] }) else { return nil }
        let bottom = edge { pixels[$1, size - 1 - $0] }
        let isEvenAround = matches(top, bottom)
            && matches(top, edge { pixels[$0, $1] })
            && matches(top, edge { pixels[size - 1 - $0, $1] })
        // Una franja recta de lado a lado es una barra, no un fondo: más de lo mismo encima parece
        // un error. Salvo que sea un marco completo, que admite crecer.
        if top.isBar, !isEvenAround { return nil }
        // El reloj va arriba: ahí queda la mayor parte.
        return matches(top, bottom) ? 0.65 : 1
    }

    // MARK: Análisis

    private static let size = 192

    private struct Edge {
        var color: SIMD3<Float>
        var isBar: Bool
    }

    private static func matches(_ a: Edge, _ b: Edge?) -> Bool {
        guard let b else { return false }
        return distance(a.color, b.color) <= 0.06
    }

    private static func distance(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        let d = a - b
        return max(abs(d.x), abs(d.y), abs(d.z))
    }

    /// `pixel(línea, posición)`, con la línea contada desde el borde hacia dentro.
    private static func edge(_ pixel: (Int, Int) -> SIMD3<Float>) -> Edge? {
        let strip = 5
        let color = median(lines: 0..<strip, pixel)
        var strays = 0
        for line in 0..<strip {
            for position in 0..<size where distance(pixel(line, position), color) > 0.10 { strays += 1 }
        }
        guard Float(strays) <= 0.01 * Float(strip * size) else { return nil }
        // Tramo a tramo: un degradado de lado a lado no es un color.
        let span = size / 12
        for part in 0..<12 {
            var sum = SIMD3<Float>()
            for line in 0..<strip { for offset in 0..<span { sum += pixel(line, part * span + offset) } }
            guard distance(sum / Float(strip * span), color) <= 0.045 else { return nil }
        }
        guard distance(median(lines: strip..<(strip * 2), pixel), color) <= 0.03 else { return nil }
        // Hasta dónde llega el color en cada posición.
        var ends = [Int](repeating: 0, count: size + 1)
        for position in 0..<size {
            var line = 0
            while line < size, distance(pixel(line, position), color) <= 0.09 { line += 1 }
            ends[line] += 1
        }
        var passed = 0
        for line in 0..<6 { passed += ends[line] }
        guard passed <= size / 2 else { return nil }
        let isBar = (strip..<(size / 4)).contains { line in
            Float(ends[line - 1] + ends[line] + ends[line + 1]) >= 0.55 * Float(size)
        }
        return Edge(color: color, isBar: isBar)
    }

    private static func median(lines: Range<Int>, _ pixel: (Int, Int) -> SIMD3<Float>) -> SIMD3<Float> {
        var channels = [[Float]](repeating: [], count: 3)
        for line in lines {
            for position in 0..<size {
                let value = pixel(line, position)
                for channel in 0..<3 { channels[channel].append(value[channel]) }
            }
        }
        let middle = channels.map { $0.sorted()[$0.count / 2] }
        return SIMD3(middle[0], middle[1], middle[2])
    }

    /// Los píxeles de una imagen, de arriba abajo, entre 0 y 1.
    struct Pixels {
        let width: Int
        let height: Int
        private let bytes: [UInt8]

        init?(_ image: CGImage, width: Int, height: Int) {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
                guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: space, bitmapInfo: SmartCropFill.bitmapInfo) else { return false }
                context.interpolationQuality = .high
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard drawn else { return nil }
            self.width = width
            self.height = height
            self.bytes = bytes
        }

        subscript(x: Int, y: Int) -> SIMD3<Float> {
            let i = (y * width + x) * 4
            return SIMD3(Float(bytes[i]), Float(bytes[i + 1]), Float(bytes[i + 2])) / 255
        }
    }

    static let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

    // MARK: Lienzo

    /// La portada entera a lo ancho de `canvas`, con su propio color encima (y debajo).
    static func compose(_ cover: CGImage, canvas: CGSize, topShare: CGFloat) -> CGImage? {
        let width = Int(canvas.width), height = Int(canvas.height)
        let coverHeight = Int((CGFloat(cover.height) * canvas.width / CGFloat(max(1, cover.width))).rounded())
        guard coverHeight >= 32, coverHeight <= height, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let above = Int((CGFloat(height - coverHeight) * topShare).rounded())
        let below = height - coverHeight - above
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space, bitmapInfo: bitmapInfo), let data = context.data else { return nil }
        context.interpolationQuality = .high
        context.draw(cover, in: CGRect(x: 0, y: below, width: width, height: coverHeight))
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        if above > 0 {
            extend(pixels, width: width, seam: above, outward: -1, count: above, coverHeight: coverHeight)
        }
        if below > 0 {
            extend(pixels, width: width, seam: above + coverHeight - 1, outward: 1, count: below, coverHeight: coverHeight)
        }
        return context.makeImage()
    }

    /// Sigue el color del borde hacia fuera. `seam` es la fila de la portada que toca el borde.
    private static func extend(_ pixels: UnsafeMutablePointer<UInt8>, width: Int, seam: Int, outward: Int, count: Int, coverHeight: Int) {
        let rows = max(3, coverHeight / 60)
        // El color de cada columna, suavizado a lo ancho: en la costura la extensión es la portada
        // misma, y al alejarse se queda en un solo color.
        var columns = [SIMD3<Float>](repeating: .zero, count: width)
        var grain: Float = 0
        for row in 0..<rows {
            let line = (seam - outward * row) * width * 4
            for x in 0..<width {
                let i = line + x * 4
                columns[x] += SIMD3(Float(pixels[i]), Float(pixels[i + 1]), Float(pixels[i + 2]))
                if x > 0 {
                    let step = Float(pixels[i + 1]) - Float(pixels[i - 3])
                    grain += step * step
                }
            }
        }
        // El grano de la portada, o el color liso parece un parche al lado de una foto.
        let noise = min(6, (grain / Float(2 * rows * width)).squareRoot())
        var mean = SIMD3<Float>()
        for x in 0..<width {
            columns[x] /= Float(rows)
            mean += columns[x] / Float(width)
        }
        columns = blurred(columns, radius: width / 12)

        func write(_ color: SIMD3<Float>, at index: Int, x: Int, line: Int) {
            let shift = random(x, line) * max(0.5, noise)
            for channel in 0..<3 {
                pixels[index + channel] = UInt8(max(0, min(255, (color[channel] + shift).rounded())))
            }
        }
        for step in 1...count {
            let line = seam + outward * step
            let towardMean = smooth(Float(step) / (Float(count) * 0.6))
            for x in 0..<width {
                write(columns[x] + (mean - columns[x]) * towardMean, at: (line * width + x) * 4, x: x, line: line)
            }
        }
        // Las primeras filas de la portada entran poco a poco: no queda línea ni con una compresión sucia.
        for row in 0..<rows {
            let line = seam - outward * row
            let keep = smooth(Float(row + 1) / Float(rows + 1))
            for x in 0..<width {
                let i = (line * width + x) * 4
                let own = SIMD3(Float(pixels[i]), Float(pixels[i + 1]), Float(pixels[i + 2]))
                // Lo que no es fondo (una letra que toca el borde) se queda como está.
                guard distance(own, columns[x]) <= 12 else { continue }
                write(columns[x] + (own - columns[x]) * keep, at: i, x: x, line: line)
            }
        }
    }

    private static func smooth(_ value: Float) -> Float {
        let t = min(1, max(0, value))
        return t * t * (3 - 2 * t)
    }

    private static func blurred(_ values: [SIMD3<Float>], radius: Int) -> [SIMD3<Float>] {
        var sums = [SIMD3<Float>](repeating: .zero, count: values.count + 2 * radius + 1)
        for i in 0..<(values.count + 2 * radius) {
            sums[i + 1] = sums[i] + values[min(values.count - 1, max(0, i - radius))]
        }
        return values.indices.map { (sums[$0 + 2 * radius + 1] - sums[$0]) / Float(2 * radius + 1) }
    }

    /// Ruido entre -1 y 1, siempre el mismo para el mismo píxel.
    private static func random(_ x: Int, _ y: Int) -> Float {
        var h = UInt32(truncatingIfNeeded: x) &* 374_761_393 &+ UInt32(truncatingIfNeeded: y) &* 668_265_263
        h = (h ^ (h >> 13)) &* 1_274_126_177
        h ^= h >> 16
        return Float(h & 0xFFFF) / 65535 + Float(h >> 16) / 65535 - 1
    }
}
