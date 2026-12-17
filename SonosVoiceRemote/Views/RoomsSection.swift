import SonosLAN
import SwiftUI

/// The presets and the rooms. Checked rooms play together.
struct RoomsSection: View {
    @Environment(Remote.self) private var remote
    @State private var naming = false
    @State private var renaming: Preset?
    @State private var name = ""
    @State private var showingAll = false

    var body: some View {
        Section {
            if remote.rooms.isEmpty {
                switch remote.phase {
                case .searching:
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Looking for your speakers…").foregroundStyle(.secondary)
                    }
                case .unreachable(let reason):
                    Label(reason, systemImage: "wifi.exclamationmark")
                    addressEntry
                case .ready:
                    Text("Sonos reported no rooms.").foregroundStyle(.secondary)
                }
            } else {
                if case .unreachable = remote.phase {
                    Label("Your speakers are not answering. Check that this iPhone is on their Wi-Fi."
                        + (remote.speakerAddress.isEmpty ? "" : " To look for other speakers, clear the address."), systemImage: "wifi.exclamationmark")
                        .font(.subheadline).foregroundStyle(.secondary)
                    addressEntry
                }
                presets
                // A long list of rooms pushes the music off the screen, so it opens showing the checked rooms.
                let collapsible = remote.rooms.count > 5 && !remote.selection.isEmpty && remote.selection.count < remote.rooms.count
                ForEach(collapsible && !showingAll ? remote.selectedRooms : remote.rooms) { room in
                    RoomRow(room: room)
                }
                if collapsible {
                    Button(showingAll ? "Show Checked Rooms Only" : "Show All \(remote.rooms.count) Rooms",
                           systemImage: showingAll ? "chevron.up" : "chevron.down") {
                        withAnimation { showingAll.toggle() }
                    }
                }
                if remote.selection.count > 1 {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("All \(remote.selection.count) rooms").font(.subheadline.weight(.medium))
                        VolumeSlider(label: "Volume of all chosen rooms", level: remote.groupVolume, began: remote.beginGroupVolume) {
                            remote.setGroupVolume($0)
                        }
                    }
                }
            }
        } header: {
            HStack(spacing: 6) {
                Text("Rooms")
                if remote.roomsBusy { ProgressView().controlSize(.mini) }
                Spacer()
                if !remote.rooms.isEmpty, !remote.selection.isEmpty {
                    Button("Clear") { withAnimation { remote.clearRooms() } }
                        .font(.subheadline).textCase(nil)
                        .accessibilityLabel("Clear Rooms")
                }
            }
        } footer: {
            if !remote.rooms.isEmpty, remote.selection.isEmpty { Text("Choose the rooms to play in.") }
        }
        // With nothing checked there is nothing to collapse to, and the listener is about to choose rooms.
        .onChange(of: remote.selection.isEmpty, initial: true) { _, empty in
            if empty { showingAll = true }
        }
        .alert("New Preset", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Save Rooms") { remote.savePreset(named: name, keepingVolumes: false) }
            Button("Save Rooms and Volumes") { remote.savePreset(named: name, keepingVolumes: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saves the rooms that are checked now, so one tap chooses them again.")
        }
        .alert("Rename Preset", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { preset in
            TextField("Name", text: $name)
            Button("Save") { remote.rename(preset, to: name) }
            Button("Cancel", role: .cancel) {}
        }
    }

    /// For a network that keeps the speakers from being found, or has given them other addresses.
    @ViewBuilder private var addressEntry: some View {
        @Bindable var remote = remote
        TextField("Speaker IP address (optional)", text: $remote.speakerAddress)
            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.numbersAndPunctuation)
        Button("Try Again") { Task { await remote.retry() } }
    }

    private var presets: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(remote.presets) { preset in
                    let active = remote.activePreset == preset.id
                    Button {
                        let hadNone = remote.selection.isEmpty
                        remote.apply(preset)
                        // The list opened to choose rooms from, and the preset has chosen them.
                        if hadNone, !remote.selection.isEmpty { showingAll = false }
                    } label: {
                        Text(preset.name)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(active ? AnyShapeStyle(.tint) : AnyShapeStyle(.fill.tertiary), in: Capsule())
                            .foregroundStyle(active ? .white : .primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .contextMenu {
                        Section(remote.roomNames(in: preset)) {
                            Button("Rename", systemImage: "pencil") {
                                name = preset.name
                                renaming = preset
                            }
                            Button("Delete", systemImage: "trash", role: .destructive) { remote.delete(preset) }
                        }
                    }
                }
                Button {
                    name = ""
                    naming = true
                } label: {
                    Label(remote.presets.isEmpty ? "Save as Preset" : "Save", systemImage: "plus")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .overlay(Capsule().strokeBorder(.tint.opacity(0.5)))
                        .foregroundStyle(.tint)
                }
                .buttonStyle(.plain)
                .disabled(remote.selection.isEmpty)
                .opacity(remote.selection.isEmpty ? 0.4 : 1)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
        .listRowInsets(EdgeInsets())
    }
}

private struct RoomRow: View {
    @Environment(Remote.self) private var remote
    let room: RoomMember

    var body: some View {
        let chosen = remote.selection.contains(room.id)
        VStack(spacing: 4) {
            Button { remote.toggle(room) } label: {
                HStack(spacing: 12) {
                    Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(chosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                    Text(room.name)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(chosen ? .isSelected : [])
            if chosen {
                VolumeSlider(label: "\(room.name) volume", level: remote.volumes[room.id]) { remote.setVolume($0, for: room.id) }
                    .padding(.leading, 34)
            }
        }
    }
}

struct VolumeSlider: View {
    let label: String
    let level: Int?
    var began: () -> Void = {}
    let change: (Int) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "speaker.fill").font(.caption).foregroundStyle(.secondary)
            Slider(value: Binding(get: { Double(level ?? 0) }, set: { change(Int($0.rounded())) }), in: 0...100, step: 1) { editing in
                if editing { began() }
            }
            .accessibilityLabel(label)
            Text(level.map(String.init) ?? "–")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 26, alignment: .trailing)
        }
        .disabled(level == nil)
    }
}
