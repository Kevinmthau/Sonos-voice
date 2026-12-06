import Darwin
import Foundation
import SonosLAN

@main
enum Probe {
    static let help = """
    sonos-probe rooms [--speaker IP]
    sonos-probe inspect --room NAME [--page-size 10] [--save FILE] [--speaker IP]
    sonos-probe favorites [--speaker IP]
    sonos-probe status --room NAME [--speaker IP]
    sonos-probe watch --room NAME [--seconds 15] [--speaker IP]
    sonos-probe reverse FILE [--confirm "REVERSE ROOM"]
    sonos-probe play-favorite FILE --playlist NAME --order original|reverse [--tracks JSON] [--confirm "PLAY ROOM"]
    sonos-probe restore FILE [--confirm "RESTORE ROOM"]
    sonos-probe play-station --room NAME --station ra.ID [--title TEXT] [--confirm "STATION ROOM"]

    Inspection is read-only. A saved inspection is required for reverse and restore.
    Room names that contain spaces must be quoted.
    """

    static func main() async {
        do { try await run(Array(CommandLine.arguments.dropFirst())) }
        catch {
            FileHandle.standardError.write(Data("sonos-probe: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    static func run(_ arguments: [String]) async throws {
        guard let command = arguments.first, !["help", "--help", "-h"].contains(command) else {
            print(help)
            return
        }
        let allowed: [String: Set<String>] = [
            "rooms": ["--speaker"], "inspect": ["--speaker", "--room", "--page-size", "--save"],
            "favorites": ["--speaker"], "status": ["--speaker", "--room"], "watch": ["--speaker", "--room", "--seconds"],
            "reverse": ["--confirm", "--speaker"], "restore": ["--confirm", "--speaker"],
            "play-favorite": ["--confirm", "--speaker", "--playlist", "--order", "--tracks"],
            "play-station": ["--confirm", "--speaker", "--room", "--station", "--title"]
        ]
        guard let flags = allowed[command] else { throw ProbeError(help) }
        var args = Array(arguments.dropFirst())
        let mutation = ["reverse", "restore", "play-favorite"].contains(command)
        var file: URL?
        if mutation {
            guard let path = args.first, !path.hasPrefix("--") else { throw ProbeError(help) }
            file = URL(fileURLWithPath: args.removeFirst())
        }
        var options: [String: String] = [:]
        while !args.isEmpty {
            let flag = args.removeFirst()
            guard flags.contains(flag), options[flag] == nil, let value = args.first, !value.hasPrefix("--") else {
                throw ProbeError("Invalid option \(flag).\n\(help)")
            }
            options[flag] = args.removeFirst()
        }
        if let file {
            let snapshot = try TrialFile.load(file)
            let isFavorite = command == "play-favorite"
            let verb = isFavorite ? "PLAY" : command.uppercased()
            let phrase = "\(verb) \(snapshot.group.name)"
            var favoriteOrder = ""
            var tracks: [ApplePlaylistTrack] = []
            if isFavorite {
                favoriteOrder = options["--order"] ?? ""
                guard options["--playlist"] != nil, ["original", "reverse"].contains(favoriteOrder) else { throw ProbeError(help) }
                print("\(options["--playlist"]!) • \(favoriteOrder) playlist order")
                if let path = options["--tracks"] {
                    tracks = try JSONDecoder().decode([ApplePlaylistTrack].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
                    guard !tracks.isEmpty else { throw ProbeError("The playlist track list is empty.") }
                    print("\(tracks.count) Apple Music entries supplied in original playlist order.")
                    if favoriteOrder == "reverse" { tracks.reverse() }
                }
            }
            print("\(command.capitalized) • \(snapshot.group.roomNames.joined(separator: ", ")) • \(snapshot.listing.items.count) saved tracks")
            guard options["--confirm"] == phrase else {
                print("Preview only. To apply, add --confirm \"\(phrase)\".")
                return
            }
            let player = try await Discovery.coordinator(for: snapshot.group, seed: options["--speaker"].map(Discovery.address))
            switch command {
            case "play-favorite":
                let matches = try await player.applePlaylistFavorites().filter { $0.title == options["--playlist"] }
                guard matches.count == 1, let favorite = matches.first else { throw ProbeError("No unique native playlist favorite matches this title.") }
                let result = try await player.playFavorite(favorite, order: favoriteOrder == "reverse" ? .reverse : .original,
                                                           fallbackTracks: tracks, file: file)
                print("Verified the playlist range and speaker playback.")
                if !result.skipped.isEmpty {
                    print("Skipped \(result.skipped.count) unavailable songs: \(result.skipped.joined(separator: "; "))")
                }
                if !result.notAttempted.isEmpty {
                    print("Stopped adding songs after Sonos refused \(PlaylistLoadResult.stopLimit) in a row; \(result.notAttempted.count) songs were not added: \(result.notAttempted.joined(separator: "; "))")
                }
            case "reverse":
                try await player.reverse(file: file)
                print("Verified reversed order and speaker playback.")
            default:
                try await player.restore(file: file)
                print("Verified original queue and transport state.")
            }
            return
        }
        let seed = try options["--speaker"].map(Discovery.address)
        let groups = try await Discovery.groups(seed: seed)
        switch command {
        case "rooms":
            for group in groups {
                do {
                    let player = try await Speaker.connect(group.coordinator.location)
                    let state = try await player.transport()
                    let source = state.source == "x-rincon-queue:\(player.id)#0" ? "speaker queue" : state.source.components(separatedBy: ":").first ?? ""
                    print("\(group.name) | \(group.roomNames.joined(separator: ", ")) | \(state.state) | \(source.isEmpty ? "no source" : source)")
                } catch { print("\(group.name) | \(error.localizedDescription)") }
            }
        case "favorites":
            guard let group = groups.first else { throw ProbeError("No rooms found.") }
            let player = try await Speaker.connect(group.coordinator.location)
            let favorites = try await player.applePlaylistFavorites()
            print("\(favorites.count) Apple Music playlist favorites on \(group.name)'s household")
            for item in favorites { print(item.title) }
        default:
            guard let name = options["--room"] else { throw ProbeError("--room NAME is required.") }
            let matches = groups.filter { $0.roomNames.contains { $0.caseInsensitiveCompare(name) == .orderedSame } }
            guard matches.count == 1, let group = matches.first else { throw ProbeError("No unique group matches \(name). Run rooms to list groups.") }
            let player = try await Speaker.connect(group.coordinator.location)
            if command == "watch" {
                guard let seconds = Int(options["--seconds"] ?? "15"), (1...3600).contains(seconds) else {
                    throw ProbeError("--seconds must be from 1 through 3600.")
                }
                let events = try await PlaybackEvents.subscribe(to: player)
                do {
                    let count = try await withThrowingTaskGroup(of: Int.self) { group in
                        group.addTask {
                            var count = 0
                            for try await seq in events.updates {
                                let live = try await player.transport()
                                print("Event \(seq) | \(live.state) | track \(live.track) at \(live.elapsed)")
                                count += 1
                            }
                            return count
                        }
                        group.addTask { try await Task.sleep(for: .seconds(seconds)); return -1 }
                        let first = try await group.next()!
                        group.cancelAll()
                        if first >= 0 { return first }
                        return try await group.next() ?? 0
                    }
                    await events.close()
                    guard count > 0 else { throw ProbeError("No event callback arrived. Check LAN reachability to this computer.") }
                } catch { await events.close(); throw error }
                return
            }
            if command == "play-station" {
                guard let station = options["--station"].flatMap(AppleStationID.init) else { throw ProbeError("--station ra.ID is required.") }
                let phrase = "STATION \(group.name)"
                guard options["--confirm"] == phrase else {
                    print("This replaces what \(group.roomNames.joined(separator: ", ")) plays with Apple Music station \(station.value). The queue is kept.")
                    print("Run again with --confirm \"\(phrase)\" to apply.")
                    return
                }
                try await player.playAppleStation(station, title: options["--title"] ?? "Apple Music", group: group)
                try await Task.sleep(for: .seconds(4))
                let state = try await player.transport()
                print("\(group.name) | \(state.state) | \(state.source)")
                return
            }
            if command == "status" {
                let state = try await player.transport()
                print("\(group.name) | \(state.state) | track \(state.track) | \(state.elapsed) / \(state.duration) | \(state.playMode) | \(state.trackURI.components(separatedBy: ":").first ?? "")")
                if let quality = try? await player.trackQuality() {
                    print("Quality | \([quality.label, quality.detail].compactMap { $0 }.joined(separator: " · "))")
                }
                return
            }
            guard let size = Int(options["--page-size"] ?? "100") else { throw ProbeError("Invalid --page-size.") }
            let snapshot = try await player.snapshot(group, pageSize: size)
            print("\(group.name) | \(snapshot.transport.state) | track \(snapshot.transport.track) at \(snapshot.transport.elapsed) | \(snapshot.transport.playMode)")
            print("\(snapshot.listing.items.count) tracks, \(snapshot.appleTracks) Apple Music, \(snapshot.listing.didlPages.count) pages, revision \(snapshot.listing.updateID).")
            let source = snapshot.hasSelectedQueue ? "speaker queue" : URLComponents(string: snapshot.transport.source)?.scheme ?? "no source"
            print("Selected source: \(source).")
            print("Playlist playback: \(snapshot.playlistTrialUnavailable ?? "Available.")")
            print("Reverse existing queue: \(snapshot.reverseUnavailable ?? "Available.")")
            if let path = options["--save"] {
                try TrialFile.save(snapshot, at: URL(fileURLWithPath: path))
                print("Saved private snapshot at \(path).")
            }
        }
    }
}
