import SonosLAN
import SwiftUI

enum RemoteTab: Hashable { case music, rooms, playing, voice }

struct LocalPlaybackView: View {
    @Environment(LocalSystem.self) private var local
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var voice: VoiceRemoteViewModel
    @State private var tab = RemoteTab.music

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack { MusicLibraryView() }
                .safeAreaInset(edge: .bottom, spacing: 0) { miniPlayer }
                .tabItem { Label("Music", systemImage: "music.note.list") }.tag(RemoteTab.music)
            NavigationStack { RoomsView() }
                .safeAreaInset(edge: .bottom, spacing: 0) { miniPlayer }
                .tabItem { Label("Rooms", systemImage: "hifispeaker.2") }.tag(RemoteTab.rooms)
            NavigationStack { NowPlayingView() }
                .tabItem { Label("Now Playing", systemImage: "play.circle") }.tag(RemoteTab.playing)
            VoiceRemoteView(viewModel: voice)
                .safeAreaInset(edge: .bottom, spacing: 0) { miniPlayer }
                .tabItem { Label("Voice", systemImage: "waveform") }.tag(RemoteTab.voice)
        }
        .onChange(of: tab) { _, current in
            if current != .voice { voice.cancelRecording() }
        }
        .onChange(of: local.busy) { _, busy in
            if !busy { voice.reconcileCloudRoomOnLAN() }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in voice.scenePhaseChanged(phase) }
        .task(id: scenePhase) { if scenePhase == .active { await local.followNetwork() } }
        .task(id: scenePhase == .active && local.online ? local.playbackMonitorID : nil) {
            if scenePhase == .active, local.online, !local.playbackMonitorID.isEmpty { await local.monitor() }
        }
        .onChange(of: local.online ? local.groups : []) { _, _ in Task { await voice.refreshRooms() } }
        .alert(item: Binding(get: {
            if let request = local.confirmation { return PlaybackAlert.confirm(request) }
            return local.notice.map(PlaybackAlert.notice)
        }, set: { value in
            guard value == nil else { return }
            if local.confirmation != nil { local.confirmation = nil } else { local.notice = nil }
        })) { alert in
            switch alert {
            case .confirm(let request):
                return Alert(title: Text("\(request.button) in \(request.group.roomNames.joined(separator: ", "))?"),
                             message: Text(request.message),
                             primaryButton: .default(Text(request.button)) { Task { await local.execute(request) } },
                             secondaryButton: .cancel())
            case .notice(let message): return Alert(title: Text("Sonos"), message: Text(message), dismissButton: .default(Text("OK")))
            }
        }
    }

    @ViewBuilder private var miniPlayer: some View {
        if let group = local.selected {
            HStack(spacing: 12) {
                Button { tab = .playing } label: {
                    HStack(spacing: 10) {
                        ArtworkTile(url: local.artwork, icon: "hifispeaker").frame(width: 38, height: 38)
                        VStack(alignment: .leading) {
                            Text(local.title ?? "Now Playing").font(.subheadline.weight(.semibold)).lineLimit(1)
                            Text(local.selectedMember?.name ?? group.name).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityHint("Opens Now Playing")
                let playing = local.transport?.state == "PLAYING"
                Button { Task { await local.send(playing ? .pause : .play) } } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 44, height: 44)
                }.buttonStyle(.plain).accessibilityLabel(playing ? "Pause" : "Resume").disabled(!local.canTogglePlayback(in: local.selectedID))
            }
            .padding(.horizontal)
            .frame(height: 52)
            .background(.regularMaterial)
        }
    }
}

private enum PlaybackAlert: Identifiable {
    case confirm(TrialRequest)
    case notice(String)
    var id: String {
        switch self {
        case .confirm(let request): return request.id
        case .notice(let text): return text
        }
    }
}

struct RoomMenu: View {
    @Environment(LocalSystem.self) private var local
    var showsPlayIn = false
    var body: some View {
        Menu {
            ForEach(local.groups) { group in
                ForEach(group.members.filter { !$0.invisible }) { room in
                    Button { local.selectRoom(room.id) } label: {
                        if room.id == local.selectedMemberID { Label(room.name, systemImage: "checkmark") } else { Text(room.name) }
                    }
                }
            }
            Button("Find rooms") { Task { await local.discover(force: true) } }
        } label: {
            HStack(spacing: 5) {
                if showsPlayIn { Text("Play in").foregroundStyle(.primary); Spacer() }
                Image(systemName: "hifispeaker.2")
                Text(local.selectedMember?.name ?? "Choose room").lineLimit(1)
                if showsPlayIn { Image(systemName: "chevron.up.chevron.down").imageScale(.small) }
            }.contentShape(Rectangle())
        }
        .disabled(local.busy)
    }
}

