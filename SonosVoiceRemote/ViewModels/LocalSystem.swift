import Foundation
import Network
import Observation
import SonosLAN

struct SavedTrial: Identifiable {
    let file: URL
    let group: RoomGroup
    let date: Date
    var id: URL { file }
}

struct RoomPreset: Codable, Identifiable {
    let id: UUID
    let name: String
    let coordinator: String
    let members: Set<String>
}

enum TrialRequest: Identifiable {
    case reverse(QueueSnapshot)
    case favorite(QueueSnapshot, DirectoryItem, NativePlaylistOrder, String)
    case rearrange(QueueSnapshot, [Int])
    case observedPlaylist(QueueSnapshot, [Set<String>], [Int], String)
    case restore(SavedTrial)
    case groupedFavorite(QueueSnapshot, Set<String>, [String], DirectoryItem, NativePlaylistOrder, String)

    var group: RoomGroup {
        switch self {
        case .reverse(let s), .favorite(let s, _, _, _), .rearrange(let s, _), .observedPlaylist(let s, _, _, _), .groupedFavorite(let s, _, _, _, _, _): return s.group
        case .restore(let trial): return trial.group
        }
    }
    var button: String {
        switch self {
        case .reverse: return "Reverse and Play"
        case .favorite, .observedPlaylist: return "Play Playlist"
        case .groupedFavorite: return "Group and Play"
        case .rearrange: return "Reorder Queue"
        case .restore: return "Restore"
        }
    }
    var id: String { button + group.id }
    var message: String {
        let rooms = group.roomNames.joined(separator: ", ")
        switch self {
        case .reverse(let s): return "Save the queue, reverse all \(s.listing.items.count) tracks, and play in \(rooms) at the current volume?"
        case .favorite(_, let item, _, let order): return "Save the queue, append \(item.title), and play it in \(rooms) at the current volume? Playlist order is \(order.lowercased())."
        case .observedPlaylist(_, let ids, _, let title): return "Save the original queue, move the \(ids.count) tracks from \(title) to the end in the selected order, and start playback in \(rooms)?"
        case .rearrange: return "Save the original queue and apply this track order in \(rooms)?"
        case .groupedFavorite(_, _, let names, let item, _, let order):
            return "Group \(names.joined(separator: ", ")) with \(group.name), switch those rooms to the coordinator’s playback, and start \(item.title) in \(order.lowercased())? Restoring the queue retains the new group."
        case .restore: return "Return \(rooms) to its saved queue, track, position, mode and playback state?"
        }
    }
}

private struct CachedMusic: Codable, Equatable {
    let title: String?
    let artist: String?
}

@MainActor @Observable
final class LocalSystem {
    private let defaults = UserDefaults.standard
    private(set) var groups: [RoomGroup]
    private(set) var selectedID: String
    private(set) var selectedMemberID: String
    var voiceEnabled = true
    var canControlVoiceLocally: Bool { voiceEnabled && online && defaults.string(forKey: "voice.speakerConnection") != "cloud" }
    private(set) var snapshot: QueueSnapshot?
    private var musicCache: [String: CachedMusic]
    private(set) var states: [String: TransportState] = [:]
    private(set) var volumes: [String: Int] = [:]
    private(set) var groupVolume: Int?
    private(set) var favorites: [DirectoryItem] = []
    private(set) var recoveries: [SavedTrial] = []
    private(set) var presets: [RoomPreset]
    private(set) var online = false
    private(set) var busy = false
    private(set) var loading = false
    private(set) var observed = Date()
    var notice: String?
    var confirmation: TrialRequest?
    var seed: String { didSet { defaults.set(seed, forKey: "localSonos.seed") } }
    private var selectionVersion = UUID()
    private var reads = 0
    @ObservationIgnored private var discoveryTask: Task<Void, Never>?

