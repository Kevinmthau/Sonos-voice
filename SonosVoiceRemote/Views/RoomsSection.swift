import SonosLAN
import SwiftUI

/// The presets and the rooms. Checked rooms play together.
struct RoomsSection: View {
    @Environment(Remote.self) private var remote
    @State private var naming = false
    @State private var renaming: Preset?
    @State private var name = ""
    /// The address as far as it is typed. It counts only once the listener submits it.
    @State private var address: String?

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
                    addressEntry(action: "Try Again")
                case .ready:
                    Text("Sonos reported no rooms.").foregroundStyle(.secondary)
                }
            } else {
                if case .unreachable(let reason) = remote.phase {
                    Label("Your speakers are not answering. \(reason)", systemImage: "wifi.exclamationmark")
                        .font(.subheadline).foregroundStyle(.secondary)
                    addressEntry(action: "Try Again")
                }
                presets
                // A long list of rooms pushes the music off the screen, so it opens showing the checked rooms.
                let collapsible = remote.rooms.count > 5 && !remote.selection.isEmpty && remote.selection.count < remote.rooms.count
                ForEach(collapsible && !remote.showsAllRooms ? remote.selectedRooms : remote.rooms) { room in
                    RoomRow(room: room)
                }
                if collapsible {
                    Button(remote.showsAllRooms ? "Show Checked Rooms Only" : "Show All \(remote.rooms.count) Rooms",
                           systemImage: remote.showsAllRooms ? "chevron.up" : "chevron.down") {
                        withAnimation { remote.showsAllRooms.toggle() }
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
            // While the speakers answer, the app looks for no others. This is the way to another system, and to an address to
            // correct or clear.
            if remote.phase == .ready, remote.hasOtherSystem || !remote.speakerAddress.isEmpty {
                DisclosureGroup(remote.hasOtherSystem ? "Use Another Sonos System" : "Speaker Address") {
                    Text("Enter the IP address of a speaker of the system to control. The Sonos app lists it under Settings → System → About My System.")
                        .font(.footnote).foregroundStyle(.secondary)
                    addressEntry(action: "Use This Address")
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
            if empty { remote.showsAllRooms = true }
        }
        // An address left half typed is not what to try when the speakers stop answering another time.
        .onChange(of: remote.phase) { _, phase in
            if phase == .ready { address = nil }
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
    @ViewBuilder private func addressEntry(action: String) -> some View {
        TextField("Speaker IP address (optional)", text: Binding(get: { address ?? remote.speakerAddress }, set: { address = $0 }))
            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.numbersAndPunctuation)
            .submitLabel(.go).onSubmit(useAddress)
        Button(action: useAddress) {
            HStack {
                Text(action)
                Spacer()
                if remote.isTryingAgain { ProgressView() }
            }
        }
        // With speakers that answer and no address to use or to clear, there is nothing to try.
        .disabled(remote.phase == .ready && remote.speakerAddress.isEmpty && (address ?? "").isEmpty)
    }

    private func useAddress() {
        let entered = address ?? remote.speakerAddress
        address = nil
        Task { await remote.retry(at: entered) }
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
                        if hadNone, !remote.selection.isEmpty { remote.showsAllRooms = false }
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
                VolumeSlider(label: "\(room.name) volume", level: remote.volumes[room.id],
                             step: room.name == "Dining Room" ? { remote.stepVolume(by: $0, for: room.id) } : nil) {
                    remote.setVolume($0, for: room.id)
                }
                .padding(.leading, 34)
            }
        }
    }
}

struct VolumeSlider: View {
    let label: String
    let level: Int?
    /// Moves the volume by a little. With it, there is a − and a + beside the slider, for steps too small to drag.
    var step: ((Int) -> Void)?
    var began: () -> Void = {}
    let change: (Int) -> Void

    var body: some View {
        HStack(spacing: 10) {
            if let step { button(-1, step) } else { Image(systemName: "speaker.fill").font(.caption).foregroundStyle(.secondary) }
            Slider(value: Binding(get: { Double(level ?? 0) }, set: { change(Int($0.rounded())) }), in: 0...100, step: 1) { editing in
                if editing { began() }
            }
            .accessibilityLabel(label)
            if let step { button(1, step) }
            Text(level.map(String.init) ?? "–")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 26, alignment: .trailing)
        }
        .disabled(level == nil)
    }

    /// Moves the volume by one with a tap, and on and on while it is held.
    private func button(_ change: Int, _ step: @escaping (Int) -> Void) -> some View {
        Button { step(change) } label: {
            Image(systemName: change < 0 ? "minus" : "plus")
                .font(.body.weight(.medium)).frame(width: 32, height: 40).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).buttonRepeatBehavior(.enabled)
        .disabled(level == (change < 0 ? 0 : 100))
        .accessibilityLabel(change < 0 ? "Turn Down \(label)" : "Turn Up \(label)")
    }
}
