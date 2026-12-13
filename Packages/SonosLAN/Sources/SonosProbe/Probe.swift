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
      playlist --room NAME --id ID [--shuffle]  Replace the room's queue with an Apple Music playlist (p. or pl. ID).
      station --room NAME --id ID             Play an Apple Music station (ra. ID).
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

        switch command {
        case "rooms":
            for group in groups {
                print(group.rooms.map { $0.id == group.coordinator.id ? "\($0.name) (leads)" : $0.name }.joined(separator: " + "))
            }
        case "status":
            let playing = try await coordinator(of: required("--room")).nowPlaying()
            print("\(playing.state): \(playing.title.isEmpty ? "nothing" : playing.title)\(playing.artist.isEmpty ? "" : " by \(playing.artist)")")
            print("source: \(playing.source)")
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
            let result = try await coordinator(of: required("--room")).playApplePlaylist([id], title: raw, shuffle: arguments.contains("--shuffle"))
            print("Playing \(result.added) songs.")
        case "station":
            let raw = try required("--id")
            guard let id = AppleStationID(raw) else { throw SonosError("“\(raw)” is not an Apple Music station ID.") }
            try await coordinator(of: required("--room")).playAppleStation(id, title: raw)
            print("Playing.")
        case "pause":
            try await coordinator(of: required("--room")).control(.pause)
        default:
            print(usage)
        }
    }
}
