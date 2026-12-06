import Foundation

public enum TransportCommand: String, Sendable { case play = "Play", pause = "Pause", next = "Next", previous = "Previous" }

extension Speaker {
    public func control(_ command: TransportCommand, group: RoomGroup) async throws {
        _ = try await currentGroup(group)
        _ = try await av(command.rawValue, command == .play ? [("Speed", "1")] : [])
    }

    public func seek(seconds: Int, group: RoomGroup) async throws {
        _ = try await currentGroup(group)
        guard seconds >= 0 else { throw ProbeError("The playback position is invalid.") }
        _ = try await av("Seek", [("Unit", "REL_TIME"), ("Target", String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60))])
    }

    public func changeVolume(_ value: Int, group: RoomGroup? = nil) async throws {
        guard (0...100).contains(value) else { throw ProbeError("Volume must be between 0 and 100.") }
        if let group {
            _ = try await currentGroup(group)
            _ = try await soap("GroupRenderingControl", "SetGroupVolume", [("InstanceID", "0"), ("DesiredVolume", String(value))])
        } else {
            _ = try await soap("RenderingControl", "SetVolume", [("InstanceID", "0"), ("Channel", "Master"), ("DesiredVolume", String(value))])
        }
    }

    public func join(coordinator: RoomMember) async throws {
        let household = try await groups()
        guard let target = household.first(where: { $0.coordinator.id == coordinator.id }),
              household.contains(where: { $0.members.contains(where: { $0.id == id && !$0.invisible }) }) else {
            throw ProbeError("Both rooms must be available in the same household.")
        }
        if target.members.contains(where: { $0.id == id }) { return }
        _ = try await av("SetAVTransportURI", [("CurrentURI", "x-rincon:\(coordinator.id)"), ("CurrentURIMetaData", "")])
        try await waitForGroup { $0.coordinator.id == coordinator.id && $0.members.contains(where: { $0.id == self.id }) }
    }

    public func leaveGroup() async throws {
        guard let current = try await groups().first(where: { $0.members.contains(where: { $0.id == id && !$0.invisible }) }) else {
            throw ProbeError("The room is unavailable.")
        }
        if current.coordinator.id == id && current.roomNames.count == 1 { return }
        _ = try await av("BecomeCoordinatorOfStandaloneGroup")
        try await waitForGroup { $0.coordinator.id == self.id && $0.roomNames.count == 1 }
    }

    private func waitForGroup(_ matches: (RoomGroup) -> Bool) async throws {
        for attempt in 0..<10 {
            if try await groups().contains(where: matches) { return }
            if attempt < 9 { try await Task.sleep(for: .milliseconds(250)) }
        }
        throw ProbeError("Sonos has not confirmed the new group. Refresh the rooms to see the current configuration.")
    }
}

extension TransportState {
    public var metadataTitle: String? { try? Element.parse(trackMetadata).descendants("title").first?.text }
    public var metadataArtist: String? { try? Element.parse(trackMetadata).descendants("creator").first?.text }
    public var metadataArtwork: String? { try? Element.parse(trackMetadata).descendants("albumArtURI").first?.text }
}

extension Speaker {
    public func playTrack(_ index: Int, from snapshot: QueueSnapshot) async throws {
        _ = try await currentGroup(snapshot.group)
        guard snapshot.hasSelectedQueue, (1...max(1, snapshot.listing.items.count)).contains(index),
              index <= snapshot.listing.items.count, try await queueRevision() == snapshot.listing.updateID,
              try await av("GetMediaInfo").value("CurrentURI") == snapshot.transport.source else {
            throw ProbeError("The queue changed. Refresh it before choosing a track.")
        }
        _ = try await av("Seek", [("Unit", "TRACK_NR"), ("Target", String(index))])
        _ = try await av("Play", [("Speed", "1")])
    }
}

/// The visible rooms whose playback or group membership can change when applying a configuration.
public struct GroupConfiguration: Identifiable, Sendable {
    public let leader: RoomMember
    public let members: Set<String>
    public let affected: [RoomGroup]
    public var id: String { leader.id }
    public var memberNames: [String] {
        affected.flatMap(\.members).filter { members.contains($0.id) && !$0.invisible }.map(\.name).sorted()
    }

