import KodaCore
import SwiftUI

/// Shuffle, repeat and autoplay over the list of what plays next.
struct QueuePanel: View {
    @Environment(AppModel.self) private var model
    @Environment(Player.self) private var player
    @Environment(Library.self) private var library
    /// What the last Clear or Remove took out, offered back for a few seconds.
    @State private var undo: Undo?
    @State private var removals = 0
    /// Cola del DJ web (bajo demanda al abrir el panel, como la externa).
    @State private var djQueueCurrent: SpotifyTrack?
    @State private var djQueueTracks: [SpotifyTrack] = []
    @State private var djQueueNote: String?

    private enum Undo: Equatable {
        case cleared([Song])
        /// One song, and where it stood among the upcoming ones.
        case removed(Song, at: Int)

        var label: String {
            switch self {
            case .cleared: "Undo"
            case .removed: "Undo Remove"
            }
        }
    }

    var body: some View {
        Group {
            if let tv = model.tv, tv.isActive {
                tvQueue(tv)
            } else if let ext = model.spotifyExternal, ext.isActive {
                externalQueue(ext)
            } else if let dj = model.spotifyDJ, dj.isActive {
                // Con el DJ sonando manda Spotify, no la cola local residual:
                // la rama local ni se instancia (moverla sonaria local por error).
                djQueue(dj)
            } else {
                localBody
            }
        }
        .task(id: undo) {
            guard undo != nil else { return }
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            undo = nil
        }
    }

