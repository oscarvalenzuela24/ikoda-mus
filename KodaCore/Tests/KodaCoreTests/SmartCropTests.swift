import CoreGraphics
import Foundation
import Testing
@testable import KodaCore

/// Portadas dibujadas aquí: las reales tienen dueño y no van en el repositorio.
struct SmartCropTests {
    private static let side = 600

    private func cover(_ color: (Int, Int) -> (Double, Double, Double)) throws -> CGImage {
        let side = Self.side
        var bytes = [UInt8](repeating: 255, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                let c = color(x, y), i = (y * side + x) * 4
                bytes[i] = UInt8(c.0 * 255); bytes[i + 1] = UInt8(c.1 * 255); bytes[i + 2] = UInt8(c.2 * 255)
            }
        }
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        return try #require(CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4, space: space,
                                    bitmapInfo: CGBitmapInfo(rawValue: SmartCropFill.bitmapInfo), provider: provider, decode: nil,
                                    shouldInterpolate: true, intent: .defaultIntent))
    }

    private let green = (0.55, 0.8, 0.0)

    private func isInDisc(_ x: Int, _ y: Int) -> Bool {
        let dx = x - 300, dy = y - 300
        return dx * dx + dy * dy < 150 * 150
    }

    @Test func aPlainBackgroundGrowsWithItsOwnColour() throws {
        let image = try cover { isInDisc($0, $1) ? (0, 0, 0) : green }
        #expect(SmartCropFill.topShare(for: image) == 0.65)
        let canvas = try #require(SmartCropFill.compose(image, canvas: CGSize(width: 600, height: 800), topShare: 0.65))
        #expect(canvas.width == 600 && canvas.height == 800)
        let pixels = try #require(SmartCropFill.Pixels(canvas, width: 600, height: 800))
        // Arriba del todo, a los dos lados de cada costura y abajo: el mismo verde.
        for y in [2, 127, 129, 131, 726, 729, 732, 797] {
            let pixel = pixels[300, y]
            #expect(abs(pixel.x - 0.55) < 0.02 && abs(pixel.y - 0.8) < 0.02 && pixel.z < 0.02, "row \(y)")
        }
        // La portada, entera, en medio.
        #expect(pixels[300, 130 + 300].y < 0.05)
    }

    @Test func onlyAnEvenTopGrowsUpwards() throws {
        let image = try cover { x, y in
            y > 330 + (x * 7 % 120) ? (Double(x * y % 97) / 97, 0.2, 0.3) : (0.9, 0.9, 0.88)
        }
        #expect(SmartCropFill.topShare(for: image) == 1)
    }

    @Test func textureGradientsAndBarsAreCroppedInstead() throws {
        let texture = try cover { x, y in (x / 40 + y / 40) % 2 == 0 ? (0.8, 0.3, 0.2) : (0.2, 0.3, 0.6) }
        #expect(SmartCropFill.topShare(for: texture) == nil)
        let gradient = try cover { x, _ in (Double(x) / 600, 0.4, 0.4) }
        #expect(SmartCropFill.topShare(for: gradient) == nil)
        // Una franja negra encima de una foto: más negro parecería un error.
        let bar = try cover { x, y in y < 60 ? (0, 0, 0) : ((x / 30 + y / 30) % 2 == 0 ? (0.9, 0.5, 0.3) : (0.6, 0.7, 0.9)) }
        #expect(SmartCropFill.topShare(for: bar) == nil)
    }

    @Test func aWideFrameGrowsAndAThinOneGoes() throws {
        func framed(_ thickness: Int) throws -> CGImage {
            try cover { x, y in
                let edge = min(min(x, y), min(599 - x, 599 - y))
                if edge < thickness { return (0.96, 0.96, 0.94) }
                return (x / 30 + y / 30) % 2 == 0 ? (0.8, 0.3, 0.2) : (0.2, 0.3, 0.6)
            }
        }
        #expect(SmartCropFill.topShare(for: try framed(60)) == 0.65)
        let trimmed = ArtworkHybridV12.trimmedContent(try framed(15))
        #expect(trimmed.width < 575 && trimmed.width > 540)
        #expect(ArtworkHybridV12.trimmedContent(try framed(60)).width == 600)
    }

    @Test func withoutVisionItStillFollowsTheSubject() throws {
        let image = try cover { x, y in
            if x > 12, x < 210, y > 180, y < 420 { return (x / 12 + y / 12) % 2 == 0 ? (1, 1, 1) : (0, 0, 0) }
            return (0.3 + Double(x) / 3000, 0.35, 0.4)
        }
        let decision = ArtworkHybridV12.analyze(image, targetAspect: 0.75, allowVision: false)
        #expect(decision.useCrop && decision.provisional && decision.fillTopShare == nil)
        #expect(decision.offX < 75)
    }

    @Test func aDecisionTakenWithoutVisionIsKeptWhenItNeedsNone() throws {
        let image = try cover { isInDisc($0, $1) ? (0.1, 0.1, 0.1) : (0.2, 0.3, 0.7) }
        let decision = ArtworkHybridV12.analyze(image, targetAspect: 0.75, allowVision: false)
        #expect(decision.fillTopShare == 0.65 && !decision.provisional)
    }
}
