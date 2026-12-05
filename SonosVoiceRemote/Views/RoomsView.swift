import SonosLAN
import SwiftUI

struct RoomsView: View {
    @Environment(LocalSystem.self) private var local
    @State private var editGroup: RoomGroup?
    @State private var preset: RoomPreset?
    var body: some View {
        @Bindable var system = local
        List {
            ForEach(local.groups) { group in
                Section {
                    ForEach(group.members.filter { !$0.invisible }) { room in
                        VStack(alignment: .leading, spacing: 4) {
                            Button { Task { await local.select(group) } } label: {
                                HStack {
                                    Image(systemName: "hifispeaker").foregroundStyle(.tint)
                                    Text(room.name).font(.headline)
                                    Spacer()
                                    if local.selectedID == group.coordinator.id { Image(systemName: "checkmark").accessibilityLabel("Selected group") }
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            if let state = local.states[group.coordinator.id] {
                                Text([state.metadataTitle, state.state == "PLAYING" ? "Playing" : state.state.replacingOccurrences(of: "_", with: " ").capitalized].compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            if let volume = local.volumes[room.id] {
                                VolumeControl(label: "\(room.name) volume", level: volume) { value in Task { await local.volume(value, room: room) } }
                            }
                        }.padding(.vertical, 3)
                    }
                    Button("Group rooms") { editGroup = group }.disabled(!local.online || local.busy)
                } header: { Text(group.roomNames.count > 1 ? "\(group.name) group" : group.name) }
            }
            if !local.presets.isEmpty {
                Section("Saved configurations") {
                    ForEach(local.presets) { item in Button(item.name) { preset = item } }
                }
            }
            Section("Local network") {
                TextField("Optional speaker IP or .local host", text: $system.seed)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                Button("Find rooms") { Task { await local.discover(force: true) } }
                if local.loading { ProgressView() }
                if !local.online && !local.loading { Text("Speakers offline").foregroundStyle(.secondary) }
            }
        }.navigationTitle("Rooms").refreshable { await local.discover(force: true) }
        .task {
            while !Task.isCancelled {
                await local.refreshRooms()
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
            }
        }
        .sheet(item: $editGroup) { GroupEditor(group: $0) }
        .alert(item: $preset) { item in
            Alert(title: Text("Apply \(item.name)?"), message: Text("Playback will follow the saved group's coordinator."),
                  primaryButton: .default(Text("Apply")) {
                Task {
                    await local.run {
                        guard let group = local.groups.first(where: { $0.coordinator.id == item.coordinator }) else {
                            throw ProbeError("The saved coordinator is unavailable as a group leader.")
                        }
                        try await local.configureGroup(group, members: item.members)
                    }
                    await local.discover(force: true)
                }
            }, secondaryButton: .cancel())
        }
    }
}

private struct GroupEditor: View {
    @Environment(LocalSystem.self) private var local
    @Environment(\.dismiss) private var dismiss
    let group: RoomGroup
    @State private var selected: Set<String>
    @State private var name = ""
    @State private var applying = false
    @State private var message: String?
    init(group: RoomGroup) {
        self.group = group
        _selected = State(initialValue: Set(group.members.filter { !$0.invisible }.map(\.id)))
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("Play with \(group.name)") {
                    ForEach(local.groups.flatMap(\.members).filter { !$0.invisible }) { member in
                        Toggle(member.name, isOn: Binding(get: { selected.contains(member.id) }, set: { on in
                            if on { selected.insert(member.id) } else { selected.remove(member.id) }
                        })).disabled(member.id == group.coordinator.id)
                    }
                }
                Section("Save the current group") {
                    TextField("Configuration name", text: $name)
                    Button("Save configuration") { local.savePreset(name: name, group: group); dismiss() }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selected != Set(group.members.filter { !$0.invisible }.map(\.id)))
                }
                if let message { Text(message).foregroundStyle(.secondary) }
            }.navigationTitle("Group rooms").interactiveDismissDisabled(applying)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(applying) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        applying = true
                        Task {
                            do {
                                try await local.withChange { try await local.configureGroup(group, members: selected) }
                                dismiss()
                            }
                            catch { message = error.localizedDescription }
                            await local.discover(force: true)
                            applying = false
                        }
                    }.disabled(applying)
                }
            }
        }
    }
}