    init() {
        musicCache = Self.decode([String: CachedMusic].self, key: "localSonos.musicCache") ?? [:]
        let remembered = UserDefaults.standard.string(forKey: "localSonos.lastCoordinator") ?? ""
        selectedID = remembered
        let member = UserDefaults.standard.string(forKey: "localSonos.lastMember")
        seed = UserDefaults.standard.string(forKey: "localSonos.seed") ?? ""
        let cachedGroups = Self.decode([RoomGroup].self, key: "localSonos.groups") ?? []
        groups = cachedGroups
        let rememberedGroup = cachedGroups.first { $0.coordinator.id == remembered }
        selectedMemberID = rememberedGroup?.members.first { !$0.invisible && $0.id == member }?.id ?? remembered
        presets = Self.decode([RoomPreset].self, key: "localSonos.presets") ?? []
        reloadRecoveries()
    }

    var selected: RoomGroup? { groups.first { $0.coordinator.id == selectedID } }
    var transport: TransportState? { states[selectedID] }
    var currentItem: DirectoryItem? {
        guard let snapshot, let transport, snapshot.hasSelectedQueue, transport.source == snapshot.transport.source,
              transport.track > 0, transport.track <= snapshot.listing.items.count else { return nil }
        let item = snapshot.listing.items[transport.track - 1]
        return item.uri == transport.trackURI ? item : nil
    }
    var title: String? { transport == nil ? musicCache[selectedID]?.title : currentItem?.title ?? transport?.metadataTitle }
    var artist: String? { transport == nil ? musicCache[selectedID]?.artist : currentItem?.artist ?? transport?.metadataArtist }
    var artwork: URL? {
        guard let art = currentItem?.artwork ?? transport?.metadataArtwork, !art.isEmpty else { return nil }
        return URL(string: art, relativeTo: selected?.coordinator.location)?.absoluteURL
    }

    private static func decode<T: Decodable>(_ type: T.Type, key: String) -> T? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private func rememberMusic(_ state: TransportState, room: String) {
        let summary = CachedMusic(title: state.metadataTitle, artist: state.metadataArtist)
        guard musicCache[room] != summary else { return }
        musicCache[room] = summary
        defaults.set(try? JSONEncoder().encode(musicCache), forKey: "localSonos.musicCache")
    }

    func followNetwork() async {
        let monitor = NWPathMonitor()
        let (changes, continuation) = AsyncStream<NWPath>.makeStream(bufferingPolicy: .bufferingNewest(1))
        monitor.pathUpdateHandler = { continuation.yield($0) }
        monitor.start(queue: DispatchQueue(label: "SonosVoiceRemote.network"))
        defer { monitor.cancel(); continuation.finish() }
        var first = true
        for await path in changes {
            guard !Task.isCancelled else { break }
            if path.status == .satisfied {
                await discover(force: !first)
            } else {
                online = false
                selectionVersion = UUID()
                snapshot = nil
                favorites = []
                states = [:]
                volumes = [:]
                groupVolume = nil
            }
            first = false
        }
    }

    func discover(force: Bool = false) async {
        if let discoveryTask { await discoveryTask.value; return }
        guard !busy else { return }
        let task = Task { await refreshTopology(force: force) }
        discoveryTask = task
        await task.value
        discoveryTask = nil
    }

    private func refreshTopology(force: Bool) async {
        loading = true
        defer { loading = false }
        do {
            let host = seed.trimmingCharacters(in: .whitespacesAndNewlines)
            let cached = selected?.coordinator.location ?? groups.first?.coordinator.location
            let found: [RoomGroup]
            if !host.isEmpty { found = try await Discovery.groups(seed: Discovery.address(host)) }
            else if !force, let cached, let quick = try? await Discovery.groups(seed: cached) { found = quick }
            else { found = try await Discovery.groups() }
            groups = found
            defaults.set(try? JSONEncoder().encode(found), forKey: "localSonos.groups")
            online = true
            let retained = found.first { $0.members.contains { $0.id == selectedMemberID && !$0.invisible } } ?? selected ?? found.first
            if let retained { await select(retained) }
            await refreshRooms()
        } catch {
            online = false
            selectionVersion = UUID()
            snapshot = nil
            groupVolume = nil
            states = [:]
            volumes = [:]
            favorites = []
            notice = error.localizedDescription
        }
    }

