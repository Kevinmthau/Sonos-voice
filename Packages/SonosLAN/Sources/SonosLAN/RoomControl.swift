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
