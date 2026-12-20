import Foundation
import SonosLAN

/// A command-line check of the speaker library against real speakers on this Mac's network.
@main
struct Probe {
    static let usage = """
    usage: sonos-probe <command> [--speaker ADDRESS]

      rooms                                   List groups and their rooms. Changes nothing.
      status --room NAME                      Show what the room's group is playing. Changes nothing.
      favorites                               List Sonos favorites and the Apple Music playlist IDs they carry. Changes nothing.
      group --rooms "A,B"                     Make these rooms one group.
      playlist --room NAME --id ID [--reverse | --shuffle] [--songs-from ROOM]
                                              Replace the room's queue with an Apple Music playlist (p. or pl. ID). This Mac
                                              cannot read a playlist's songs, so to try how the app starts a long one, name a
                                              room whose group has it in the queue.
      album --room NAME --id ID [--reverse | --shuffle]
                                              Replace the room's queue with an Apple Music album (catalog or l. ID).
      song --room NAME --id ID                Replace the room's queue with one Apple Music song (catalog or i. ID).
      station --room NAME --id ID             Play an Apple Music station (ra. ID).
      station-trial --room NAME --id ID       Mute the room's group, play an Apple Music station, report what Sonos
                                              plays, then pause and put back the source and mute setting. The room must not be playing.
      pause --room NAME                       Pause the room's group.
    """