    func select(_ group: RoomGroup) async {
        guard !busy else { return }
        let version = beginSelection(group)
        await loadSelection(group, version: version)
    }

    func selectVoiceRoom(_ id: String) {
        guard !busy, let group = groups.first(where: { $0.members.contains { $0.id == id && !$0.invisible } }) else { return }
        selectedMemberID = id
        defaults.set(id, forKey: "localSonos.lastMember")
        guard selectedID != group.coordinator.id else { return }
        let version = beginSelection(group)
        Task { await loadSelection(group, version: version) }
    }

    private func beginSelection(_ group: RoomGroup) -> UUID {
        let version = UUID()
        selectionVersion = version
        selectedID = group.coordinator.id
        if !group.members.contains(where: { $0.id == selectedMemberID && !$0.invisible }) {
            selectedMemberID = selectedID
        }
        defaults.set(selectedID, forKey: "localSonos.lastCoordinator")
        defaults.set(selectedMemberID, forKey: "localSonos.lastMember")
        snapshot = nil
        groupVolume = nil
        favorites = []
        return version
    }

    private func loadSelection(_ group: RoomGroup, version: UUID) async {
        do {
            let player = try await Discovery.coordinator(for: group)
            async let captured = player.snapshot(group)
            async let favoriteList = player.applePlaylistFavorites()
            async let volume = player.volume(group: true)
            let latest = try await captured
            guard version == selectionVersion, !busy else { return }
            snapshot = latest
            states[selectedID] = latest.transport
            rememberMusic(latest.transport, room: selectedID)
            observed = Date()
            let contents = try await favoriteList
            let level = try? await volume
            guard version == selectionVersion, !busy else { return }
            favorites = contents
            groupVolume = level
        } catch { if version == selectionVersion { notice = error.localizedDescription } }
    }

    func refreshRooms() async {
        let current = groups
        await withTaskGroup(of: (String, TransportState?, Int?).self) { work in
            for group in current {
                for room in group.members where !room.invisible {
                    work.addTask {
                        guard let player = try? await Speaker.connect(room.location), player.id == room.id else { return (room.id, nil, nil) }
                        async let volume = player.volume()
                        let state = room.id == group.coordinator.id ? try? await player.transport() : nil
                        return (room.id, state, try? await volume)
                    }
                }
            }
            for await (id, state, volume) in work {
                guard groups == current, !busy else { continue }
                if let state {
                    states[id] = state
                    rememberMusic(state, room: id)
                    if selectedID == id { observed = Date() }
                }
                volumes[id] = volume
            }
        }
    }