    /// The TV's queue, edited as this phone's own: a tap jumps, a long press drags, swipes remove
    /// or play next.
    private func tvQueue(_ tv: TVSession) -> some View {
        let remote = tv.remote
        return VStack(spacing: 12) {
            HStack(spacing: 8) {
                toggle("Shuffle", systemImage: "shuffle", isOn: remote.isShuffled) { remote.setShuffle(!remote.isShuffled) }
                toggle(remote.repeatMode == .one ? "Repeat One" : "Repeat",
                       systemImage: remote.repeatMode == .one ? "repeat.1" : "repeat",
                       isOn: remote.repeatMode != .off) { remote.setRepeat(remote.repeatMode.next) }
            }
            HStack {
                Text(remote.queue.isEmpty ? "Nothing Up Next" : "Up Next")
                    .font(.scaled(.headline))
                    .foregroundStyle(Color.primary)
                Spacer()
                if !remote.queue.isEmpty {
                    Button("Clear") { withAnimation { remote.clearQueue() } }
                        .font(.scaled(.subheadline))
                        .foregroundStyle(Color.secondary)
                }
            }
            List {
                if remote.queue.isEmpty {
                    Text("Nothing playing next. Songs you play will appear here.")
                        .foregroundStyle(Color.secondary)
                        .listRowBackground(Color.clear)
                }
                ForEach(remote.queue) { item in
                    QueueRow(song: item.song)
                        .contentShape(.rect)
                        .onTapGesture { remote.jump(to: item) }
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                        .listRowBackground(Color.clear)
                        .listRowSeparatorTint(Color.primary.opacity(0.15))
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button("Remove", systemImage: "minus.circle", role: .destructive) { withAnimation { remote.remove(item) } }
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { withAnimation { remote.move(item, to: 0) } }
                                .tint(.indigo)
                        }
                        .accessibilityAction(named: "Play") { remote.jump(to: item) }
                }
                .onMove { source, destination in
                    guard let first = source.first, remote.queue.indices.contains(first) else { return }
                    remote.move(remote.queue[first], to: destination)
                }
            }
            .listStyle(.plain)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .scrollContentBackground(.hidden)
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.04),
                                         .init(color: .black, location: 0.94), .init(color: .clear, location: 1)],
                                 startPoint: .top, endPoint: .bottom))
        }
    }

    /// La cola del dispositivo externo (Alexa/app) via REST, solo lectura salvo
    /// el salto de mus (siguiente si es la primera) y shuffle/repeat. La rama
    /// local ni se instancia en externo: ningun gesto/swipe/menu suyo puede
    /// sonar local por accidente (auditoria de riesgos R1).
    @ViewBuilder
    private func externalQueue(_ ext: SpotifyExternalSessionController) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                toggle("Shuffle", systemImage: "shuffle", isOn: ext.shuffleOn) {
                    ext.setShuffleFromUI(!ext.shuffleOn)
                }
                toggle(ext.repeatState == "track" ? "Repeat One" : "Repeat",
                       systemImage: ext.repeatState == "track" ? "repeat.1" : "repeat",
                       isOn: ext.repeatState != "off") {
                    ext.cycleRepeatFromUI()
                }
            }
            HStack {
                Text(ext.queueTracks.isEmpty && ext.queueCurrentlyPlaying == nil ? "Nothing Up Next" : "Up Next")
                    .font(.scaled(.headline))
                    .foregroundStyle(Color.primary)
                Spacer()
                Text(ext.deviceName.isEmpty ? "Spotify" : ext.deviceName)
                    .font(.scaled(.subheadline))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }
            List {
                Section {
                    if let note = ext.queueNote {
                        Text(note)
                            .font(.scaled(.footnote))
                            .foregroundStyle(Color.secondary)
                    }
                    if let current = ext.queueCurrentlyPlaying {
                        ExternalQueueRow(track: current)
                            .contentShape(.rect)
                            .onTapGesture { ext.resumeFromUI() }
                            .accessibilityAction(named: "Play") { ext.resumeFromUI() }
                            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                            .listRowBackground(Color.clear)
                            .listRowSeparatorTint(Color.primary.opacity(0.15))
                    }
                    ForEach(Array(ext.queueTracks.enumerated()), id: \.offset) { _, track in
                        ExternalQueueRow(track: track)
                            .contentShape(.rect)
                            .onTapGesture { Task { await ext.playQueueItem(track) } }
                            .accessibilityAction(named: "Play") { Task { await ext.playQueueItem(track) } }
                            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                            .listRowBackground(Color.clear)
                            .listRowSeparatorTint(Color.primary.opacity(0.15))
                    }
                    .onMove { source, destination in
                        guard let first = source.first, ext.queueTracks.indices.contains(first) else { return }
                        ext.dragQueueItem(ext.queueTracks[first], toDestination: destination)
                    }
                    if ext.queueTracks.isEmpty && ext.queueCurrentlyPlaying == nil {
                        Text("Nothing in this device's queue.")
                            .foregroundStyle(Color.secondary)
                    }
                }
            }
            .listStyle(.plain)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .scrollContentBackground(.hidden)
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.04),
                                         .init(color: .black, location: 0.94), .init(color: .clear, location: 1)],
                                 startPoint: .top, endPoint: .bottom))
        }
        .task(id: ext.deviceId) {
            ext.setQueueWanted(true)
        }
        .onDisappear { ext.setQueueWanted(false) }
    }

    /// Cola del DJ web por REST (su dispositivo SDK): solo lectura. La sesión
    /// la lleva Spotify y su API no deja mover, quitar ni saltar a un tema
    /// concreto de la cola: Anterior/Siguiente es como se navega el DJ.
    private func djQueue(_ dj: SpotifyWebDJController) -> some View {
        VStack(spacing: 12) {
            HStack {
                Text("DJ de Spotify")
                    .font(.scaled(.headline))
                    .foregroundStyle(Color.primary)
                Spacer()
                Text(dj.stateTitle.isEmpty ? "Spotify DJ" : dj.stateTitle)
                    .font(.scaled(.subheadline))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }
            List {
                Section {
                    if let note = djQueueNote {
                        Text(note)
                            .font(.scaled(.footnote))
                            .foregroundStyle(Color.secondary)
                    }
                    Text("Spotify runs the DJ session: its queue can't be moved, removed or jumped to a specific song from here. Use Previous/Next to move around.")
                        .font(.scaled(.footnote))
                        .foregroundStyle(Color.secondary)
                    if let current = djQueueCurrent {
                        ExternalQueueRow(track: current)
                            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                            .listRowBackground(Color.clear)
                            .listRowSeparatorTint(Color.primary.opacity(0.15))
                    }
                    ForEach(Array(djQueueTracks.enumerated()), id: \.offset) { _, track in
                        ExternalQueueRow(track: track)
                            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                            .listRowBackground(Color.clear)
                            .listRowSeparatorTint(Color.primary.opacity(0.15))
                    }
                    if djQueueCurrent == nil && djQueueTracks.isEmpty {
                        Text("No queue visible yet.")
                            .foregroundStyle(Color.secondary)
                    }
                }
            }
            .listStyle(.plain)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .scrollContentBackground(.hidden)
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.04),
                                          .init(color: .black, location: 0.94), .init(color: .clear, location: 1)],
                                 startPoint: .top, endPoint: .bottom))
        }
        .task(id: dj.sdkDeviceId) { await loadDJQueue(dj) }
        .task(id: dj.trackId) { await loadDJQueue(dj) }
    }

    private func loadDJQueue(_ dj: SpotifyWebDJController) async {
        guard let deviceId = dj.sdkDeviceId else { return }
        do {
            let queue = try await model.spotifyAPI.queue(deviceId: deviceId)
            guard dj.isActive, dj.sdkDeviceId == deviceId else { return }
            djQueueCurrent = queue.currentlyPlaying
            djQueueTracks = queue.queue
            djQueueNote = nil
        } catch {
            if dj.isActive { djQueueNote = error.localizedDescription }
        }
    }

    private var localBody: some View {
        VStack(spacing: 12) {
            modeToggles
            // Above the list rather than a sticky section header: iOS draws those on a band
            // of their own, which showed as an outline over the songs scrolling under it.
            HStack {
                Text(player.upcoming.isEmpty ? "Nothing Up Next" : "Up Next")
                    .font(.scaled(.headline))
                    .foregroundStyle(Color.primary)
                Spacer()
                if let undo {
                    Button(undo.label) { perform(undo) }
                        .font(.scaled(.subheadline).weight(.semibold))
                        .foregroundStyle(Color.primary)
                        .transition(.opacity)
                } else if !player.upcoming.isEmpty {
                    Button("Clear") { clear() }
                        .font(.scaled(.subheadline))
                        .foregroundStyle(Color.secondary)
                        .transition(.opacity)
                }
            }
            .animation(.smooth(duration: 0.2), value: undo)
            List {
                Section {
                    if player.upcoming.isEmpty {
                        Text("Nothing playing next. Songs you play will appear here.")
                            .foregroundStyle(Color.secondary)
                    }
                    ForEach(player.upcoming) { item in
                        QueueRow(song: item.song)
                            .contentShape(.rect)
                            .onTapGesture { player.jump(to: item.id) }
                            // The cover lines up with the toggles and the heading above.
                            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                            .listRowBackground(Color.clear)
                            .listRowSeparatorTint(Color.primary.opacity(0.15))
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button("Remove", systemImage: "minus.circle", role: .destructive) { remove(item) }
                            }
                            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { moveToTop(item) }
                                    .tint(.indigo)
                            }
                            .contextMenu { menu(for: item) }
                            .accessibilityAction(named: "Remove from Queue") { remove(item) }
                            .accessibilityAction(named: "Play Next") { moveToTop(item) }
                    }
                    // Outside edit mode a row is picked up with a long press and dragged. Edit
                    // mode would show grab handles, but it also switches every swipe action off,
                    // which left songs impossible to remove.
                    .onMove { source, destination in player.moveUpcoming(fromOffsets: source, toOffset: destination) }
                }
            }
            .listStyle(.plain)
            // Shuffle reorders every row; a fresh list draws only the rows on screen,
            // where diffing would animate a move for each of hundreds of songs.
            .id(player.isShuffled)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .scrollContentBackground(.hidden)
            .sensoryFeedback(.impact(weight: .light), trigger: removals)
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.04),
                                         .init(color: .black, location: 0.94), .init(color: .clear, location: 1)],
                                 startPoint: .top, endPoint: .bottom))
        }

    }

    @ViewBuilder
    private func menu(for item: QueueItem) -> some View {
        Section {
            Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { moveToTop(item) }
            Button("Remove from Queue", systemImage: "minus.circle", role: .destructive) { remove(item) }
        }
        Section {
            let liked = library.isLiked(item.song)
            Button(liked ? "Remove from Liked" : "Like", systemImage: liked ? "heart.slash" : "heart") { library.toggleLike(item.song) }
            AddToPlaylistMenu(songs: [item.song])
            if let album = item.song.album {
                Button("Go to Album", systemImage: "square.stack") {
                    model.open(.album(AlbumSummary(id: album.id, title: album.title, artistLine: item.song.artistLine,
                                                   artists: item.song.artists, artwork: item.song.artwork)))
                }
            }
            GoToArtistItems(song: item.song) { model.open(.artist($0)) }
        }
    }

    private func remove(_ item: QueueItem) {
        guard let index = player.upcoming.firstIndex(where: { $0.id == item.id }) else { return }
        withAnimation { player.remove(item.id) }
        undo = .removed(item.song, at: index)
        removals += 1
    }

    private func moveToTop(_ item: QueueItem) {
        guard let index = player.upcoming.firstIndex(where: { $0.id == item.id }), index > 0 else { return }
        withAnimation { player.moveUpcoming(fromOffsets: [index], toOffset: 0) }
    }

    private func clear() {
        undo = .cleared(player.upcoming.map(\.song))
        withAnimation { player.clearUpcoming() }
    }

    private func perform(_ undo: Undo) {
        self.undo = nil
        withAnimation {
            switch undo {
            case .cleared(let songs):
                // Autoplay may have filled the queue again since; what was cleared comes back in its place.
                player.clearUpcoming()
                player.addToQueue(songs)
            case .removed(let song, let index):
                // Back where it was: inserted first, then moved down; a move to offset n lands it at n - 1.
                player.playNext([song])
                if index > 0 { player.moveUpcoming(fromOffsets: [0], toOffset: min(index, player.upcoming.count - 1) + 1) }
            }
        }
    }

    private var modeToggles: some View {
        HStack(spacing: 8) {
            toggle("Shuffle", systemImage: "shuffle", isOn: player.isShuffled) {
                player.setShuffle(!player.isShuffled)
            }
            toggle(player.repeatMode == .one ? "Repeat One" : "Repeat",
                   systemImage: player.repeatMode == .one ? "repeat.1" : "repeat",
                   isOn: player.repeatMode != .off) {
                player.cycleRepeat()
            }
            toggle("Autoplay", systemImage: "infinity", isOn: player.autoplay) {
                player.autoplay.toggle()
            }
            toggle("AutoMix", systemImage: "waveform", isOn: player.autoMix) {
                player.autoMix.toggle()
            }
        }
    }

    private func toggle(_ title: String, systemImage: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
                .font(.scaled(.body).weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(PlayerToggleStyle(isOn: isOn, offFill: 0.12))
        .sensoryFeedback(.selection, trigger: isOn)
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? "On" : "Off")
    }
}

/// Fila externa: sin dependencias de entorno (tambien la dibuja el preview de Mac).
private struct ExternalQueueRow: View {
    let track: SpotifyTrack

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(artwork: track.artwork, size: 44, cornerRadius: 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).font(.scaled(.subheadline).weight(.medium)).lineLimit(1)
                Text(track.artistLine).font(.scaled(.caption)).foregroundStyle(Color.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(Color.primary)
    }
}

private struct QueueRow: View {
    let song: Song

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(artwork: song.artwork, size: 44, cornerRadius: 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(song.title).font(.scaled(.subheadline).weight(.medium)).lineLimit(1)
                Text(song.artistLine).font(.scaled(.caption)).foregroundStyle(Color.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(Color.primary)
    }
}
