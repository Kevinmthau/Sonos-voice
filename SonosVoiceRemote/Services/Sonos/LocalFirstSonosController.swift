import Foundation
import SonosLAN

/// Voice and manual remote commands use local player identities whenever this household is reachable.
@MainActor
final class LocalFirstSonosController: SonosControlling {
    private let local: LocalSystem
    private let cloud: any SonosControlling

    init(local: LocalSystem, cloud: any SonosControlling) { self.local = local; self.cloud = cloud }
    private var useLocal: Bool { local.canControlVoiceLocally }
    private var rooms: [SonosRoom] {
        local.groups.flatMap { group in
            group.members.filter { !$0.invisible }.map { room in
                SonosRoom(id: room.id, name: room.name, playerID: room.id, groupID: group.id, householdID: "lan",
                          volume: local.volumes[room.id] ?? 0, isCoordinator: room.id == group.coordinator.id,
                          groupName: group.name, isPlaying: local.states[group.coordinator.id]?.state == "PLAYING",
                          currentContent: local.states[group.coordinator.id]?.metadataTitle)
            }
        }
    }

    func connectionState() async -> SonosConnectionState {
        if useLocal {
            return .ready(detail: "Connected on your local network.", households: [SonosHousehold(id: "lan", name: "Local network", roomNames: rooms.map(\.name))], selectedHouseholdID: "lan")
        }
        return await cloud.connectionState()
    }
    func connect() async throws -> SonosConnectionState {
        local.voiceEnabled = true
        if UserDefaults.standard.string(forKey: "voice.speakerConnection") != "cloud" { await local.discover(force: true) }
        if useLocal { return await connectionState() }
        return try await cloud.connect()
    }
    func disconnect() async -> SonosConnectionState { local.voiceEnabled = false; return await cloud.disconnect() }
    func selectHousehold(id: String) async throws -> SonosConnectionState {
        if id == "lan" { local.voiceEnabled = true; return await connectionState() }
        let state = try await cloud.selectHousehold(id: id)
        local.voiceEnabled = false
        return state
    }
    func authorizationURL() async -> URL? { await cloud.authorizationURL() }
    func handleAuthorizationCallback(_ url: URL) async throws -> SonosConnectionState { try await cloud.handleAuthorizationCallback(url) }
    func discoverRooms() async throws -> [SonosRoom] { useLocal ? rooms : try await cloud.discoverRooms() }

    private func cloudRoom(_ room: SonosRoom?) async throws -> SonosRoom? {
        guard let room, room.householdID == "lan" else { return room }
        let matching = try await cloud.discoverRooms().filter { $0.playerID != nil && $0.playerID == room.playerID }
        guard matching.count == 1, let found = matching.first else {
            throw SonosControllerError.unavailableLocalRoom(room.name)
        }
        return found
    }
    private func target(_ room: SonosRoom?) throws -> (RoomGroup, RoomMember) {
        let id = room?.id ?? local.selectedID
        for group in local.groups {
            if let member = group.members.first(where: { $0.id == id }) { return (group, member) }
        }
        throw SonosControllerError.roomNotFound(room?.name ?? "selected room")
    }
    private func result(_ message: String) async -> SonosCommandResult {
        await local.refreshRooms()
        return SonosCommandResult(message: message, updatedRooms: rooms)
    }
    private func command(_ action: TransportCommand, room: SonosRoom?) async throws -> SonosCommandResult {
        let (group, _) = try target(room)
        try await local.withChange {
            let speaker = try await local.coordinator(for: group)
            guard useLocal else { throw CancellationError() }
            try await speaker.control(action, group: group)
        }
        return await result("\(action.rawValue) in \(group.name).")
    }
    func play(room: SonosRoom?, query: String?) async throws -> SonosCommandResult {
        guard useLocal else { return try await cloud.play(room: cloudRoom(room), query: query) }
        if let query, !query.isEmpty { return try await local.appleVoicePlaylist(query, roomID: room?.id) }
        return try await command(.play, room: room)
    }
    func resume(room: SonosRoom?) async throws -> SonosCommandResult { useLocal ? try await command(.play, room: room) : try await cloud.resume(room: cloudRoom(room)) }
    func pause(room: SonosRoom?) async throws -> SonosCommandResult { useLocal ? try await command(.pause, room: room) : try await cloud.pause(room: cloudRoom(room)) }
    func skip(room: SonosRoom?) async throws -> SonosCommandResult { useLocal ? try await command(.next, room: room) : try await cloud.skip(room: cloudRoom(room)) }

    private func volumeChange(_ room: SonosRoom?, set: (Int) -> Int) async throws -> SonosCommandResult {
        let (_, member) = try target(room)
        let value = try await local.withChange {
            let speaker = try await Speaker.connect(member.location, session: local.session)
            guard speaker.id == member.id else { throw ProbeError("The room address changed.") }
            let value = min(100, max(0, set(try await speaker.volume())))
            guard useLocal else { throw CancellationError() }
            try await speaker.changeVolume(value)
            return value
        }
        return await result("\(member.name) volume is \(value).")
    }
    func setVolume(room: SonosRoom?, value: Int) async throws -> SonosCommandResult {
        useLocal ? try await volumeChange(room, set: { _ in value }) : try await cloud.setVolume(room: cloudRoom(room), value: value)
    }
    func volumeUp(room: SonosRoom?) async throws -> SonosCommandResult {
        useLocal ? try await volumeChange(room, set: { $0 + 5 }) : try await cloud.volumeUp(room: cloudRoom(room))
    }
    func volumeDown(room: SonosRoom?) async throws -> SonosCommandResult {
        useLocal ? try await volumeChange(room, set: { $0 - 5 }) : try await cloud.volumeDown(room: cloudRoom(room))
    }
    func groupEverywhere(from room: SonosRoom?) async throws -> SonosCommandResult {
        guard useLocal else { return try await cloud.groupEverywhere(from: cloudRoom(room)) }
        let (group, _) = try target(room)
        let speaker = try await local.coordinator(for: group)
        let household = try await speaker.groups()
        try await local.withChange {
            guard useLocal else { throw CancellationError() }
            try await local.configureGroup(group, members: Set(household.flatMap(\.members).filter { !$0.invisible }.map(\.id)))
        }
        await local.discover(force: true)
        return await result("Grouped rooms with \(group.name).")
    }
    func playEverywhere(query: String?, from room: SonosRoom?) async throws -> SonosCommandResult {
        guard useLocal else { return try await cloud.playEverywhere(query: query, from: cloudRoom(room)) }
        if let query, !query.isEmpty {
            return try await local.appleVoicePlaylist(query, roomID: room?.id, everywhere: true)
        }
        _ = try await groupEverywhere(from: room)
        return try await play(room: room, query: nil)
    }
    func pauseEverywhere(from room: SonosRoom?) async throws -> SonosCommandResult {
        guard useLocal else { return try await cloud.pauseEverywhere(from: cloudRoom(room)) }
        let (group, _) = try target(room)
        let household = try await local.coordinator(for: group).groups()
        try await local.withChange {
            for current in household {
                let player = try await local.coordinator(for: current)
                let state = try await player.transport()
                guard useLocal else { throw CancellationError() }
                if state.state == "PLAYING" { try await player.control(.pause, group: current) }
            }
        }
        return await result("Paused the playing rooms.")
    }
}
