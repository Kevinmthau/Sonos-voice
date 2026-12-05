import Foundation
import SonosLAN

/// Voice and manual remote commands use local player identities whenever this household is reachable.
@MainActor
final class LocalFirstSonosController: SonosControlling {
    private let local: LocalSystem
    private let cloud: any SonosControlling
    private var localEnabled = true

    init(local: LocalSystem, cloud: any SonosControlling) { self.local = local; self.cloud = cloud }
    private var useLocal: Bool { local.online && localEnabled && UserDefaults.standard.string(forKey: "voice.speakerConnection") != "cloud" }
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
        localEnabled = true
        if UserDefaults.standard.string(forKey: "voice.speakerConnection") != "cloud" { await local.discover(force: true) }
        if useLocal { return await connectionState() }
        return try await cloud.connect()
    }
    func disconnect() async -> SonosConnectionState { localEnabled = false; return await cloud.disconnect() }
    func selectHousehold(id: String) async throws -> SonosConnectionState {
        if id == "lan" { localEnabled = true; return await connectionState() }
        let state = try await cloud.selectHousehold(id: id)
        localEnabled = false
        return state
    }
    func authorizationURL() async -> URL? { await cloud.authorizationURL() }
    func handleAuthorizationCallback(_ url: URL) async throws -> SonosConnectionState { try await cloud.handleAuthorizationCallback(url) }
    func discoverRooms() async throws -> [SonosRoom] { useLocal ? rooms : try await cloud.discoverRooms() }

    private func cloudRoom(_ room: SonosRoom?) async throws -> SonosRoom? {
        guard let room, room.householdID == "lan" else { return room }
        let matching = try await cloud.discoverRooms().filter { $0.name.caseInsensitiveCompare(room.name) == .orderedSame }
        guard matching.count == 1, let found = matching.first else { throw SonosControllerError.roomNotFound(room.name) }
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
        try await Discovery.coordinator(for: group).control(action, group: group)
        return await result("\(action.rawValue) in \(group.name).")
    }
    func play(room: SonosRoom?, query: String?) async throws -> SonosCommandResult {
        guard useLocal else { return try await cloud.play(room: cloudRoom(room), query: query) }
        if let query, !query.isEmpty { return try await local.appleVoicePlaylist(query, roomName: room?.name, transcript: query) }
        return try await command(.play, room: room)
    }
    func resume(room: SonosRoom?) async throws -> SonosCommandResult { useLocal ? try await command(.play, room: room) : try await cloud.resume(room: cloudRoom(room)) }
    func pause(room: SonosRoom?) async throws -> SonosCommandResult { useLocal ? try await command(.pause, room: room) : try await cloud.pause(room: cloudRoom(room)) }
    func skip(room: SonosRoom?) async throws -> SonosCommandResult { useLocal ? try await command(.next, room: room) : try await cloud.skip(room: cloudRoom(room)) }

    private func volumeChange(_ room: SonosRoom?, set: (Int) -> Int) async throws -> SonosCommandResult {
        let (_, member) = try target(room)
        let speaker = try await Speaker.connect(member.location)
        guard speaker.id == member.id else { throw ProbeError("The room address changed.") }
        let value = min(100, max(0, set(try await speaker.volume())))
        try await speaker.changeVolume(value)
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
    func groupEverywhere() async throws -> SonosCommandResult {
        guard useLocal else { return try await cloud.groupEverywhere() }
        guard let group = local.selected else { throw SonosControllerError.noRoomSelected }
        let speaker = try await Discovery.coordinator(for: group)
        let household = try await speaker.groups()
        try await local.configureGroup(group, members: Set(household.flatMap(\.members).filter { !$0.invisible }.map(\.id)))
        await local.discover(force: true)
        return await result("Grouped rooms with \(group.name).")
    }
    func playEverywhere(query: String?) async throws -> SonosCommandResult {
        guard useLocal else { return try await cloud.playEverywhere(query: query) }
        _ = try await groupEverywhere()
        return try await play(room: nil, query: query)
    }
    func pauseEverywhere() async throws -> SonosCommandResult {
        guard useLocal else { return try await cloud.pauseEverywhere() }
        guard let group = local.selected else { throw SonosControllerError.noRoomSelected }
        let household = try await Discovery.coordinator(for: group).groups()
        for current in household {
            let player = try await Discovery.coordinator(for: current)
            if try await player.transport().state == "PLAYING" { try await player.control(.pause, group: current) }
        }
        return await result("Paused the playing rooms.")
    }
}
