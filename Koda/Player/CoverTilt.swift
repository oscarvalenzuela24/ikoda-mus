import Foundation
import SwiftUI
#if os(iOS)
import CoreMotion
#endif

/// Inclinacion 3D de la portada en vertical (solo, sin letras), estilo mus §81:
/// CoreMotion a 20 Hz, baseline al activar (la postura al abrir sigue recta),
/// zona muerta, tope por eje, suavizado, y parada sin app activa, con Reduce
/// Motion, en modo bajo consumo o con calor serio — recuperandose sola al
/// remitir el calor o la bateria. Implementacion propia inspirada en el
/// comportamiento de referencia (Onda/Seaglass, all rights reserved: no se
/// copia codigo, solo la sensacion — grados, perspectiva 0.6 y brillo que
/// cruza la caratula).
@MainActor
@Observable
final class CoverTiltService {
    /// Rotacion final en grados (tras escala, tope y suavizado).
    private(set) var pitch: Double = 0
    private(set) var roll: Double = 0

    /// La vista nos quiere corriendo (puertas fuera del servicio).
    @ObservationIgnored private var wantRun = false
    @ObservationIgnored private var running = false
    @ObservationIgnored private var baselinePitch: Double?
    @ObservationIgnored private var baselineRoll: Double?
    @ObservationIgnored private var smoothPitch: Double = 0
    @ObservationIgnored private var smoothRoll: Double = 0

    #if os(iOS)
    @ObservationIgnored private let manager = CMMotionManager()
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init() {
        // Al remitir el calor o cambiar el modo de energia, reevaluar solos:
        // sin esto, una parada por termica dejaba la inclinacion muerta hasta reabrir.
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.evaluateRun() }
            },
            center.addObserver(forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.evaluateRun() }
            },
        ]
    }

    deinit {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
    }
    #endif

    func start() {
        wantRun = true
        evaluateRun()
    }

    func stop() {
        wantRun = false
        evaluateRun()
    }

    private func evaluateRun() {
        #if os(iOS)
        let info = ProcessInfo.processInfo
        let blocked = info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical
        let shouldRun = wantRun && !blocked && manager.isDeviceMotionAvailable
        if shouldRun, !running {
            running = true
            baselinePitch = nil
            baselineRoll = nil
            manager.deviceMotionUpdateInterval = 1.0 / 20.0
            manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
                guard let motion else { return }
                Task { @MainActor [weak self] in
                    self?.ingest(pitchRadians: motion.attitude.pitch, rollRadians: motion.attitude.roll)
                }
            }
        } else if !shouldRun, running {
            running = false
            manager.stopDeviceMotionUpdates()
            baselinePitch = nil
            baselineRoll = nil
            smoothPitch = 0
            smoothRoll = 0
            if pitch != 0 || roll != 0 {
                withAnimation(.smooth(duration: 0.45)) {
                    pitch = 0
                    roll = 0
                }
            }
        }
        #endif
    }

    #if os(iOS)
    private func ingest(pitchRadians: Double, rollRadians: Double) {
        guard running else { return }
        // Sin bateria o con calor serio: parar aqui; evaluateRun nos relanza solos al remitir.
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical {
            evaluateRun()
            return
        }
        let pitchDeg = pitchRadians * 180 / .pi
        let rollDeg = rollRadians * 180 / .pi
        guard let basePitch = baselinePitch, let baseRoll = baselineRoll else {
            baselinePitch = pitchDeg
            baselineRoll = rollDeg
            return
        }
        // Relativo a la postura al activar, con zona muerta y tope por eje.
        // Signos como en la referencia probada en dispositivo: pitch (alrededor
        // del eje horizontal) invierte, roll (vertical) suma.
        let relPitch = shaped(pitchDeg - basePitch, limit: 12, scale: -0.32)
        let relRoll = shaped(rollDeg - baseRoll, limit: 14, scale: 0.36)
        smoothPitch += (relPitch - smoothPitch) * 0.2
        smoothRoll += (relRoll - smoothRoll) * 0.2
        // Solo se publica si el cambio se ve: quieto no redibuja nada.
        if abs(smoothPitch - pitch) >= 0.3 { pitch = smoothPitch }
        if abs(smoothRoll - roll) >= 0.3 { roll = smoothRoll }
    }

    private func shaped(_ relativeDegrees: Double, limit: Double, scale: Double) -> Double {
        let dead = 1.5
        guard abs(relativeDegrees) > dead else { return 0 }
        let scaled = (abs(relativeDegrees) - dead) * scale * (relativeDegrees < 0 ? -1 : 1)
        return max(-limit, min(limit, scaled))
    }
    #endif
}

/// Envuelve la portada: recorte con su radio, brillo que cruza con la
/// inclinacion y rotacion 3D en dos ejes. Desactivado (o en Mac) es solo el
/// recorte, como siempre fue la cadena de `floatingArtwork`.
struct CoverTiltModifier: ViewModifier {
    let service: CoverTiltService
    let enabled: Bool
    let radius: CGFloat

    func body(content: Content) -> some View {
        let tiltX = enabled ? service.pitch : 0
        let tiltY = enabled ? service.roll : 0
        let shift = CGFloat(tiltY / 30)
        content
            .clipShape(.rect(cornerRadius: radius, style: .continuous))
            .overlay {
                if enabled {
                    LinearGradient(colors: [Color.white.opacity(0), Color.white.opacity(0.18), Color.white.opacity(0)],
                                   startPoint: UnitPoint(x: 0.3 - shift, y: 0),
                                   endPoint: UnitPoint(x: 0.9 - shift, y: 1))
                        .blendMode(.screen)
                        .clipShape(.rect(cornerRadius: radius, style: .continuous))
                        .allowsHitTesting(false)
                }
            }
            .rotation3DEffect(.degrees(tiltX), axis: (x: 1, y: 0, z: 0), perspective: 0.6)
            .rotation3DEffect(.degrees(tiltY), axis: (x: 0, y: 1, z: 0), perspective: 0.6)
    }
}
