import Foundation

public enum TransportCommand: String, Sendable { case play = "Play", pause = "Pause", next = "Next", previous = "Previous" }

extension Speaker {
    /// Sends a transport command to the group this speaker coordinates.
    public func control(_ command: TransportCommand) async throws {
        _ = try await av(command.rawValue, command == .play ? [("Speed", "1")] : [])
    }

    /// This room's own volume, 0 to 100.
    public func volume() async throws -> Int {
        try await soap("RenderingControl", "GetVolume", [("InstanceID", "0"), ("Channel", "Master")]).number("CurrentVolume")
    }

    public func setVolume(_ value: Int) async throws {
        guard (0...100).contains(value) else { throw SonosError("Volume must be between 0 and 100.") }
        _ = try await soap("RenderingControl", "SetVolume", [("InstanceID", "0"), ("Channel", "Master"), ("DesiredVolume", String(value))])
    }

    /// The volume of the whole group this speaker coordinates.
    public func groupVolume() async throws -> Int {
        try await soap("GroupRenderingControl", "GetGroupVolume", [("InstanceID", "0")]).number("CurrentVolume")
    }

    /// Records each room's share of the group volume. Call it once before a run of `setGroupVolume` calls,
    /// so the rooms keep their balance while the group volume moves.
    public func snapshotGroupVolume() async throws {
        _ = try await soap("GroupRenderingControl", "SnapshotGroupVolume", [("InstanceID", "0")])
    }

    public func setGroupVolume(_ value: Int) async throws {
        guard (0...100).contains(value) else { throw SonosError("Volume must be between 0 and 100.") }
        _ = try await soap("GroupRenderingControl", "SetGroupVolume", [("InstanceID", "0"), ("DesiredVolume", String(value))])
    }

    /// Whether the group this speaker coordinates is playing.
    func isPlaying() async -> Bool {
        (try? await av("GetTransportInfo").value("CurrentTransportState")) == "PLAYING"
    }
}

extension Speaker {
    /// Joins this room to the group led by `coordinator`. It then plays whatever that group plays.
    public func join(coordinator: RoomMember) async throws {
        let household = try await groups()
        guard let target = household.first(where: { $0.coordinator.id == coordinator.id }),
              household.contains(where: { $0.rooms.contains { $0.id == id } }) else {
            throw SonosError("Both rooms must be available in the same household.")
        }
        if target.members.contains(where: { $0.id == id }) { return }
        _ = try await av("SetAVTransportURI", [("CurrentURI", "x-rincon:\(coordinator.id)"), ("CurrentURIMetaData", "")])
        try await waitForGroup { $0.coordinator.id == coordinator.id && $0.members.contains { $0.id == self.id } }
    }

    /// Takes this room out of its group. The room goes quiet. If it led the group, Sonos hands the music
    /// to one of the rooms that stay.
    public func leaveGroup() async throws {
        guard let current = try await groups().first(where: { $0.rooms.contains { $0.id == id } }) else {
            throw SonosError("The room is unavailable.")
        }
        if current.coordinator.id == id && current.rooms.count == 1 { return }
        _ = try await av("BecomeCoordinatorOfStandaloneGroup")
        try await waitForGroup { $0.coordinator.id == self.id && $0.rooms.count == 1 }
    }

    private func waitForGroup(_ matches: (RoomGroup) -> Bool) async throws {
        for attempt in 0..<10 {
            if try await groups().contains(where: matches) { return }
            if attempt < 9 { try await Task.sleep(for: .milliseconds(250)) }
        }
        throw SonosError("Sonos has not confirmed the new group. Try again.")
    }

    private func member(_ room: RoomMember) async throws -> Speaker {
        if room.id == id { return self }
        let speaker = try await Speaker.connect(room.location, session: session)
        guard speaker.id == room.id else { throw SonosError("\(room.name) changed address. Try again.") }
        return speaker
    }

    /// Makes `rooms` one group and returns it. Any speaker in the household can be asked.
    ///
    /// `previous` is a room of the group the listener was controlling. When that group shares a room with
    /// `rooms`, it keeps its music: the rooms no longer wanted leave it and go quiet, and the new rooms join.
    /// Otherwise the wanted rooms are separated from any other rooms they were grouped with, and those other
    /// rooms keep playing.
    public func gather(_ rooms: Set<String>, keeping previous: String? = nil) async throws -> RoomGroup {
        var household = try await groups()
        func group(of room: String) -> RoomGroup? { household.first { $0.members.contains { $0.id == room } } }
        func isWanted(_ room: RoomMember) -> Bool { room.invisible || rooms.contains(room.id) }
        let wanted = household.flatMap(\.rooms).filter { rooms.contains($0.id) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        guard !wanted.isEmpty, wanted.count == rooms.count else {
            throw SonosError("Some of those rooms are not available right now.")
        }

        var leader: RoomMember?
        if let previous, let kept = group(of: previous), let staying = kept.rooms.first(where: { rooms.contains($0.id) }) {
            for room in kept.rooms where !rooms.contains(room.id) { try await member(room).leaveGroup() }
            household = try await groups()
            if let coordinator = group(of: staying.id)?.coordinator, rooms.contains(coordinator.id) { leader = coordinator }
        }
        if leader == nil {
            // A room that already leads only wanted rooms can stay as it is. Prefer one that is playing.
            let leading = wanted.filter { room in
                group(of: room.id).map { $0.coordinator.id == room.id && $0.members.allSatisfy(isWanted) } == true
            }
            leader = leading.first
            if leading.count > 1 {
                for room in leading {
                    guard try await member(room).isPlaying() else { continue }
                    leader = room
                    break
                }
            }
        }
        if leader == nil {
            // Every wanted room is grouped with a room that is not wanted. Take one out to lead.
            try await member(wanted[0]).leaveGroup()
            leader = wanted[0]
        }
        guard let leader else { throw SonosError("Sonos could not choose a room to lead the group.") }

        for room in wanted where room.id != leader.id {
            household = try await groups()
            guard let current = group(of: room.id) else { throw SonosError("\(room.name) is not available right now.") }
            if current.coordinator.id == leader.id { continue }
            let speaker = try await member(room)
            // A room that leads other rooms hands them its music before it moves.
            if current.coordinator.id == room.id, current.rooms.count > 1 { try await speaker.leaveGroup() }
            try await speaker.join(coordinator: leader)
        }

        household = try await groups()
        guard let result = household.first(where: { $0.coordinator.id == leader.id }), Set(result.rooms.map(\.id)) == rooms else {
            throw SonosError("Sonos did not finish grouping those rooms. Try again.")
        }
        return result
    }
}
