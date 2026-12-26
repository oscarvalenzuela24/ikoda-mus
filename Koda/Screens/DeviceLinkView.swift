import KodaCore
import SwiftUI

/// Settings → Vincular con el ordenador: pair with Limusic, see and drive what it plays, and move
/// the music either way.
struct DeviceLinkView: View {
    @Environment(AppModel.self) private var app
    @Environment(Player.self) private var player
    @State private var code = ""
    @State private var server = ""

    private var link: DeviceLink { app.deviceLink }

    var body: some View {
        Form {
            if link.isLinked { linked } else { pairing }
            if let error = link.error {
                Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
            }
        }
        .navigationTitle("Ordenador")
    }

    @ViewBuilder private var pairing: some View {
        Section {
            TextField("Código de 6 letras", text: $code)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.characters)
                #endif
            Button(link.isPairing ? "Vinculando…" : "Vincular") {
                Task { await link.pair(code: code, server: server) }
            }
            .disabled(code.count < 6 || link.isPairing)
        } footer: {
            Text("En Limusic, en el ordenador, elige vincular un teléfono y escribe aquí el código que aparece.")
        }
        Section {
            TextField(LinkWire.defaultServer, text: $server)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
        } header: {
            Text("Servidor")
        } footer: {
            Text("Déjalo vacío para usar el de Limusic. El servidor pasa la canción, la cola y los controles entre tus dos equipos.")
        }
    }

    @ViewBuilder private var linked: some View {
        Section {
            LabeledContent("Estado", value: link.status == .connected ? "Conectado" : "Conectando…")
            ForEach(link.state.others) { device in
                LabeledContent(device.name, value: device.isConnected ? "Disponible" : "Desconectado")
            }
        }
        if let other = link.state.remotePlayer, let track = link.state.room.track {
            Section("Sonando en \(other.name)") {
                VStack(alignment: .leading) {
                    Text(track.title).lineLimit(1)
                    Text(track.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack(spacing: 32) {
                    control("backward.fill", "Anterior") { link.control(LinkWire.Action("previous")) }
                    control(link.state.room.isPlaying ? "pause.fill" : "play.fill",
                            link.state.room.isPlaying ? "Pausar" : "Reproducir") {
                        link.control(LinkWire.Action(link.state.room.isPlaying ? "pause" : "play"))
                    }
                    control("forward.fill", "Siguiente") { link.control(LinkWire.Action("next")) }
                }
                .frame(maxWidth: .infinity)
                Button("Seguir escuchando aquí", systemImage: "iphone") { link.continueHere() }
                    .disabled(!track.isPlayable)
            }
        } else if player.current != nil {
            Section {
                ForEach(link.state.others.filter(\.isConnected)) { device in
                    Button("Pasar a \(device.name)", systemImage: "desktopcomputer") { link.handOff(to: device.id) }
                        // The other device takes what this phone last reported.
                        .disabled(!link.state.isPlayer)
                }
            } footer: {
                if !link.state.isPlayer { Text("Reproduce algo aquí para poder pasarlo al ordenador.") }
            }
        }
        Section {
            Button("Volver a conectar", systemImage: "arrow.clockwise") { link.connect() }
            Button("Desvincular", systemImage: "trash", role: .destructive) { link.unlink() }
        }
    }

    private func control(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.title2).frame(width: 44, height: 44) }
            .buttonStyle(.borderless)
            .accessibilityLabel(label)
    }
}
