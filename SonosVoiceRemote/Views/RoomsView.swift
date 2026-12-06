import SonosLAN
import SwiftUI

struct RoomsView: View {
    @Environment(LocalSystem.self) private var local
    @State private var editGroup: RoomGroup?
    @State private var preset: GroupConfiguration?
    var body: some View {
        @Bindable var system = local
        List {
            ForEach(local.groups) { group in
                Section {
                    ForEach(group.members.filter { !$0.invisible }) { room in
                        VStack(alignment: .leading, spacing: 4) {
                            Button { local.selectRoom(room.id) } label: {
                                HStack {
                                    Image(systemName: "hifispeaker").foregroundStyle(.tint)
                                    Text(room.name).font(.headline)
                                    Spacer()
                                    if local.selectedMemberID == room.id { Image(systemName: "checkmark").accessibilityLabel("Selected room") }
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            Text(roomStatus(local.states[group.coordinator.id]))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .opacity(local.states[group.coordinator.id] == nil ? 0 : 1)
                                .accessibilityHidden(local.states[group.coordinator.id] == nil)
                            let volume = local.volumes[room.id]
                            VolumeControl(label: "\(room.name) volume", level: volume ?? 0) { value in Task { await local.volume(value, room: room) } }
                                .disabled(volume == nil)
                                .opacity(volume == nil ? 0 : 1)
                                .accessibilityHidden(volume == nil)
                        }.padding(.vertical, 3)
                    }
                    Button("Group rooms") { editGroup = group }.disabled(!local.online || local.busy)
                } header: { Text(group.roomNames.count > 1 ? "\(group.name) group" : group.name) }
            }
            if !local.presets.isEmpty {
                Section("Saved configurations") {
                    ForEach(local.presets) { item in
                        Button(item.name) {
                            do { preset = try GroupConfiguration(groups: local.groups, coordinator: item.coordinator, members: item.members) }
                            catch { local.notice = error.localizedDescription }
                        }.disabled(!local.online || local.busy)
                    }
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
        .alert(item: $preset) { plan in
            let rooms = plan.memberNames.joined(separator: ", ")
            let affected = plan.affected.flatMap(\.roomNames).sorted().joined(separator: ", ")
            return Alert(title: Text("Apply saved group?"),
                         message: Text("Group \(rooms) with \(plan.leader.name) as coordinator. Affected rooms: \(affected)."),
                         primaryButton: .default(Text("Apply")) { Task { await local.applyPreset(plan) } },
                         secondaryButton: .cancel())
        }
    }

    private func roomStatus(_ state: TransportState?) -> String {
        guard let state else { return " " }
        let activity = state.state == "PLAYING" ? "Playing" : state.state.replacingOccurrences(of: "_", with: " ").capitalized
        return [state.metadataTitle, activity].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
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
                    ForEach(local.household(of: group).flatMap(\.members).filter { !$0.invisible }) { member in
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