    static func main() async {
        do {
            try await run(Array(CommandLine.arguments.dropFirst()))
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    static func run(_ arguments: [String]) async throws {
        guard let command = arguments.first else { return print(usage) }
        func option(_ name: String) -> String? {
            arguments.firstIndex(of: name).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        }
        func required(_ name: String) throws -> String {
            guard let value = option(name) else { throw SonosError("\(command) needs \(name).\n\n\(usage)") }
            return value
        }
        let seed = try option("--speaker").map(Discovery.address)
        let groups = try await Discovery.groups(seed: seed)
        let rooms = groups.flatMap(\.rooms)

        func room(_ name: String) throws -> RoomMember {
            guard let match = rooms.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw SonosError("No room is named “\(name)”. Rooms: \(rooms.map(\.name).sorted().joined(separator: ", ")).")
            }
            return match
        }
        func coordinator(of name: String) async throws -> Speaker {
            let member = try room(name)
            guard let group = groups.first(where: { $0.members.contains(member) }) else { throw SonosError("\(name) has no group.") }
            return try await Speaker.connect(group.coordinator.location)
        }

        let order: PlaylistOrder = arguments.contains("--reverse") ? .reversed : arguments.contains("--shuffle") ? .shuffled : .original

        switch command {
        case "rooms":
            for group in groups {
                print(group.rooms.map { $0.id == group.coordinator.id ? "\($0.name) (leads)" : $0.name }.joined(separator: " + "))
            }
        case "status":
            let playing = try await coordinator(of: required("--room")).nowPlaying()
            print("\(playing.state): \(playing.title.isEmpty ? "nothing" : playing.title)\(playing.artist.isEmpty ? "" : " by \(playing.artist)")")
            print("source: \(playing.source)")
            if !playing.track.isEmpty { print("track: \(playing.track)") }
        case "favorites":
            guard let first = groups.first else { return }
            for item in try await Speaker.connect(first.coordinator.location).directory("FV:2") {
                print("\(item.title)\(item.applePlaylistID.map { "  [\($0)]" } ?? "")\n    \(item.uri)")
            }
        case "group":
            let wanted = try required("--rooms").split(separator: ",").map { try room($0.trimmingCharacters(in: .whitespaces)) }
            guard let first = wanted.first else { throw SonosError("Name at least one room.") }
            let started = ContinuousClock.now
            let group = try await Speaker.connect(first.location).gather(Set(wanted.map(\.id)))
            print("Grouped: \(group.rooms.map(\.name).joined(separator: " + ")), led by \(group.name), in \((ContinuousClock.now - started).formatted(.units(allowed: [.milliseconds])))")
        case "playlist":
            let raw = try required("--id")
            guard let id = ApplePlaylistID(raw) else { throw SonosError("“\(raw)” is not an Apple Music playlist ID.") }
            var songs: (@Sendable () async throws -> [ApplePlaylistTrack])?
            if let name = option("--songs-from") {
                let source = try await coordinator(of: name)
                songs = { try await queuedSongs(on: source) }
            }
            let started = ContinuousClock.now
            let result = try await coordinator(of: required("--room")).playApplePlaylist([id], title: raw, order: order, songs: songs) { ready, total in
                if ready == 1 || ready == total || ready.isMultiple(of: 50) {
                    print("\(ready) of \(total) ready after \((ContinuousClock.now - started).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1))))")
                }
            }
            print("Playing \(result.added) songs.\(result.skipped.isEmpty ? "" : " Left out: \(result.skipped.joined(separator: ", "))")")
        case "album":
            let raw = try required("--id")
            guard let id = AppleAlbumID(raw) else { throw SonosError("“\(raw)” is not an Apple Music album ID.") }
            let result = try await coordinator(of: required("--room")).playAppleAlbum([id], title: raw, order: order)
            print("Playing \(result.added) songs.")
        case "song":
            let raw = try required("--id")
            try await coordinator(of: required("--room")).playAppleSong(ApplePlaylistTrack(identifiers: [raw], title: raw))
            print("Playing.")
        case "station":
            let raw = try required("--id")
            guard let id = AppleStationID(raw) else { throw SonosError("“\(raw)” is not an Apple Music station ID.") }
            try await coordinator(of: required("--room")).playAppleStation(id, title: raw)
            print("Playing.")
        case "station-trial":
            let raw = try required("--id")
            guard let id = AppleStationID(raw) else { throw SonosError("“\(raw)” is not an Apple Music station ID.") }
            try await stationTrial(id, on: coordinator(of: required("--room")))
        case "pause":
            try await coordinator(of: required("--room")).control(.pause)
        default:
            print(usage)
        }
    }

    /// The songs in a speaker's queue, in the form the app reads a playlist's songs from Apple Music.
    static func queuedSongs(on speaker: Speaker) async throws -> [ApplePlaylistTrack] {
        try await speaker.directory("Q:0").map { item in
            switch AppleSongReference(trackURI: item.uri) {
            case .catalog(let id), .library(let id): ApplePlaylistTrack(identifiers: [id], title: item.title)
            case nil: ApplePlaylistTrack(identifiers: [], title: item.title)
            }
        }
    }

    /// Checks that Sonos plays a station without being heard: the group stays muted throughout,
    /// and its source and mute setting are put back afterward.
    static func stationTrial(_ id: AppleStationID, on speaker: Speaker) async throws {
        let before = try await speaker.nowPlaying()
        guard !before.isPlaying else { throw SonosError("The room is playing. Pick a room that is not, so the trial does not interrupt it.") }
        let source = try await speaker.transportSource()
        let wasMuted = try await speaker.groupMuted()
        try await speaker.setGroupMuted(true)
        var outcome: Result<NowPlaying, Error>
        do {
            try await speaker.playAppleStation(id, title: id.value)
            var latest = try await speaker.nowPlaying()
            for _ in 0..<20 where !(latest.isPlaying && latest.state == "PLAYING" && !latest.title.isEmpty) {
                try await Task.sleep(for: .seconds(1))
                latest = try await speaker.nowPlaying()
            }
            outcome = .success(latest)
        } catch {
            outcome = .failure(error)
        }
        try? await speaker.control(.pause)
        try? await Task.sleep(for: .milliseconds(500))
        let restored = (try? await speaker.restore(source)) != nil
        try? await speaker.setGroupMuted(wasMuted)
        print("Put back source: \(restored ? "yes" : "NO") (\(source.uri.isEmpty ? "none" : source.uri))")
        let playing = try outcome.get()
        print("\(playing.state): \(playing.title)\(playing.artist.isEmpty ? "" : " by \(playing.artist)")")
        print("source: \(playing.source)")
        print("track: \(playing.track)")
        guard playing.state == "PLAYING" else { throw SonosError("Sonos accepted the station but did not start playing it.") }
    }
}