    func monitor() async {
        guard online, let group = selected, let player = try? await Discovery.coordinator(for: group) else { return }
        await withTaskGroup(of: Void.self) { tasks in
            tasks.addTask {
                guard let subscription = try? await PlaybackEvents.subscribe(to: player) else { return }
                do {
                    for try await _ in subscription.updates {
                        if Task.isCancelled { break }
                        await self.updateSelected(player, group: group)
                    }
                } catch { /* Periodic reads continue if renewal or the callback fails. */ }
                await subscription.close()
            }
            tasks.addTask {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(12)) } catch { return }
                    await self.updateSelected(player, group: group)
                }
            }
            await tasks.waitForAll()
        }
    }

    private func updateSelected(_ player: Speaker, group: RoomGroup) async {
        guard !busy, online, group.coordinator.id == selectedID else { return }
        reads += 1
        let sequence = reads
        let version = selectionVersion
        do {
            let topology = try await player.groups()
            guard !Task.isCancelled, !busy, version == selectionVersion else { return }
            if !topology.contains(group) { await discover(force: true); return }
            let live = try await player.transport()
            let level = try? await player.volume(group: true)
            let revision = try await player.queueRevision()
            guard !Task.isCancelled, version == selectionVersion, sequence == reads, !busy else { return }
            groupVolume = level
            states[selectedID] = live
            rememberMusic(live, room: selectedID)
            observed = Date()
            if snapshot?.listing.updateID != revision || snapshot?.transport.source != live.source {
                let fresh = try await player.snapshot(group)
                if !Task.isCancelled, selectionVersion == version, sequence == reads, !busy { snapshot = fresh }
            }
        } catch {
            if !Task.isCancelled, version == selectionVersion, sequence == reads, !busy { await discover(force: true) }
        }
    }

    func withChange<T>(_ action: () async throws -> T) async throws -> T {
        guard !busy else { throw ProbeError("Wait for the current Sonos change to finish.") }
        busy = true
        defer { busy = false }
        return try await action()
    }

    func run(_ action: () async throws -> Void) async {
        do { try await withChange(action) } catch { notice = error.localizedDescription }
    }

    func prepare(_ make: (QueueSnapshot) throws -> TrialRequest) async {
        guard let group = selected else { return }
        await run {
            let fresh = try await Discovery.coordinator(for: group).snapshot(group)
            snapshot = fresh
            let request = try make(fresh)
            let reason: String?
            switch request {
            case .reverse: reason = fresh.reverseUnavailable
            case .rearrange: reason = fresh.queueEditUnavailable
            default: reason = fresh.playlistTrialUnavailable
            }
            if let reason { throw ProbeError(reason) }
            confirmation = request
        }
    }

    func execute(_ request: TrialRequest) async {
        await run {
            let player = try await Discovery.coordinator(for: request.group)
            switch request {
            case let .reverse(s): try await player.reverse(file: save(s))
            case let .favorite(s, item, order, _): try await player.playFavorite(item, order: order, file: save(s))
            case let .observedPlaylist(s, ids, positions, _): try await player.playObservedPlaylist(identifiers: ids, positions: positions, file: save(s))
            case let .rearrange(s, positions): try await player.rearrange(file: save(s), positions: positions)
            case let .restore(trial): try await player.restore(file: trial.file)
            case let .groupedFavorite(before, members, _, item, order, _):
                let current = try await player.snapshot(before.group)
                guard current.listing.updateID == before.listing.updateID, current.transport.source == before.transport.source,
                      current.transport.state == before.transport.state else { throw ProbeError("The coordinator changed since confirmation.") }
                try await configureGroup(before.group, members: members)
                guard let grouped = try await player.groups().first(where: { $0.coordinator.id == before.group.coordinator.id }) else {
                    throw ProbeError("The new group is unavailable.")
                }
                let fresh = try await player.snapshot(grouped)
                try await player.playFavorite(item, order: order, file: save(fresh))
            }
        }
        reloadRecoveries()
        if case .groupedFavorite = request { await discover(force: true); return }
        if let selected { await select(selected) }
        await refreshRooms()
    }

    func send(_ command: TransportCommand) async {
        guard let group = selected else { return }
        await run { try await Discovery.coordinator(for: group).control(command, group: group) }
        if let player = try? await Discovery.coordinator(for: group) { await updateSelected(player, group: group) }
    }

    func volume(_ level: Int, room: RoomMember? = nil) async {
        guard let group = selected else { return }
        await run {
            if let room {
                let speaker = try await Speaker.connect(room.location)
                guard speaker.id == room.id else { throw ProbeError("The room address changed.") }
                try await speaker.changeVolume(level)
                volumes[room.id] = try await speaker.volume()
            } else {
                let player = try await Discovery.coordinator(for: group)
                try await player.changeVolume(level, group: group)
                groupVolume = try await player.volume(group: true)
            }
        }
    }

    func seek(_ seconds: Int) async {
        guard let group = selected else { return }
        await run { try await Discovery.coordinator(for: group).seek(seconds: seconds, group: group) }
        if let player = try? await Discovery.coordinator(for: group) { await updateSelected(player, group: group) }
    }

    func savePreset(name: String, group: RoomGroup) {
        presets.append(RoomPreset(id: UUID(), name: name, coordinator: group.coordinator.id,
                                 members: Set(group.members.filter { !$0.invisible }.map(\.id))))
        defaults.set(try? JSONEncoder().encode(presets), forKey: "localSonos.presets")
    }

    func configureGroup(_ group: RoomGroup, members: Set<String>) async throws {
        let player = try await Discovery.coordinator(for: group)
        let household = try await player.groups()
        guard let current = household.first(where: { $0.coordinator.id == group.coordinator.id }) else { throw ProbeError("The coordinator moved.") }
        let rooms = household.flatMap(\.members).filter { !$0.invisible }
        guard members.contains(group.coordinator.id), members.isSubset(of: Set(rooms.map(\.id))) else {
            throw ProbeError("Some saved rooms are unavailable in this household.")
        }
        guard Set(current.members.map(\.id)) == Set(group.members.map(\.id)) else { throw ProbeError("The group membership changed. Check the rooms before applying this configuration.") }
        let existing = Set(current.members.filter { !$0.invisible }.map(\.id))
        for room in rooms where existing.contains(room.id) != members.contains(room.id) {
            let speaker = try await Speaker.connect(room.location)
            guard speaker.id == room.id else { throw ProbeError("A room address changed.") }
            if members.contains(room.id) { try await speaker.join(coordinator: group.coordinator) }
            else { try await speaker.leaveGroup() }
        }
        let final = try await player.groups().first { $0.coordinator.id == group.coordinator.id }
        guard Set(final?.members.filter { !$0.invisible }.map(\.id) ?? []) == members else { throw ProbeError("The final group differs from the requested rooms. Refresh the topology.") }
    }

    private var backupDirectory: URL { URL.applicationSupportDirectory.appending(path: "Sonos Queue Trials", directoryHint: .isDirectory) }
    private func save(_ snapshot: QueueSnapshot) throws -> URL {
        var directory = backupDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        let file = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("json")
        try TrialFile.save(snapshot, at: file)
        return file
    }

    private func reloadRecoveries() {
        let files = (try? FileManager.default.contentsOfDirectory(at: backupDirectory, includingPropertiesForKeys: nil)) ?? []
        recoveries = files.compactMap { url in
            guard url.pathExtension == "json", TrialFile.needsRestore(url), let s = try? TrialFile.load(url) else { return nil }
            return SavedTrial(file: url, group: s.group, date: s.captured)
        }.sorted { $0.date > $1.date }
    }
}

