import KodaCore
import SwiftUI

/// Pauses playback after a while, or when the playing song ends.
@MainActor
@Observable
final class SleepTimer {
    enum Mode: Equatable {
        case off
        case at(Date)
        case endOfSong
    }

    private(set) var mode: Mode = .off
    private let player: Player
    /// Sesion externa (la pone AppModel): al expirar se pausa el aparato, no lo local.
    @ObservationIgnored var remote: () -> (any RemoteSession)? = { nil }
    private var external: (any RemoteSession)? { remote() }
    /// DJ web de Spotify (la pone AppModel): al expirar se pausa el DJ, no lo local.
    weak var dj: SpotifyWebDJController?
    private var task: Task<Void, Never>?

    static let presets = [5, 10, 15, 30, 45, 60, 90]

    init(player: Player) {
        self.player = player
    }

    var isActive: Bool { mode != .off }

    func start(minutes: Int) {
        cancel()
        let end = Date().addingTimeInterval(TimeInterval(minutes * 60))
        mode = .at(end)
        task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(minutes * 60))
            guard !Task.isCancelled, let self, self.mode == .at(end) else { return }
            if let external, external.isActive {
                external.pauseFromUI()
            } else if let dj, dj.isActive {
                dj.pauseFromUI()
            } else {
                self.player.pause(from: "the sleep timer")
            }
            self.mode = .off
        }
    }

    func stopAtEndOfSong() {
        cancel()
        mode = .endOfSong
        if let external, external.isActive {
            // Sin item local que termine: se vigila la posicion externa con
            // ancla en la pista armada (el sondeo puede saltar el final al
            // avanzar el dispositivo a la siguiente cancion).
            var lastTrackId = external.trackId
            var lastPosition = external.position()
            var lastDuration = external.durationSec
            task = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, self.mode == .endOfSong else { return }
                    guard let ext = self.external, ext.isActive else {
                        self.mode = .off
                        return
                    }
                    let nearEnd = lastDuration > 0 && lastPosition >= lastDuration - 2
                    if !ext.isPaused, ext.durationSec > 0, ext.position() >= ext.durationSec - 0.5 {
                        ext.pauseFromUI()
                        self.mode = .off
                        return
                    }
                    if ext.trackId != lastTrackId, nearEnd {
                        ext.pauseFromUI()
                        self.mode = .off
                        return
                    }
                    lastTrackId = ext.trackId
                    lastPosition = ext.position()
                    lastDuration = ext.durationSec
                }
            }
            return
        }
        if let dj, dj.isActive {
            // Como la externa: sin item local que termine, se vigila la posicion
            // del DJ con ancla en la pista armada.
            var lastTrackId = dj.trackId
            var lastPosition = dj.position()
            var lastDuration = dj.durationSec
            task = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, self.mode == .endOfSong else { return }
                    guard let dj = self.dj, dj.isActive else {
                        self.mode = .off
                        return
                    }
                    let nearEnd = lastDuration > 0 && lastPosition >= lastDuration - 2
                    if !dj.isPaused, dj.durationSec > 0, dj.position() >= dj.durationSec - 0.5 {
                        dj.pauseFromUI()
                        self.mode = .off
                        return
                    }
                    if dj.trackId != lastTrackId, nearEnd {
                        dj.pauseFromUI()
                        self.mode = .off
                        return
                    }
                    lastTrackId = dj.trackId
                    lastPosition = dj.position()
                    lastDuration = dj.durationSec
                }
            }
            return
        }
        player.stopsAtEndOfSong = true
        // The player clears the flag when it pauses; follow it so the timer shows off again.
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.mode == .endOfSong else { return }
                if self.external?.isActive == true { self.stopAtEndOfSong(); return }
                if self.dj?.isActive == true { self.stopAtEndOfSong(); return }
                if !self.player.stopsAtEndOfSong {
                    self.mode = .off
                    return
                }
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        if mode == .endOfSong { player.stopsAtEndOfSong = false }
        mode = .off
    }

    /// "12:04 left", "End of song", for the indicator in Now Playing.
    func label(at date: Date) -> String {
        switch mode {
        case .off: return ""
        case .endOfSong: return "End of song"
        case .at(let end):
            let left = max(0, end.timeIntervalSince(date))
            return Duration.seconds(left.rounded(.up)).formatted(.time(pattern: left >= 3600 ? .hourMinuteSecond : .minuteSecond))
        }
    }
}

/// The sleep timer's choices, for a menu.
struct SleepTimerMenu: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let timer = app.sleepTimer
        Menu {
            if timer.isActive {
                Button("Turn Off Timer", systemImage: "moon.zzz", role: .destructive) { timer.cancel() }
            }
            Section("Stop Playing After") {
                ForEach(SleepTimer.presets, id: \.self) { minutes in
                    Button(minutes < 60 ? "\(minutes) minutes" : minutes == 60 ? "1 hour" : "1 hour \(minutes - 60) minutes") {
                        timer.start(minutes: minutes)
                    }
                }
                Button("End of Song", systemImage: "music.note") { timer.stopAtEndOfSong() }
            }
        } label: {
            Label("Sleep Timer", systemImage: timer.isActive ? "moon.fill" : "moon")
        }
    }
}
