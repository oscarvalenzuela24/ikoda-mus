import KodaCore
import SwiftUI

/// La cuenta de Spotify, en Ajustes: conectarla, ver cuál es y desconectarla. La música vive en
/// su pestaña (`SpotifyHomeView`).
struct SpotifyView: View {
    @Environment(AppModel.self) private var app
    @State private var message: String?
    @State private var confirmsDisconnect = false

    private var auth: SpotifyAuth { app.spotifyAuth }

    var body: some View {
        Form {
            if auth.isConnected {
                Section("Cuenta") {
                    LabeledContent("Conectado como", value: auth.accountName.isEmpty ? "Spotify Premium" : auth.accountName)
                    Button("Desconectar", role: .destructive) { confirmsDisconnect = true }
                        .confirmationDialog("¿Desconectar Spotify?", isPresented: $confirmsDisconnect, titleVisibility: .visible) {
                            Button("Desconectar", role: .destructive) { disconnect() }
                        } message: {
                            Text("Lo que descargaste se queda en mus.")
                        }
                }
                if auth.needsClientId {
                    Section {
                        clientIdField
                    } header: {
                        Text("Falta el Client ID")
                    } footer: {
                        Text("Pega el mismo Client ID con el que conectaste.")
                    }
                }
            } else {
                Section {
                    clientIdField
                    Button {
                        connect()
                    } label: {
                        HStack {
                            Text(auth.isConnecting ? "Conectando…" : "Conectar Spotify")
                            Spacer()
                            if auth.isConnecting { ProgressView() }
                        }
                    }
                    .disabled(auth.isConnecting || auth.clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } footer: {
                    Text("Crea una app en developer.spotify.com con el redirect \(SpotifyAuth.redirectURI) y pega aquí su Client ID. La sesión se guarda en el Keychain de este iPhone.")
                }
            }
            if let message {
                Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Spotify")
    }

    private var clientIdField: some View {
        TextField("Client ID de tu app de Spotify", text: Bindable(auth).clientId)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
    }

    private func connect() {
        message = nil
        Task {
            do {
                try await auth.connect()
                app.spotifyCatalogue.invalidate()
                await app.spotifyCatalogue.refresh()
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func disconnect() {
        app.spotifyDJ?.stop()
        app.spotifyExternal?.stop()
        auth.disconnect()
        app.spotifyCatalogue.invalidate()
    }
}

// MARK: - Dispositivos

/// "Escuchar en" dentro del reproductor, como en mus: este iPhone (Koda),
/// lo que suena en Spotify ahora mismo, la salida del sistema (AirPlay) y
/// los dispositivos Spotify (Alexa/Connect). Tocar un dispositivo manda la
/// canción actual si vino del catálogo de Spotify (con su posicion).
struct SpotifyDevicesSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var devices: [SpotifyDevice] = []
    @State private var spotifyNow: SpotifyPlaybackState?
    @State private var message: String?
    @State private var isWorking = false
    @State private var isLoadingDevices = true

    private var localTrackId: String? { app.spotifyPlayback.spotifyTrackID(for: player.current) }
    private var ext: SpotifyExternalSessionController? { app.spotifyExternal?.isActive == true ? app.spotifyExternal : nil }

    var body: some View {
        NavigationStack {
            List {
                if let message {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    Button {
                        if let tv = app.tv, tv.isChosen {
                            tv.bringHere()
                        } else if let ext {
                            ext.stop(pauseDevice: true)
                            player.resume()
                        } else if let dj = app.spotifyDJ, dj.isActive {
                            dj.stop()
                            player.resume()
                        }
                        dismiss()
                    } label: {
                        deviceRow(icon: "iphone", title: "Este iPhone (mus)",
                                  subtitle: player.current.map { "\($0.title) — \($0.artistLine)" } ?? "Nada sonando en mus",
                                  badge: player.wantsToPlay && app.remoteSession == nil && app.spotifyDJ?.isActive != true ? "SONANDO" : nil)
                    }
                    .buttonStyle(.plain)
                    if let dj = app.spotifyDJ, dj.isActive {
                        HStack(spacing: 12) {
                            Image(systemName: "mic.circle.fill").foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Este iPhone (\(dj.sourceName))").lineLimit(1)
                                Text("\(dj.stateTitle) — \(dj.stateArtist)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Text("SONANDO").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                            Button("Detener") { dj.stop() }
                            .padding(.horizontal, 10).frame(minHeight: 44)
                                .font(.caption.weight(.semibold))
                        }
                    }
                    if let ext {
                        HStack(spacing: 12) {
                            Image(systemName: "speaker.wave.2").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(ext.deviceName.isEmpty ? "Dispositivo Spotify" : ext.deviceName).lineLimit(1)
                                Text("\(ext.stateTitle) — \(ext.stateArtist)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Text(ext.isPaused ? "PAUSADO" : "SONANDO").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                            Button("Detener") { ext.stop() }
                            .padding(.horizontal, 10).frame(minHeight: 44)
                                .font(.caption.weight(.semibold))
                        }
                    }
                    HStack(spacing: 12) {
                        Image(systemName: "airplayaudio").foregroundStyle(.secondary)
                        Text("AirPlay / Bluetooth (sistema)")
                        Spacer()
                        AirPlayButton()
                            .frame(width: 44, height: 32)
                    }
                } header: {
                    Text("Escuchar en")
                }

                if let tv = app.tv {
                    Section {
                        TVRows(session: tv) { dismiss() }
                    } header: {
                        Text("Tele")
                    }
                }

                if ext == nil, let spot = spotifyNow {
                    Section {
                        HStack(spacing: 12) {
                            Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(spot.deviceName.isEmpty ? "Dispositivo Spotify" : spot.deviceName).lineLimit(1)
                                Text("\(spot.title) — \(spot.artistLine)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Text(spot.isPlaying ? "SONANDO" : "PAUSADO").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("Spotify ahora")
                    }
                }

                if app.spotifyAuth.isConnected {
                Section {
                    if devices.isEmpty {
                        if isLoadingDevices {
                            ProgressView().frame(maxWidth: .infinity, alignment: .center)
                        } else {
                            Text("Sin dispositivos Spotify. Reproduce algo en tu Alexa una vez y vuelve a abrir esta lista.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(devices) { device in
                        Button {
                            Task { await playThere(device) }
                        } label: {
                            deviceRow(icon: device.type == "Speaker" ? "speaker.wave.2" : "iphone",
                                      title: device.name,
                                      subtitle: device.type.isEmpty ? nil : device.type,
                                      badge: device.isActive ? "ACTIVO" : nil)
                        }
                        .buttonStyle(.plain)
                        .disabled(isWorking)
                    }
                } header: {
                    Text("Dispositivos Spotify (Alexa / Connect)")
                }
                }

                if app.spotifyAuth.isConnected, player.current != nil && localTrackId == nil {
                    Text("Esta canción no es de Spotify: tocar un dispositivo mueve la sesión de Spotify alli (sigue lo que sonaba en Spotify).")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .tvPairing(app.tv) { dismiss() }
            .navigationTitle("Escuchar en")
            .task { await load() }
            .refreshable { await load() }
        }
    }

    private func deviceRow(icon: String, title: String, subtitle: String?, badge: String?) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).lineLimit(1)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if let badge {
                Text(badge).font(.caption2.weight(.bold)).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }

    private func load() async {
        guard app.spotifyAuth.isConnected else { return }
        do {
            // El dispositivo SDK del DJ no es fila: ya tiene la suya arriba
            // ("Este iPhone (DJ...)"); tocarlo aquí transferia y el pause async
            // de stop() podia pausar la sesión recien adoptada.
            devices = try await app.spotifyAPI.devices().filter { !SpotifyWebDJController.isThisPhone($0.name) }
        } catch {
            message = error.localizedDescription
        }
        spotifyNow = try? await app.spotifyAPI.currentlyPlaying()
        await app.refreshExternalOnForeground()
        isLoadingDevices = false
    }

    private func playThere(_ device: SpotifyDevice) async {
        isWorking = true
        defer { isWorking = false }
        do {
            if device.isActive || localTrackId == nil {
                // La sesión de Spotify continua en ese dispositivo (mus).
                try await app.transferToDevice(deviceId: device.id, name: device.name)
            } else if let trackId = localTrackId {
                // Esta canción concreta, en su posicion.
                try await app.sendToDevice(deviceId: device.id, name: device.name,
                                           uris: ["spotify:track:\(trackId)"],
                                           positionMs: Int(player.position() * 1000))
            }
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }
}
