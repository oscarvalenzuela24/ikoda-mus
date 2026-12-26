import KodaCore
import SwiftUI

/// The mini player while the computer has the music (Limusic's device link), as Music shows what
/// another of your devices plays: its song, play/pause and skip. A tap opens the link's page, with
/// Continue Here.
struct RemoteMiniBar: View {
    let link: DeviceLink
    let open: () -> Void
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    private var isInline: Bool { placement == .inline }

    var body: some View {
        let room = link.state.room
        HStack(spacing: 12) {
            HStack(spacing: 12) {
                ArtworkView(artwork: room.track?.song.artwork, size: isInline ? 28 : 36,
                            cornerRadius: isInline ? 8 : 10)
                VStack(alignment: .leading, spacing: 0) {
                    Text(room.track?.title ?? "")
                        .font(.scaled(.subheadline).weight(.semibold))
                        .lineLimit(1)
                    if !isInline {
                        Label("Sonando en \(link.state.remotePlayer?.name ?? "tu ordenador")",
                              systemImage: "desktopcomputer")
                            .font(.scaled(.caption))
                            .foregroundStyle(.tint)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(.rect)
            .onTapGesture(perform: open)
            .accessibilityAddTraits(.isButton)

            button(room.isPlaying ? "pause.fill" : "play.fill", room.isPlaying ? "Pausar" : "Reproducir") {
                link.control(LinkWire.Action(room.isPlaying ? "pause" : "play"))
            }
            if !isInline {
                button("forward.fill", "Siguiente") { link.control(LinkWire.Action("next")) }
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, 8)
        .sensoryFeedback(.impact(weight: .light), trigger: room.isPlaying)
    }

    private func button(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.scaledSystem(size: 18))
                .frame(width: 36, height: 36)
                .contentShape(.rect)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
