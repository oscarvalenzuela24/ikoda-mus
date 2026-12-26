import KodaCore
import SwiftUI

/// The offline DJ at the top of Radio, as Music shows its own stations: a wide card in the
/// colours of what is playing, one button to start, and while it runs, what comes next.
struct OfflineDJCard: View {
    @Environment(AppModel.self) private var app
    @Environment(Player.self) private var player
    @State private var palette = PaletteModel()
    /// Read when the page shows: listing what is held sorts the whole index.
    @State private var heldCount = 0

    private var dj: OfflineDJSession { app.offlineDJ }
    private var playing: Song? { dj.state == .playing ? player.current : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                if let playing {
                    ArtworkView(artwork: playing.artwork, size: 64, cornerRadius: 8)
                } else {
                    Image(systemName: "waveform")
                        .font(.scaled(.title).weight(.semibold))
                        .symbolEffect(.variableColor.iterative, isActive: dj.state != .idle)
                        .frame(width: 64, height: 64)
                        .background(.white.opacity(0.18), in: .rect(cornerRadius: 8, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("DJ Offline").font(.scaled(.title2).weight(.bold))
                    Text(subtitle).font(.scaled(.subheadline)).opacity(0.85).lineLimit(2)
                }
                Spacer(minLength: 8)
                Button {
                    dj.state == .idle ? dj.start(app: app) : dj.stop(app: app)
                } label: {
                    Image(systemName: dj.state == .idle ? "play.fill" : "stop.fill")
                        .font(.scaled(.title3))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .disabled(dj.state == .idle && heldCount < 2)
                .accessibilityLabel(dj.state == .idle ? "Start DJ Offline" : "Stop DJ Offline")
            }
            if dj.state == .idle, heldCount > 1 {
                @Bindable var dj = dj
                Picker("Ambiente", selection: $dj.mood) {
                    Text("Mezcla").tag(OfflineDJ.Mood.mix)
                    Text("Tranquila").tag(OfflineDJ.Mood.calm)
                    Text("Con energía").tag(OfflineDJ.Mood.energetic)
                }
                .pickerStyle(.segmented)
                // The card is always dark, whatever the app's appearance.
                .environment(\.colorScheme, .dark)
            }
            if case .preparing(let done, let total) = dj.state {
                ProgressView(value: Double(done), total: Double(max(1, total))).tint(.white)
            }
            if let playing, let next = player.upcoming.first?.song {
                VStack(alignment: .leading, spacing: 2) {
                    Text("A continuación: \(next.title) — \(next.artistLine)").font(.scaled(.footnote).weight(.semibold)).lineLimit(1)
                    if let note = dj.note(after: playing.id) {
                        Text(note).font(.scaled(.footnote)).opacity(0.8)
                    }
                }
            }
        }
        .foregroundStyle(.white)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            // Deep indigo with no song; the cover's colours, dimmed under white text, with one.
            ZStack {
                LinearGradient(colors: [Color(red: 0.23, green: 0.18, blue: 0.65), Color(red: 0.08, green: 0.07, blue: 0.24)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                if playing != nil {
                    palette.palette.accent.overlay(.black.opacity(0.45))
                }
            }
        }
        .clipShape(.rect(cornerRadius: 18, style: .continuous))
        .animation(.smooth, value: dj.state)
        .task(id: app.downloads.songs.count) { heldCount = dj.playable(app: app).count }
        .task(id: playing?.id) { await palette.load(playing?.artwork) }
    }

    private var subtitle: String {
        switch dj.state {
        case .idle: heldCount < 2 ? "Descarga música para mezclarla sin conexión" : "Una sesión continua con tus descargas"
        case .preparing(let done, let total): "Preparando la sesión… \(done) de \(total)"
        case .playing: playing.map { "\($0.title) — \($0.artistLine)" } ?? "Sonando"
        }
    }
}