    public init(groups: [RoomGroup], coordinator: String, members: Set<String>) throws {
        let visible = groups.flatMap(\.members).filter { !$0.invisible }
        guard let leader = visible.first(where: { $0.id == coordinator }), members.contains(coordinator),
              members.isSubset(of: Set(visible.map(\.id))) else {
            throw ProbeError("Some rooms in this configuration are unavailable. Refresh Rooms and try again.")
        }
        self.leader = leader
        self.members = members
        affected = groups.filter { $0.members.contains { members.contains($0.id) } }
    }
}

extension Speaker {
    public func apply(_ plan: GroupConfiguration) async throws {
        guard id == plan.leader.id else { throw ProbeError("The saved coordinator changed address.") }
        let household = try await groups()
        let live = try GroupConfiguration(groups: household, coordinator: id, members: plan.members)
        guard plan.affected.count == live.affected.count,
              plan.affected.allSatisfy({ before in live.affected.contains { $0.hasSamePlayers(as: before) } }) else {
            throw ProbeError("Room groups changed since the preview. Check the configuration again.")
        }
        let approved = Set(plan.affected.flatMap(\.members).map(\.id))
        func checkedGroup(of member: String) async throws -> RoomGroup {
            guard let current = try await groups().first(where: { $0.members.contains { $0.id == member } }),
                  Set(current.members.map(\.id)).isSubset(of: approved) else {
                throw ProbeError("Rooms changed while applying the configuration. Refresh Rooms and check the affected speakers.")
            }
            return current
        }
        if !household.contains(where: { $0.coordinator.id == id }) { try await leaveGroup() }

        // Separate a joining leader from its followers before moving it to the requested group.
        let target = try await checkedGroup(of: id)
        guard target.coordinator.id == id else { throw ProbeError("The selected room did not become a coordinator.") }
        for room in target.members where !room.invisible && !plan.members.contains(room.id) {
            guard try await checkedGroup(of: room.id).coordinator.id == id else { continue }
            try await verifiedMember(room).leaveGroup()
        }
        for room in live.affected.flatMap(\.members) where !room.invisible && plan.members.contains(room.id) && room.id != id {
            let current = try await checkedGroup(of: room.id)
            if current.coordinator.id == id { continue }
            let speaker = try await verifiedMember(room)
            if current.coordinator.id == room.id && current.roomNames.count > 1 { try await speaker.leaveGroup() }
            guard try await checkedGroup(of: id).coordinator.id == id else { throw ProbeError("The destination changed while grouping.") }
            try await speaker.join(coordinator: plan.leader)
        }
        let final = try await groups().first { $0.coordinator.id == id }
        guard Set(final?.members.filter { !$0.invisible }.map(\.id) ?? []) == plan.members else {
            throw ProbeError("The final group differs from the requested rooms. Refresh Rooms to see the current group.")
        }
    }

    private func verifiedMember(_ room: RoomMember) async throws -> Speaker {
        let speaker = try await Speaker.connect(room.location, session: session)
        guard speaker.id == room.id else { throw ProbeError("A room address changed.") }
        return speaker
    }
}

extension Speaker {
    /// Removes one track from the queue, after checking that the queue is still the one the snapshot shows.
    /// `index` is 1-based. Returns the queue revision after the removal.
    @discardableResult
    public func removeTrack(_ index: Int, from snapshot: QueueSnapshot) async throws -> Int {
        _ = try await currentGroup(snapshot.group)
        if let reason = snapshot.queueEditUnavailable { throw ProbeError(reason) }
        guard index >= 1, index <= snapshot.listing.items.count else { throw ProbeError("That track is no longer in the queue.") }
        try await requireActions(["RemoveTrackRangeFromQueue"], for: "AVTransport")
        let page = try await directoryPage("Q:0", offset: index - 1, count: 1)
        guard page.revision == snapshot.listing.updateID, page.items.first?.identity == snapshot.listing.items[index - 1].identity else {
            throw ProbeError("The queue changed. Refresh it before removing a track.")
        }
        let result = try await av("RemoveTrackRangeFromQueue", [("UpdateID", String(page.revision)),
            ("StartingIndex", String(index)), ("NumberOfTracks", "1")])
        return try result.number("NewUpdateID")
    }
}