extension LocalSystem {
    func playTrack(_ track: Int, from snapshot: QueueSnapshot) async {
        await run { try await Discovery.coordinator(for: snapshot.group).playTrack(track, from: snapshot) }
        if let group = selected, let player = try? await Discovery.coordinator(for: group) { await updateSelected(player, group: group) }
    }
}

extension LocalSystem {
    private func normalized(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    func appleVoicePlaylist(_ query: String, roomID: String?, everywhere: Bool = false) async throws -> SonosCommandResult {
        guard canControlVoiceLocally else { throw SonosControllerError.noRoomSelected }
        let id = roomID ?? selectedID
        guard let group = groups.first(where: { $0.members.contains { $0.id == id && !$0.invisible } }) else {
            throw SonosControllerError.noRoomSelected
        }
        let player = try await Discovery.coordinator(for: group)
        let options = try await player.applePlaylistFavorites()
        let spoken = normalized(query)
        var title = spoken
        var requestedOrder: PlaylistOrder?
        if !options.contains(where: { normalized($0.title) == spoken }) {
            let endings: [(PlaylistOrder, [String])] = [
                (.reverse, ["in reverse order", "in reverse", "reverse order"]),
                (.original, ["in original order", "original order"]),
                (.newest, ["newest first", "newest"]), (.oldest, ["oldest first", "oldest"]),
                (.shuffle, ["on shuffle", "in shuffle order", "shuffled", "shuffle"])
            ]
            for (order, phrases) in endings {
                if let suffix = phrases.first(where: { spoken.hasSuffix(" " + $0) }) {
                    title = String(spoken.dropLast(suffix.count + 1))
                    requestedOrder = order
                    break
                }
            }
        }
        var hits = options.filter { normalized($0.title) == title }
        if hits.isEmpty, let prefix = ["the playlist ", "playlist "].first(where: title.hasPrefix) {
            title = String(title.dropFirst(prefix.count))
            hits = options.filter { normalized($0.title) == title }
        }
        guard hits.count == 1, let item = hits.first else {
            throw ProbeError("Name one Apple Music playlist saved in Sonos Favorites, or choose Spotify in Voice settings.")
        }
        let stored = defaults.string(forKey: "localSonos.playlist.sort.\(item.applePlaylistID ?? item.identity)")
        let mode = requestedOrder ?? stored.flatMap(PlaylistOrder.init(rawValue:)) ?? .reverse
        let order: NativePlaylistOrder
        switch mode {
        case .original: order = .original
        case .reverse: order = .reverse
        case .shuffle: order = .shuffle
        case .newest, .oldest:
            order = try await AppleMusicLibrary.dateOrder(mode, for: item)
        }
        let fresh = try await player.snapshot(group)
        if let reason = fresh.playlistTrialUnavailable { throw ProbeError(reason) }
        if everywhere {
            let members = try await player.groups().flatMap(\.members).filter { !$0.invisible }
            guard canControlVoiceLocally else { throw CancellationError() }
            confirmation = .groupedFavorite(fresh, Set(members.map(\.id)), members.map(\.name).sorted(), item, order, mode.title)
        } else {
            guard canControlVoiceLocally else { throw CancellationError() }
            confirmation = .favorite(fresh, item, order, mode.title)
        }
        return SonosCommandResult(message: "Confirm \(item.title) in \(group.name).", updatedRooms: [])
    }

    func specificVoiceCommand(_ text: String) async throws -> String? {
        guard canControlVoiceLocally else { return nil }
        let words = normalized(text)
        func room(_ name: String) -> (RoomGroup, RoomMember)? {
            let matches = groups.flatMap { group in
                group.members.filter { normalized($0.name) == name && !$0.invisible }.map { (group, $0) }
            }
            return matches.count == 1 ? matches[0] : nil
        }
        if words.hasPrefix("select ") || words.hasPrefix("use ") {
            let name = words.split(separator: " ").dropFirst().joined(separator: " ")
            guard let (_, member) = room(name) else { throw ProbeError("No unique room matches \(name).") }
            guard !busy else { throw ProbeError("Wait for the current Sonos change to finish.") }
            selectVoiceRoom(member.id)
            return "Selected \(member.name)."
        }
        if words.hasPrefix("group "), words.components(separatedBy: " with ").count == 2 {
            let pair = String(words.dropFirst(6)).components(separatedBy: " with ")
            guard let (_, member) = room(pair[0]), let (target, _) = room(pair[1]) else { throw ProbeError("Name two available rooms.") }
            try await withChange {
                let player = try await Speaker.connect(member.location)
                guard player.id == member.id, canControlVoiceLocally else { throw ProbeError("The room connection changed.") }
                try await player.join(coordinator: target.coordinator)
            }
            await discover(force: true)
            return "Grouped \(member.name) with \(target.name)."
        }
        if words.hasPrefix("ungroup ") {
            guard let (_, member) = room(String(words.dropFirst(8))) else { throw ProbeError("Name an available room.") }
            try await withChange {
                let player = try await Speaker.connect(member.location)
                guard player.id == member.id, canControlVoiceLocally else { throw ProbeError("The room connection changed.") }
                try await player.leaveGroup()
            }
            await discover(force: true)
            return "Ungrouped \(member.name)."
        }
        if words.hasPrefix("reverse the queue") || words.hasPrefix("reverse queue") {
            let needle = words.components(separatedBy: " in ").dropFirst().joined(separator: " in ")
            guard let group = needle.isEmpty ? selected : room(needle)?.0 else { throw ProbeError("Name an available room.") }
            let fresh = try await Discovery.coordinator(for: group).snapshot(group)
            if let reason = fresh.reverseUnavailable { throw ProbeError(reason) }
            guard canControlVoiceLocally else { throw CancellationError() }
            confirmation = .reverse(fresh)
            return "Confirm reversing the queue in \(group.name)."
        }
        return nil
    }
}
