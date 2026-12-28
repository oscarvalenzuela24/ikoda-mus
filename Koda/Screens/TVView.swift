import KodaCore
import SwiftUI

/// The TVs with mus on this Wi‑Fi, as rows for a list: a tap plays there. The first time, the TV
/// shows four digits to type here.
struct TVRows: View {
    let session: TVSession
    /// The TV tapped is already the output.
    var onChosen: () -> Void = {}

    private var remote: TVRemote { session.remote }

    var body: some View {
        Group {
            if remote.televisions.isEmpty {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Buscando teles con mus abierto…").foregroundStyle(.secondary)
                }
            }
            ForEach(remote.televisions) { television in
                Button { choose(television) } label: { row(television) }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing) {
                        if television.isPaired {
                            Button("Olvidar", systemImage: "trash", role: .destructive) { remote.forget(television.id) }
                        }
                    }
            }
            if let message = remote.message {
                Text(message).font(.scaled(.footnote)).foregroundStyle(.secondary)
            }
        }
    }

    private func choose(_ television: TVRemote.Television) {
        if session.isChosen, remote.status.television == television.id { return onChosen() }
        session.choose(television.id)
    }

    private func row(_ television: TVRemote.Television) -> some View {
        let isCurrent = remote.status.television == television.id
        return HStack(spacing: 12) {
            Image(systemName: "tv").foregroundStyle(isCurrent && session.isChosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            VStack(alignment: .leading, spacing: 2) {
                Text(television.name).lineLimit(1)
                if let detail = detail(television, isCurrent: isCurrent) {
                    Text(detail).font(.scaled(.caption)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if isCurrent, session.isChosen {
                Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint)
            } else if isCurrent, remote.status != .off {
                ProgressView()
            }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent && session.isChosen ? .isSelected : [])
    }

    private func detail(_ television: TVRemote.Television, isCurrent: Bool) -> String? {
        if isCurrent {
            if case .reconnecting = remote.status { return "Reconectando…" }
            if session.isActive { return "\(session.stateTitle) — \(session.stateArtist)" }
            if session.isChosen { return "Lista: lo que pongas suena ahí" }
        }
        if !television.isNearby { return "Abre mus en la tele" }
        return television.isPaired ? nil : "Toca para emparejar"
    }
}

/// What the rows need around them, on the whole list: the search while it is open, and the code.
/// Not on the rows themselves, where a list would give each one its own.
private struct TVPairing: ViewModifier {
    let session: TVSession
    let onChosen: () -> Void
    @State private var code = ""

    private var remote: TVRemote { session.remote }

    func body(content: Content) -> some View {
        content
        .onAppear { remote.startSearching() }
        .onDisappear {
            remote.stopSearching()
            // A code left unanswered would stay on the TV.
            if asksForCode { remote.disconnect() }
        }
        .onChange(of: session.isChosen) { _, chosen in if chosen { onChosen() } }
        .sensoryFeedback(.success, trigger: session.isChosen) { _, chosen in chosen }
        .alert("Código de la tele", isPresented: Binding(get: { asksForCode }, set: { _ in })) {
            TextField("0000", text: $code)
                #if os(iOS)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                #endif
            Button("Conectar") {
                remote.submit(code: code.trimmingCharacters(in: .whitespaces))
                code = ""
            }
            Button("Cancelar", role: .cancel) {
                code = ""
                remote.disconnect()
            }
        } message: {
            Text(wasWrong ? "Ese código no es. Mira la tele y prueba otra vez." : "Escribe las cuatro cifras que ves en \(remote.deviceName).")
        }
    }

    private var asksForCode: Bool {
        if case .needsCode = remote.status { return !isChecking }
        return false
    }
    private var wasWrong: Bool { remote.status.isWrongCode }
    private var isChecking: Bool { remote.isCheckingCode }
}

extension View {
    /// Goes on the list that holds `TVRows`; `onChosen` once a TV is the output.
    @ViewBuilder
    func tvPairing(_ session: TVSession?, onChosen: @escaping () -> Void = {}) -> some View {
        if let session { modifier(TVPairing(session: session, onChosen: onChosen)) } else { self }
    }
}

/// Settings → Tele: the same rows, reachable with nothing playing.
struct TVView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        List {
            if let tv = app.tv {
                Section {
                    TVRows(session: tv)
                } footer: {
                    Text("Con una tele elegida, todo lo que pongas en mus suena en ella y tu iPhone hace de mando. Los dos tienen que estar en la misma Wi‑Fi, con mus abierto en la tele.")
                }
                if tv.isChosen {
                    Section {
                        if tv.librarySong != nil {
                            Button("Seguir en este iPhone", systemImage: "iphone") { tv.bringHere() }
                        }
                        Button("Desconectar", systemImage: "xmark.circle", role: .destructive) { tv.leave() }
                    } footer: {
                        Text("Al desconectar, la tele sigue sonando.")
                    }
                }
            }
        }
        .tvPairing(app.tv)
        .navigationTitle("Tele")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}