struct NowPlayingView: View {
    @Environment(LocalSystem.self) private var local
    @State private var editingProgress: Double?
    var body: some View {
        // The artwork takes the space the controls leave. Those controls keep a constant height,
        // so a speaker update cannot resize the art and shift the screen.
        VStack(spacing: 14) {
            ArtworkTile(url: local.artwork, icon: "hifispeaker")
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: 390, maxHeight: .infinity)
                .frame(minHeight: 96)
                .layoutPriority(-1)
            VStack(alignment: .leading, spacing: 4) {
                ReservedLines(font: .title2.bold(), lines: 2) {
                    Text(local.title ?? "Nothing playing").font(.title2.bold()).lineLimit(2).minimumScaleFactor(0.8)
                }
                ReservedLines(font: .headline, lines: 1) {
                    Text(local.artist ?? "").font(.headline).foregroundStyle(.secondary).lineLimit(1)
                }
                QualitySlot(quality: local.trackQuality).padding(.top, 2)
            }.frame(maxWidth: .infinity, alignment: .leading)
            scrubber
            HStack {
                Spacer(); transportButton(.previous, "backward.end.fill", "Previous track"); Spacer()
                let playing = local.transport?.state == "PLAYING"
                transportButton(playing ? .pause : .play, playing ? "pause.fill" : "play.fill", playing ? "Pause" : "Play")
                Spacer(); transportButton(.next, "forward.end.fill", "Next track"); Spacer()
            }.font(.title)
            groupVolumeRow
            queueRow
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
        .overlay(alignment: .bottom) { playbackStatus }
        .navigationTitle("Now Playing")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { RoomMenu() } }
    }

    private var scrubber: some View {
        let duration = local.trackDuration ?? 0
        let range = duration > 0 ? 0...Double(duration) : 0...1
        return TimelineView(.periodic(from: .now, by: 1)) { tick in
            let value = editingProgress ?? (duration > 0 ? local.playheadPosition(at: tick.date) : 0)
            VStack(spacing: 0) {
                Slider(value: Binding(get: { value }, set: { editingProgress = $0 }), in: range) { editing in
                    guard duration > 0, !editing, let target = editingProgress else { return }
                    editingProgress = nil
                    Task { await local.seek(Int(target)) }
                }
                .accessibilityLabel("Track position")
                .disabled(local.busy || !local.online || duration == 0)
                HStack {
                    Text(clock(Int(value))); Spacer(); Text(clock(duration))
                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .transaction { $0.animation = nil }
        }
    }

    private var groupVolumeRow: some View {
        let level = local.groupVolume
        return VolumeControl(label: "Group volume", level: level ?? 0) { value in Task { await local.volume(value) } }
            .disabled(level == nil || !local.online)
            .opacity(level == nil ? 0 : 1)
            .accessibilityHidden(level == nil)
    }

    private var queueRow: some View {
        let snapshot = local.snapshot
        return HStack(spacing: 10) {
            if let snapshot {
                NavigationLink { QueueView() } label: {
                    Label("Queue · \(snapshot.listing.items.count) tracks", systemImage: "list.bullet").lineLimit(1).frame(maxWidth: .infinity)
                }.buttonStyle(.bordered)
            } else {
                Button {} label: {
                    Label("Queue", systemImage: "list.bullet").lineLimit(1).frame(maxWidth: .infinity)
                }.buttonStyle(.bordered).disabled(true)
            }
            Menu {
                if let reason = snapshot?.reverseUnavailable { Text(reason) }
                Button { Task { await local.prepare { .reverse($0) } } } label: {
                    Label("Reverse queue and play", systemImage: "arrow.up.arrow.down")
                }.disabled(snapshot?.reverseUnavailable != nil || local.busy || snapshot == nil)
                if !local.recoveries.isEmpty {
                    Section("Restore a queue") {
                        ForEach(local.recoveries) { trial in
                            Button("\(trial.group.name) · \(trial.date.formatted(date: .abbreviated, time: .shortened))") {
                                local.confirmation = .restore(trial)
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis").frame(minWidth: 24, minHeight: 20)
            }
            .buttonStyle(.bordered)
            .disabled(snapshot == nil)
            .accessibilityLabel("More queue actions")
        }
    }

    @ViewBuilder private var playbackStatus: some View {
        if let progress = local.playlistProgress {
            PlaylistLoadStatus(progress: progress)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.regularMaterial)
        } else if let pending = local.pendingPlaylist {
            Text("\(pending.next.added) of \(pending.next.total) songs from \(pending.title) are queued in \(pending.group.name). Keep the app open while the rest are added.")
                .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.regularMaterial)
        }
    }

    private func transportButton(_ command: TransportCommand, _ icon: String, _ label: String) -> some View {
        Button { Task { await local.send(command) } } label: { Image(systemName: icon).frame(minWidth: 44, minHeight: 44) }
            .accessibilityLabel(label)
            .disabled(command == .play || command == .pause ? !local.canTogglePlayback(in: local.selectedID) : !local.online || local.busy)
    }
    private func clock(_ n: Int) -> String { String(format: "%d:%02d", n / 60, n % 60) }
}

struct PlaylistLoadStatus: View {
    @Environment(LocalSystem.self) private var local
    let progress: PlaylistLoadProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: Double(progress.added), total: Double(progress.total)) {
                Text("Adding \(progress.title) to \(progress.group.name)")
            }
            Text("\(progress.added) / \(progress.total) tracks").font(.caption.monospacedDigit())
            if progress.group.coordinator.id != local.selectedID {
                let room = progress.group.coordinator.id
                let playing = local.states[room]?.state == "PLAYING"
                Button(playing ? "Pause in \(progress.group.name)" : "Resume in \(progress.group.name)") {
                    Task {
                        do { try await local.control(playing ? .pause : .play, in: progress.group) }
                        catch { local.notice = error.localizedDescription }
                    }
                }.disabled(!local.canTogglePlayback(in: room))
            }
        }
    }
}

