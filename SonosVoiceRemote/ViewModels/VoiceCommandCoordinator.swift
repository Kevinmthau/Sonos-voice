import Foundation

@MainActor
final class VoiceCommandCoordinator {
    private let sonosController: any SonosControlling
    private let musicPlaybackService: any MusicPlaybackServicing
    private let local: LocalSystem?
    private var pendingSpotifyConnectionState: SpotifyConnectionState?

    init(
        sonosController: any SonosControlling,
        musicPlaybackService: any MusicPlaybackServicing,
        local: LocalSystem? = nil
    ) {
        self.local = local
        self.sonosController = sonosController
        self.musicPlaybackService = musicPlaybackService
    }

    func perform(
        _ intent: ParsedVoiceIntent,
        rooms: [SonosRoom],
        selectedRoom: SonosRoom?
    ) async throws -> SonosCommandResult {
        guard let resolvedRoom = try resolveRoom(named: intent.targetRoom, rooms: rooms, selectedRoom: selectedRoom) else {
            throw SonosControllerError.noRoomSelected
        }

        if (intent.action == .play || intent.action == .groupAll), let query = sanitizedContentQuery(intent.contentQuery) {
            let saved = UserDefaults.standard.string(forKey: "voice.preferredMusic").flatMap(VoiceMusicProvider.init(rawValue:))
            let provider = intent.musicProvider ?? (local == nil ? .spotify : saved ?? .appleMusic)
            if provider == .appleMusic {
                guard let local, local.canControlVoiceLocally else {
                    throw SonosControllerError.unsupported("Apple Music playlist playback needs a local Sonos connection. Reconnect to your speakers to play this playlist.")
                }
                return try await local.appleVoicePlaylist(query, roomID: resolvedRoom.id,
                                                          everywhere: intent.scope == .allRooms)
            }
            if intent.scope == .allRooms {
                return try await performSpotifyPlaybackEverywhere(query: query, room: resolvedRoom)
            }
            return try await performSpotifyPlayback(query: query, room: resolvedRoom)
        }

        switch intent.action {
        case .play:
            if intent.scope == .allRooms {
                return try await sonosController.playEverywhere(query: intent.contentQuery, from: resolvedRoom)
            }
            return try await sonosController.play(room: resolvedRoom, query: intent.contentQuery)

        case .pause:
            if intent.scope == .allRooms {
                return try await sonosController.pauseEverywhere(from: resolvedRoom)
            }
            return try await sonosController.pause(room: resolvedRoom)

        case .resume:
            if intent.scope == .allRooms {
                return try await sonosController.playEverywhere(query: nil, from: resolvedRoom)
            }
            return try await sonosController.resume(room: resolvedRoom)

        case .skip:
            return try await sonosController.skip(room: resolvedRoom)

        case .volumeUp:
            return try await sonosController.volumeUp(room: resolvedRoom)

        case .volumeDown:
            return try await sonosController.volumeDown(room: resolvedRoom)

        case .setVolume:
            return try await sonosController.setVolume(room: resolvedRoom, value: intent.volumeValue ?? 20)

        case .groupAll:
            return try await sonosController.playEverywhere(query: intent.contentQuery, from: resolvedRoom)
        }
    }

    func refreshSpotifyConnectionIfAuthenticationRequired(_ error: Error) async -> SpotifyConnectionState? {
        guard let spotifyError = error as? SpotifyPlaybackError,
              case .authenticationRequired = spotifyError else {
            return nil
        }

        return await musicPlaybackService.connectionState()
    }

    func takePendingSpotifyConnectionState() -> SpotifyConnectionState? {
        defer {
            pendingSpotifyConnectionState = nil
        }

        return pendingSpotifyConnectionState
    }

    private func performSpotifyPlayback(
        query: String,
        room: SonosRoom
    ) async throws -> SonosCommandResult {
        let result = try await musicPlaybackService.play(query: query, in: room)
        return SonosCommandResult(
            message: result.message,
            updatedRooms: [],
            spotifyPlayback: SpotifyPlaybackUpdate(result: result, target: room, members: [room])
        )
    }

    private func performSpotifyPlaybackEverywhere(
        query: String,
        room: SonosRoom
    ) async throws -> SonosCommandResult {
        let preparedPlayback = try await musicPlaybackService.preparePlayback(query: query, room: room)
        let groupedResult = try await sonosController.groupEverywhere(from: room)
        let playbackResult: MusicPlaybackResult
        do {
            playbackResult = try await musicPlaybackService.startPlayback(preparedPlayback)
        } catch {
            pendingSpotifyConnectionState = await refreshSpotifyConnectionIfAuthenticationRequired(error)
            return SonosCommandResult(
                message: "Grouped all rooms, but Spotify playback failed: \(error.localizedDescription)",
                updatedRooms: groupedResult.updatedRooms
            )
        }

        let rooms = groupedResult.updatedRooms
        let target = rooms.first { candidate in
            if let playerID = room.playerID { return candidate.playerID == playerID }
            return candidate.householdID == room.householdID && candidate.id == room.id
        }
        let playback = target.map { target in
            let members = rooms.filter { member in
                member.id == target.id || (target.groupID != nil && member.groupID == target.groupID &&
                    member.householdID == target.householdID)
            }
            return SpotifyPlaybackUpdate(result: playbackResult, target: target, members: members)
        }
        return SonosCommandResult(message: "Grouped all rooms. \(playbackResult.message)",
                                  updatedRooms: rooms, spotifyPlayback: playback)
    }

    private func resolveRoom(named roomName: String?, rooms: [SonosRoom], selectedRoom: SonosRoom?) throws -> SonosRoom? {
        guard let roomName else {
            return selectedRoom
        }

        if let selectedRoom, selectedRoom.name.caseInsensitiveCompare(roomName) == .orderedSame { return selectedRoom }
        let matches = rooms.filter { $0.name.caseInsensitiveCompare(roomName) == .orderedSame }
        guard matches.count == 1 else { throw SonosControllerError.roomNotFound(roomName) }
        return matches[0]
    }

    private func sanitizedContentQuery(_ query: String?) -> String? {
        guard let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