private struct QueueView: View {
    @Environment(LocalSystem.self) private var local
    @State private var editMode = EditMode.inactive
    var body: some View {
        ScrollViewReader { scroller in
        List {
            if let s = local.snapshot {
                let current = currentTrack(in: s)
                ForEach(Array(s.listing.items.enumerated()), id: \.offset) { offset, item in
                    Button { Task { await local.playTrack(offset + 1, from: s) } } label: {
                        HStack {
                            Text("\(offset + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            MusicLabel(title: item.title, subtitle: item.artist, art: artURL(item.artwork, room: s.group), icon: "music.note",
                                       playing: current == offset + 1)
                        }
                    }.buttonStyle(.plain).disabled(local.busy || !s.hasSelectedQueue)
                    .contextMenu {
                        if s.queueEditUnavailable == nil {
                            Button(role: .destructive) { Task { await local.removeTrack(offset + 1, from: s) } } label: {
                                Label("Remove from Queue", systemImage: "trash")
                            }.disabled(local.busy)
                        }
                    }
                }.onDelete { offsets in
                    guard let offset = offsets.first else { return }
                    Task { await local.removeTrack(offset + 1, from: s) }
                }
                .onMove { from, to in
                    var positions = Array(s.listing.items.indices)
                    positions.move(fromOffsets: from, toOffset: to)
                    editMode = .inactive
                    Task {
                        await local.prepare { fresh in
                            guard fresh.group == s.group, fresh.listing.updateID == s.listing.updateID,
                                  fresh.listing.items == s.listing.items else {
                                throw ProbeError("The displayed queue changed. Check the order and try again.")
                            }
                            return .rearrange(fresh, positions)
                        }
                    }
                }.moveDisabled(s.queueEditUnavailable != nil || local.busy)
                .deleteDisabled(s.queueEditUnavailable != nil || local.busy)
            }
        }
        .onAppear {
            if let s = local.snapshot, let track = currentTrack(in: s) { scroller.scrollTo(track - 1, anchor: .center) }
        }
        }.navigationTitle("Queue")
            .toolbar { EditButton() }.environment(\.editMode, $editMode)
    }

    /// The 1-based queue position the room is playing, when it is playing from this queue.
    private func currentTrack(in snapshot: QueueSnapshot) -> Int? {
        guard snapshot.hasSelectedQueue, let live = local.transport, live.source == snapshot.transport.source,
              live.track >= 1, live.track <= snapshot.listing.items.count else { return nil }
        return live.track
    }
}

struct VolumeControl: View {
    let label: String
    let level: Int
    let set: (Int) -> Void
    @State private var editing: Double?
    var body: some View {
        HStack {
            Image(systemName: "speaker.wave.2").foregroundStyle(.secondary).accessibilityHidden(true)
            Slider(value: Binding(get: { editing ?? Double(level) }, set: { editing = $0 }), in: 0...100, step: 1) { active in
                if !active, let chosen = editing { editing = nil; set(Int(chosen)) }
            }.accessibilityLabel(label)
            Text("\(Int(editing ?? Double(level)))").font(.caption.monospacedDigit()).frame(minWidth: 22)
        }
    }
}
