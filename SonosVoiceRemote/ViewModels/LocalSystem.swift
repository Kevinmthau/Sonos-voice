import Foundation
import Network
import Observation
import SonosLAN
import UIKit

struct SavedTrial: Identifiable, Sendable {
    let file: URL
    let group: RoomGroup
    let date: Date
    var id: URL { file }

    static func pending(in directory: URL) -> [Self] {
        struct Header: Decodable {
            let group: RoomGroup
            let captured: Date
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { file in
            guard file.pathExtension == "json", TrialFile.needsRestore(file),
                  let data = try? Data(contentsOf: file, options: .mappedIfSafe),
                  let header = try? JSONDecoder().decode(Header.self, from: data) else { return nil }
            return Self(file: file, group: header.group, date: header.captured)
        }.sorted { $0.date > $1.date }
    }
}

struct RoomPreset: Codable, Identifiable {
    let id: UUID
    let name: String
    let coordinator: String
    let members: Set<String>
}

struct PlaylistPlayback {
    let source: LocalPlaylist
    let mode: PlaylistOrder
    let nativeOrder: NativePlaylistOrder
    let fallbackTracks: [ApplePlaylistTrack]

    init(source: LocalPlaylist, mode: PlaylistOrder, tracks: [ApplePlaylistTrack], positions: [Int]) throws {
        guard positions.sorted() == Array(tracks.indices) else { throw ProbeError("The playlist order changed. Open the playlist again.") }
        self.source = source
        self.mode = mode
        fallbackTracks = positions.map { tracks[$0] }
        switch mode {
        case .original: nativeOrder = .original
        case .reverse: nativeOrder = .reverse
        case .shuffle where tracks.isEmpty: nativeOrder = .shuffle
        case .shuffle, .newest, .oldest:
            guard !tracks.isEmpty else { throw ProbeError("Load the playlist in Apple Music to use this order.") }
            nativeOrder = .matchedEntries(identifiers: tracks.map(\.identifiers), positions: positions)
        }
    }

    var fallbackMessage: String {
        guard !fallbackTracks.isEmpty else { return "" }
        let count = fallbackTracks.count
        // Count with the same rule the song-by-song load uses to leave entries out.
        let unresolved = fallbackTracks.filter { !$0.isAddressable }.count
        if unresolved == count {
            return " Apple Music could not identify these tracks. Sonos will need to open the playlist directly."
        }
        if unresolved > 0 {
            return " If Sonos cannot open the playlist, it will load the \(count - unresolved) tracks Apple Music identified in the same order and skip \(unresolved)."
        }
        return " If Sonos cannot open the playlist, it will load the \(count) tracks from Apple Music in the same order."
    }

    var displayName: String {
        switch source {
        case .favorite(let favorite): return "the Sonos favorite “\(favorite.title)”"
        case .library: return source.title
        }
    }

    /// Returns the songs left out: those Apple Music could not identify or Sonos refused, and those never sent.
    func play(on player: Speaker, file: URL, progress: @escaping PlaylistProgressHandler) async throws -> PlaylistLoadResult {
        switch source {
        case .favorite(let item):
            return try await player.playFavorite(item, order: nativeOrder, fallbackTracks: fallbackTracks, file: file, progress: progress)
        case .library(let id, let title, _, _):
            return try await player.playApplePlaylist(id, title: title, order: nativeOrder, fallbackTracks: fallbackTracks, file: file, progress: progress)
        }
    }

    /// Shuffle lets Sonos open the playlist and shuffle it, replacing the queue without saving it.
    var usesSonosShuffle: Bool { mode == .shuffle }

    /// Returns the playing state, or nil when Sonos refuses the playlist and the app should add the songs itself.
    func shuffleOnSpeaker(_ player: Speaker, snapshot: QueueSnapshot) async throws -> TransportState? {
        switch source {
        case .favorite(let item): return try await player.shuffleFavorite(item, snapshot: snapshot)
        case .library(let id, let title, _, _): return try await player.shuffleApplePlaylist(id, title: title, snapshot: snapshot)
        }
    }

    var isFavorite: Bool {
        if case .favorite = source { return true }
        return false
    }

    /// Describes what a playing playlist left out, naming up to five refused songs, or nil when nothing was left out.
    /// Songs never sent after Sonos refused several in a row are counted apart, since nobody tried them.
    static func skippedNotice(_ result: PlaylistLoadResult, playlist: String) -> String? {
        func songs(_ count: Int) -> String { count == 1 ? "1 song" : "\(count) songs" }
        var sentences: [String] = []
        let titles = result.skipped
        if !titles.isEmpty {
            let named = titles.prefix(5).map { "“\($0)”" }.joined(separator: ", ")
            let more = titles.count > 5 ? ", and \(titles.count - 5) more" : ""
            sentences.append("“\(playlist)” is playing without \(songs(titles.count)) that Apple Music or Sonos could not supply: \(named)\(more).")
        }
        if !result.notAttempted.isEmpty {
            let lead = titles.isEmpty ? "“\(playlist)” is playing, but the app stopped" : "The app stopped"
            sentences.append("\(lead) adding songs after Sonos refused \(PlaylistLoadResult.stopLimit) in a row; \(songs(result.notAttempted.count)) after that \(result.notAttempted.count == 1 ? "was" : "were") not added.")
        }
        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }
}

enum TrialRequest: Identifiable {
    case reverse(QueueSnapshot)
    case playlist(QueueSnapshot, PlaylistPlayback)
    case rearrange(QueueSnapshot, [Int])
    case observedPlaylist(QueueSnapshot, [Set<String>], [Int], String)
    case restore(SavedTrial)
    case groupedPlaylist(QueueSnapshot, Set<String>, [String], PlaylistPlayback)

    var group: RoomGroup {
        switch self {
        case .reverse(let s), .playlist(let s, _), .rearrange(let s, _), .observedPlaylist(let s, _, _, _), .groupedPlaylist(let s, _, _, _): return s.group
        case .restore(let trial): return trial.group
        }
    }
    var button: String {
        switch self {
        case .reverse: return "Reverse and Play"
        case .playlist, .observedPlaylist: return "Play Playlist"
        case .groupedPlaylist: return "Group and Play"
        case .rearrange: return "Reorder Queue"
        case .restore: return "Restore"
        }
    }
    var id: String { button + group.id }
    var message: String {
        let rooms = group.roomNames.joined(separator: ", ")
        switch self {
        case .reverse(let s): return "Save the queue, reverse all \(s.listing.items.count) tracks, and play in \(rooms) at the current volume?"
        case .playlist(let s, let playback): return playlistMessage(playback.displayName, snapshot: s, order: playback.mode) + (playback.usesSonosShuffle ? "" : playback.fallbackMessage)
        case .observedPlaylist(_, let ids, _, let title): return "Save the original queue, move the \(ids.count) tracks from \(title) to the end in the selected order, and start playback in \(rooms)?"
        case .rearrange: return "Save the original queue and apply this track order in \(rooms)?"
        case .groupedPlaylist(_, _, let names, let playback):
            return "Group \(names.joined(separator: ", ")) with \(group.name), switch those rooms to the coordinator’s playback, and start \(playback.displayName) in \(playback.mode.title.lowercased())? " + (playback.usesSonosShuffle ? "This replaces the current queue, which can't be restored." : "Restoring the queue retains the new group." + playback.fallbackMessage)
        case .restore: return "Restore the saved queue and playback in \(rooms)? A radio station may return on a different track."
        }
    }
    private func playlistMessage(_ title: String, snapshot: QueueSnapshot, order: PlaylistOrder) -> String {
        let rooms = group.roomNames.joined(separator: ", ")
        if order == .shuffle {
            return "Shuffle \(title) in \(rooms)? This replaces the current queue, which can't be restored."
        }
        var message = "Play \(title) in \(rooms) in \(order.title.lowercased())? Your previous queue is saved."
        if !snapshot.hasSelectedQueue, !snapshot.transport.source.isEmpty {
            message += " This switches the room away from its current input."
            if snapshot.transport.source.hasPrefix("x-sonosapi-radio:") {
                message += " Restoring the station may start a different track."
            }
        }
        return message
    }
}

private struct CachedMusic: Codable, Equatable {
    let title: String?
    let artist: String?
}

struct PlaylistLoadProgress {
    let group: RoomGroup
    let title: String
    let added: Int
    let total: Int
}

/// A long playlist whose remaining songs are added a window at a time as playback nears the end of the queue.
struct PendingPlaylist {
    let group: RoomGroup
    let title: String
    let next: PlaylistContinuation
}

/// The playhead shown in the scrubber. Speaker samples that still agree with this clock are ignored,
/// so a poll cannot pull the thumb backward to a whole-second timestamp.
struct PlaybackClock: Equatable {
    var elapsed: TimeInterval
    var at: Date
    var playing: Bool
    var trackURI: String
    var track: Int

    func position(at now: Date) -> TimeInterval {
        elapsed + (playing ? max(0, now.timeIntervalSince(at)) : 0)
    }

    /// `tolerance` covers Sonos reporting whole seconds while this clock keeps the fraction.
    func incorporating(elapsed reported: TimeInterval?, playing playingNow: Bool, trackURI uri: String, track: Int, now: Date, tolerance: TimeInterval = 2) -> PlaybackClock {
        if uri.isEmpty { return self }
        guard let reported else { return self }
        let sameTrack = trackURI == uri && self.track == track
        if sameTrack, playing == playingNow, abs(reported - position(at: now)) <= tolerance { return self }
        return PlaybackClock(elapsed: reported, at: now, playing: playingNow, trackURI: uri, track: track)
    }
}

@MainActor @Observable
final class LocalSystem {
    private let defaults: UserDefaults
    let session: URLSession
    private let backupDirectory: URL
    private var households: [[RoomGroup]] = []
    private(set) var groups: [RoomGroup]
    private(set) var selectedID: String
    private(set) var selectedMemberID: String
    private(set) var roomChoiceRevision = UUID()
    var voiceEnabled = true
    var canControlVoiceLocally: Bool { voiceEnabled && online && defaults.string(forKey: "voice.speakerConnection") != "cloud" }
    private(set) var snapshot: QueueSnapshot?
    private var musicCache: [String: CachedMusic]
    private(set) var states: [String: TransportState] = [:]
    private(set) var volumes: [String: Int] = [:]
    private(set) var groupVolume: Int?
    /// The stream quality the speaker reported, and the track it was reported for.
    private var quality: (trackURI: String, value: TrackQuality)?
    /// The track last asked about and when, so a source that reports no quality is asked at most every 30 seconds.
    @ObservationIgnored private var qualityAsked: (trackURI: String, at: Date)?
    private(set) var favorites: [DirectoryItem] = []
    private(set) var recoveries: [SavedTrial] = []
    private(set) var presets: [RoomPreset]
    private(set) var online = false
    private(set) var busy = false
    private(set) var playlistProgress: PlaylistLoadProgress?
    private(set) var pendingPlaylist: PendingPlaylist?
    @ObservationIgnored private var pendingPlaylistTask: Task<Void, Never>?
    /// The pause between windows of a long playlist, which lets transport and queue controls in between.
    /// How long the loader waits before adding the next window of a long playlist. A new value takes effect at once,
    /// rather than after a wait already under way.
    @ObservationIgnored var pendingPlaylistCheckInterval: Duration = .seconds(1) {
        didSet {
            guard sleepingLoader != nil, let pending = pendingPlaylist else { return }
            pendingPlaylistTask?.cancel()
            pendingPlaylistTask = nil
            sleepingLoader = nil
            keepAdding(pending)
        }
    }
    /// Set while the loader is between windows, so changing the interval never interrupts a window being added.
    @ObservationIgnored private var sleepingLoader: UUID?
    private var changingPlaylistTransport = false
    private var changingVolume = false
    @ObservationIgnored private var playlistTransportTask: Task<Void, Error>?
    private(set) var loading = false
    private(set) var playhead: PlaybackClock?
    /// A seek the speaker accepted. The next sample confirms it only when it is closer to this position than to the clock.
    private var pendingSeek: TimeInterval?
    /// The last positive duration for the current track. A transitional sample that omits it does not clear the scrubber.
    private(set) var trackDuration: Int?
    /// Unresolved art URI. It is resolved against the current coordinator, so an address change does not keep the old host.
    private var artworkPath: String?
    /// The track `artworkPath` belongs to. A later sample of that track may omit the art URI.
    private var artworkTrackURI: String?
    private var artworkTrack: Int?
    var notice: String?
    var confirmation: TrialRequest?
    var seed: String { didSet { defaults.set(seed, forKey: "localSonos.seed") } }
    private var selectionVersion = UUID()
    private var reads = 0
    private var changeVersion = 0
    @ObservationIgnored private var selectionTask: Task<Void, Never>?
    @ObservationIgnored private var discoveryTask: Task<Void, Never>?
    @ObservationIgnored private var historyTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, session: URLSession = LocalHTTP.session,
         backupDirectory: URL = URL.applicationSupportDirectory.appending(path: "Sonos Queue Trials", directoryHint: .isDirectory)) {
        self.defaults = defaults
        self.session = session
        self.backupDirectory = backupDirectory
        func decode<T: Decodable>(_ type: T.Type, key: String) -> T? {
            defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
        }
        musicCache = decode([String: CachedMusic].self, key: "localSonos.musicCache") ?? [:]
        let remembered = defaults.string(forKey: "localSonos.lastCoordinator") ?? ""
        selectedID = remembered
        let member = defaults.string(forKey: "localSonos.lastMember")
        seed = defaults.string(forKey: "localSonos.seed") ?? ""
        let cachedGroups = decode([RoomGroup].self, key: "localSonos.groups") ?? []
        groups = cachedGroups
        let rememberedGroup = cachedGroups.first { $0.coordinator.id == remembered }
        selectedMemberID = rememberedGroup?.members.first { !$0.invisible && $0.id == member }?.id ?? remembered
        presets = decode([RoomPreset].self, key: "localSonos.presets") ?? []
        reloadRecoveries()
    }

    var selected: RoomGroup? { groups.first { $0.coordinator.id == selectedID } }
    var selectedMember: RoomMember? { selected?.members.first { $0.id == selectedMemberID && !$0.invisible } }
    /// Monitoring captures one speaker. The address and membership are part of the identity so a move starts a new subscription.
    var playbackMonitorID: String {
        guard let group = selected else { return "" }
        let members = group.members.map(\.id).sorted().joined(separator: ",")
        return "\(group.coordinator.id)|\(group.coordinator.location.absoluteString)|\(members)"
    }

    func coordinator(for group: RoomGroup) async throws -> Speaker {
        try await Discovery.coordinator(for: group, session: session)
    }

    var transport: TransportState? { states[selectedID] }
    var currentItem: DirectoryItem? {
        guard let snapshot, let transport, snapshot.hasSelectedQueue, transport.source == snapshot.transport.source,
              transport.track > 0, transport.track <= snapshot.listing.items.count else { return nil }
        let item = snapshot.listing.items[transport.track - 1]
        return item.uri == transport.trackURI ? item : nil
    }
    var title: String? { displayedText(currentItem?.title, transport?.metadataTitle, cached: musicCache[selectedID]?.title) }
    var artist: String? { displayedText(currentItem?.artist, transport?.metadataArtist, cached: musicCache[selectedID]?.artist) }
    /// The quality of the selected group's current track, while the speaker reports one for it.
    var trackQuality: TrackQuality? {
        guard let quality, let transport, !transport.trackURI.isEmpty, quality.trackURI == transport.trackURI else { return nil }
        return quality.value
    }
    /// The Apple Music song ID of the selected group's current track.
    var playingSongID: String? { transport?.appleSongID }
    var isPlaying: Bool { transport?.state == "PLAYING" }
    var artwork: URL? {
        guard let artworkPath, !artworkPath.isEmpty else { return nil }
        return URL(string: artworkPath, relativeTo: selected?.coordinator.location)?.absoluteURL
    }

    /// The scrubber position. Speaker samples update `playhead` only when they disagree with this clock.
    func playheadPosition(at now: Date) -> Double {
        let value = playhead?.position(at: now) ?? 0
        guard let trackDuration, trackDuration > 0 else { return 0 }
        return min(Double(trackDuration), max(0, value))
    }

    private func displayedText(_ primary: String?, _ secondary: String?, cached: String?) -> String? {
        for candidate in [primary, secondary, cached] {
            if let candidate, !candidate.isEmpty { return candidate }
        }
        return nil
    }

    private func rememberMusic(_ state: TransportState, room: String) {
        let liveTitle = state.metadataTitle.flatMap { $0.isEmpty ? nil : $0 }
        let liveArtist = state.metadataArtist.flatMap { $0.isEmpty ? nil : $0 }
        guard liveTitle != nil || liveArtist != nil else { return }
        let summary = CachedMusic(title: liveTitle ?? musicCache[room]?.title, artist: liveArtist ?? musicCache[room]?.artist)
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
        var previousPath: String?
        for await path in changes {
            guard !Task.isCancelled else { break }
            let identity = pathIdentity(path)
            guard identity != previousPath else { continue }
            previousPath = identity
            if path.status == .satisfied {
                await discover()
            } else {
                // Keep the last playback on screen. Controls already refuse input while offline.
                online = false
                selectionVersion = UUID()
            }
        }
    }

    private func pathIdentity(_ path: NWPath) -> String {
        let status: String
        switch path.status {
        case .satisfied: status = "satisfied"
        case .unsatisfied: status = "unsatisfied"
        case .requiresConnection: status = "requires"
        @unknown default: status = "unknown"
        }
        let interfaces = path.availableInterfaces.map { "\($0.type):\($0.name)" }.sorted().joined(separator: ",")
        return "\(status)|\(interfaces)"
    }

    private func samePlaybackGroup(_ lhs: RoomGroup, _ rhs: RoomGroup) -> Bool {
        lhs.coordinator.id == rhs.coordinator.id && Set(lhs.members.map(\.id)) == Set(rhs.members.map(\.id))
    }

    private func sameEndpoints(_ lhs: RoomGroup, _ rhs: RoomGroup) -> Bool {
        let locations = Dictionary(lhs.members.map { ($0.id, $0.location) }, uniquingKeysWith: { first, _ in first })
        return lhs.members.count == rhs.members.count && rhs.members.allSatisfy { locations[$0.id] == $0.location }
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
            let found: [[RoomGroup]]
            if !host.isEmpty {
                found = try await Discovery.households(seed: Discovery.address(host), session: session)
            } else if let discovered = try? await Discovery.households(session: session) {
                found = discovered
            } else if let cached {
                let reachable = try await Discovery.households(seed: cached, session: session)
                let reachableIDs = Set(reachable.flatMap { $0 }.flatMap(\.members).map(\.id))
                found = reachable + households.filter { household in
                    !household.contains { $0.members.contains { reachableIDs.contains($0.id) } }
                }
            } else {
                throw ProbeError("No Sonos rooms found. Check Wi-Fi and Local Network access, or enter a speaker address in Rooms.")
            }
            online = true
            await applyTopology(found, reloadSelection: force)
            await refreshRooms()
        } catch {
            online = false
            selectionVersion = UUID()
            notice = error.localizedDescription
        }
    }

    func applyTopology(_ found: [[RoomGroup]], reloadSelection: Bool = false) async {
        let previous = selected
        let flat = found.flatMap { $0 }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if households != found { households = found }
        if groups != flat {
            groups = flat
            defaults.set(try? JSONEncoder().encode(groups), forKey: "localSonos.groups")
        }
        // `previous` is the group from before this topology. It must not win over a room that is still here.
        let stillHere = groups.first { $0.members.contains { $0.id == selectedMemberID && !$0.invisible } }
        let sameCoordinator = previous.flatMap { old in groups.first { $0.coordinator.id == old.coordinator.id } }
        guard let target = stillHere ?? sameCoordinator ?? groups.first else { return }
        let sameRoom = previous.map { samePlaybackGroup($0, target) && sameEndpoints($0, target) } ?? false
        if !sameRoom || snapshot == nil || reloadSelection { await select(target) }
    }

    func updateHousehold(_ current: [RoomGroup], from memberID: String) async {
        guard let index = households.firstIndex(where: { $0.contains { $0.members.contains { $0.id == memberID } } }),
              current.contains(where: { $0.members.contains { $0.id == memberID } }),
              households[index] != current else { return }
        var updated = households
        updated[index] = current
        await applyTopology(updated)
    }

    func select(_ group: RoomGroup) async {
        guard !busy else { return }
        await startSelection(group).value
    }

    func selectRoom(_ id: String) {
        guard !busy, let group = groups.first(where: { $0.members.contains { $0.id == id && !$0.invisible } }) else { return }
        roomChoiceRevision = UUID()
        selectedMemberID = id
        defaults.set(id, forKey: "localSonos.lastMember")
        if selectedID != group.coordinator.id || snapshot == nil { _ = startSelection(group) }
    }

    private func startSelection(_ group: RoomGroup) -> Task<Void, Never> {
        selectionTask?.cancel()
        let version = UUID()
        selectionVersion = version
        let previousRoom = selectedID
        selectedID = group.coordinator.id
        if !group.members.contains(where: { $0.id == selectedMemberID && !$0.invisible }) {
            selectedMemberID = selectedID
        }
        defaults.set(selectedID, forKey: "localSonos.lastCoordinator")
        defaults.set(selectedMemberID, forKey: "localSonos.lastMember")
        // Reloading the room already on screen replaces playback when the read finishes.
        // Clearing it first is what makes the art and the rows jump.
        if previousRoom != group.coordinator.id || snapshot == nil {
            snapshot = nil
            groupVolume = nil
            quality = nil
            qualityAsked = nil
            favorites = []
            playhead = nil
            pendingSeek = nil
            trackDuration = nil
            artworkPath = nil
            artworkTrackURI = nil
            artworkTrack = nil
        }
        let change = changeVersion
        let task = Task { await loadSelection(group, version: version, change: change) }
        selectionTask = task
        return task
    }

    private func loadSelection(_ group: RoomGroup, version: UUID, change: Int) async {
        do {
            let player = try await coordinator(for: group)
            async let captured = player.snapshot(group)
            async let favoriteList = player.applePlaylistFavorites()
            async let volume = player.volume(group: true)
            let contents = try? await favoriteList
            guard version == selectionVersion else { return }
            if let contents { favorites = contents }
            let latest = try await captured
            guard version == selectionVersion, change == changeVersion else { return }
            snapshot = latest
            adopt(latest.transport)
            let level = try? await volume
            guard version == selectionVersion, change == changeVersion else { return }
            if let level { groupVolume = level }
            refreshQuality(player, live: latest.transport, version: version)
        } catch { if version == selectionVersion, change == changeVersion { notice = error.localizedDescription } }
    }

    func refreshRooms() async {
        guard online, !busy else { return }
        let change = changeVersion
        let session = self.session
        let current = groups
        await withTaskGroup(of: (String, TransportState?, Int?).self) { work in
            for group in current {
                for room in group.members where !room.invisible {
                    work.addTask {
                        guard let player = try? await Speaker.connect(room.location, session: session), player.id == room.id else { return (room.id, nil, nil) }
                        async let volume = player.volume()
                        let state = room.id == group.coordinator.id ? try? await player.transport() : nil
                        return (room.id, state, try? await volume)
                    }
                }
            }
            for await (id, state, volume) in work {
                guard online, groups == current, changeVersion == change else { continue }
                // The selected room's playhead belongs to monitor(). A second writer snaps the scrubber.
                if let state, id != selectedID {
                    states[id] = state
                    rememberMusic(state, room: id)
                }
                if let volume, volumes[id] != volume { volumes[id] = volume }
            }
        }
    }

    func monitor() async {
        guard online, let group = selected, let player = try? await coordinator(for: group) else { return }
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
                    await self.updateSelected(player, group: group, pollPlayback: true)
                }
            }
            await tasks.waitForAll()
        }
    }

    private func updateSelected(_ player: Speaker, group: RoomGroup, pollPlayback: Bool = false) async {
        guard online, group.coordinator.id == selectedID else { return }
        if busy {
            if pollPlayback, !changingPlaylistTransport, playlistProgress?.group.coordinator.id == player.id {
                let change = changeVersion
                let sequence = reads
                if let live = try? await player.transport(), online, !changingPlaylistTransport,
                   change == changeVersion, sequence == reads, playlistProgress?.group.coordinator.id == player.id {
                    publish(live, in: player.id)
                }
            }
            return
        }
        reads += 1
        let sequence = reads
        let version = selectionVersion
        do {
            let topology = try await player.groups()
            guard !Task.isCancelled, !busy, version == selectionVersion, sequence == reads else { return }
            await updateHousehold(topology, from: player.id)
            guard version == selectionVersion, sequence == reads, selected?.coordinator.id == group.coordinator.id else { return }
            let live = try await player.transport()
            let level = try? await player.volume(group: true)
            let revision = try await player.queueRevision()
            guard !Task.isCancelled, version == selectionVersion, sequence == reads, !busy else { return }
            if let level { groupVolume = level }
            adopt(live)
            refreshQuality(player, live: live, version: version)
            if let updated = snapshot?.updatingTransport(live, queueRevision: revision) {
                snapshot = updated
                showArtwork(for: live)
            } else {
                let fresh = try await player.snapshot(group)
                if !Task.isCancelled, selectionVersion == version, sequence == reads, !busy {
                    snapshot = fresh
                    showArtwork(for: live)
                }
            }
        } catch {
            if !Task.isCancelled, version == selectionVersion, sequence == reads, !busy { await discover(force: true) }
        }
    }

    /// Reads the stream quality once per track, in the background so playback updates never wait for it.
    /// Older players and some sources report none.
    private func refreshQuality(_ player: Speaker, live: TransportState, version: UUID) {
        guard !live.trackURI.isEmpty else { return }
        if let quality, quality.trackURI == live.trackURI { return }
        if let asked = qualityAsked, asked.trackURI == live.trackURI, Date().timeIntervalSince(asked.at) < 30 { return }
        qualityAsked = (live.trackURI, Date())
        Task {
            let found = try? await player.trackQuality(trackURI: live.trackURI)
            guard version == selectionVersion, player.id == selectedID, states[selectedID]?.trackURI == live.trackURI else { return }
            quality = found.map { (live.trackURI, $0) }
        }
    }

    /// Plays an Apple Music station in the selected group. The queue stays as it was.
    func playStation(_ station: AppleStationID, title: String) async {
        guard let group = selected else { notice = "Choose an available Sonos room first."; return }
        guard pendingPlaylist?.group.coordinator.id != group.coordinator.id else {
            notice = "Wait until \(pendingPlaylist?.title ?? "the playlist") finishes loading, then start the station."
            return
        }
        await run { try await coordinator(for: group).playAppleStation(station, title: title, group: group) }
        if let player = try? await coordinator(for: group) { await updateSelected(player, group: group) }
    }

    func withChange<T>(mutatesSpeaker: Bool = true, _ action: () async throws -> T) async throws -> T {
        guard !busy else { throw ProbeError("Wait for the current Sonos change to finish.") }
        if mutatesSpeaker {
            changeVersion += 1
            reads += 1
        }
        busy = true
        defer { busy = false }
        return try await action()
    }

    /// Volume uses rendering control, not the queue, so it may run while a playlist loads or another change is under way.
    func withVolumeChange<T>(_ action: () async throws -> T) async throws -> T {
        guard !changingVolume else { throw ProbeError("Wait for the current volume change to finish.") }
        reads += 1
        changingVolume = true
        defer { changingVolume = false }
        return try await action()
    }

    func run(mutatesSpeaker: Bool = true, _ action: () async throws -> Void) async {
        do { try await withChange(mutatesSpeaker: mutatesSpeaker, action) } catch { notice = error.localizedDescription }
    }

    func prepare(_ make: (QueueSnapshot) throws -> TrialRequest) async {
        await prepareRequest { _, snapshot in try make(snapshot) }
    }

    private func prepareRequest(_ make: (Speaker, QueueSnapshot) async throws -> TrialRequest) async {
        guard let roomID = selectedMember?.id else { notice = "Choose an available Sonos room first."; return }
        if !online { await discover(force: true) }
        guard online else { return }
        guard selectedMemberID == roomID, let group = selected else { notice = "The room went offline. Choose an available room."; return }
        await run(mutatesSpeaker: false) {
            let player = try await coordinator(for: group)
            let fresh = try await player.snapshot(group)
            let request = try await make(player, fresh)
            guard online, selected == group, selectedMemberID == roomID else {
                throw ProbeError("The selected room changed. Choose a room and try again.")
            }
            snapshot = fresh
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

    func preparePlaylist(title: String, musicID: String, playlistIDs: Set<String>, tracks: [ApplePlaylistTrack],
                         positions: [Int], order: PlaylistOrder, preferredFavorite: DirectoryItem? = nil,
                         uniqueLibraryTitle: Bool = false) async {
        await prepareRequest { player, snapshot in
            func request(_ source: LocalPlaylist) throws -> TrialRequest {
                .playlist(snapshot, try PlaylistPlayback(source: source, mode: order, tracks: tracks, positions: positions))
            }
            let currentFavorites = try await player.applePlaylistFavorites()
            if let preferredFavorite {
                if let exact = currentFavorites.first(where: { $0.id == preferredFavorite.id && $0.identity == preferredFavorite.identity }) {
                    return try request(.favorite(exact))
                }
                // A favorite from another household can be matched by its provider ID.
                // An opaque URI belongs to the speaker that advertised it.
                guard let id = preferredFavorite.applePlaylistID, playlistIDs.contains(id) else {
                    throw ProbeError("This saved favorite is unavailable in \(snapshot.group.name). Choose a favorite for this room or open the playlist in your Apple Music library.")
                }
            }
            let matches: [DirectoryItem]
            if uniqueLibraryTitle, !playlistIDs.contains(where: { ApplePlaylistID($0) != nil }) {
                matches = currentFavorites.filter { $0.title.localizedCaseInsensitiveCompare(title) == .orderedSame }
            } else {
                matches = currentFavorites.filter { $0.applePlaylistID.map(playlistIDs.contains) == true }
            }
            if matches.count > 1 { throw ProbeError("This playlist is saved more than once in Sonos. Choose the favorite for the Apple Music account you want.") }
            if let favorite = matches.first { return try request(.favorite(favorite)) }
            let entries = tracks.map(\.identifiers)
            if snapshot.observedSlots(for: entries) != nil, positions.count == entries.count {
                return .observedPlaylist(snapshot, entries, positions, title)
            }
            if let reference = LocalPlaylist.library(title: title, musicID: musicID, identifiers: playlistIDs) {
                return try request(reference)
            }
            throw ProbeError("Apple Music did not supply a Sonos playlist reference. Save this playlist to Sonos Favorites and refresh Music.")
        }
    }

    func execute(_ request: TrialRequest) async {
        await run {
            // Any new queue change replaces a playlist still being added.
            stopAddingPlaylist()
            // Pruning holds the history directory lock. Serialize it with new queue transactions.
            await historyTask?.value
            defer { reloadRecoveries() }
            // Large playlists can take longer to enqueue than the phone's auto-lock interval.
            UIApplication.shared.isIdleTimerDisabled = true
            // Stay awake while the rest of a long playlist is still being added.
            defer { UIApplication.shared.isIdleTimerDisabled = pendingPlaylist != nil }
            let player = try await coordinator(for: request.group)
            switch request {
            case let .reverse(s): try await player.reverse(file: save(s))
            case let .playlist(s, playback): try await play(playback, on: player, from: s)
            case let .observedPlaylist(s, ids, positions, _): try await player.playObservedPlaylist(identifiers: ids, positions: positions, file: save(s))
            case let .rearrange(s, positions): try await player.rearrange(file: save(s), positions: positions)
            case let .restore(trial): try await player.restore(file: trial.file)
            case let .groupedPlaylist(before, members, _, playback):
                let current = try await player.snapshot(before.group)
                if let reason = current.playlistTrialUnavailable { throw ProbeError(reason) }
                guard current.listing.updateID == before.listing.updateID, current.transport.source == before.transport.source,
                      current.transport.state == before.transport.state else { throw ProbeError("The coordinator changed since confirmation.") }
                try await configureGroup(before.group, members: members)
                guard let grouped = try await player.groups().first(where: { $0.coordinator.id == before.group.coordinator.id }) else {
                    throw ProbeError("The new group is unavailable.")
                }
                let fresh = try await player.snapshot(grouped)
                try await play(playback, on: player, from: fresh)
            }
        }
        await historyTask?.value
        if case .groupedPlaylist = request { await discover(force: true); return }
        if let selected { await select(selected) }
        await refreshRooms()
    }

    private func play(_ playback: PlaylistPlayback, on player: Speaker, from confirmed: QueueSnapshot) async throws {
        let title = playback.source.title
        let group = confirmed.group
        var saved = confirmed
        if playback.usesSonosShuffle {
            if let state = try await playback.shuffleOnSpeaker(player, snapshot: confirmed) {
                publish(state, in: group.coordinator.id)
                return
            }
            // Sonos refused the playlist. Add the songs in the app's shuffle instead, from the room as it is now.
            saved = try await player.snapshot(group)
        }
        let result: PlaylistLoadResult
        do {
            result = try await playback.play(on: player, file: save(saved)) { added, total, initial in
                await self.updateProgress(group: group, title: title, added: added, total: total, initial: initial)
            }
        } catch {
            playlistProgress = nil
            _ = await playlistTransportTask?.result
            if let rejected = error as? PlaylistRejectedError {
                throw ProbeError(AppleMusicLibrary.rejectionMessage(title: title, rejection: rejected, fromFavorite: playback.isFavorite))
            }
            throw error
        }
        // Finish a listener's last pause/resume before releasing the queue for a new operation.
        _ = await playlistTransportTask?.result
        playlistProgress = nil
        if let message = PlaylistPlayback.skippedNotice(result, playlist: title) { notice = message }
        if let next = result.continuation { keepAdding(PendingPlaylist(group: group, title: title, next: next)) }
    }

    private func keepAdding(_ pending: PendingPlaylist) {
        pendingPlaylist = pending
        UIApplication.shared.isIdleTimerDisabled = true
        guard pendingPlaylistTask == nil else { return }
        pendingPlaylistTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.pendingPlaylistCheckInterval else { return }
                let wait = UUID()
                self?.sleepingLoader = wait
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, self.sleepingLoader == wait else { return }
                self.sleepingLoader = nil
                guard let pending = self.pendingPlaylist else { return }
                await self.addNextWindow(pending)
            }
        }
    }

    func stopAddingPlaylist() {
        pendingPlaylistTask?.cancel()
        pendingPlaylistTask = nil
        sleepingLoader = nil
        guard pendingPlaylist != nil else { return }
        pendingPlaylist = nil
        // A queue change that replaces the playlist keeps the screen awake until it finishes.
        if !busy { UIApplication.shared.isIdleTimerDisabled = false }
    }

    /// Adds the next window, releasing the queue lock in between so controls stay usable.
    /// Tries again on the next tick while another change is under way or the room cannot be reached.
    private func addNextWindow(_ pending: PendingPlaylist) async {
        guard online, !busy, let player = try? await coordinator(for: pending.group),
              let live = try? await player.transport(), pendingPlaylist?.next == pending.next, !busy else { return }
        guard live.source == "x-rincon-queue:\(player.id)#0" else {
            // The room is playing something else, so the playlist is over.
            stopAddingPlaylist()
            return
        }
        do {
            let result = try await withChange {
                defer { playlistProgress = nil }
                let result = try await player.continuePlaylist(pending.next) { added, total, _ in
                    await self.updateProgress(group: pending.group, title: pending.title, added: added, total: total, initial: nil)
                }
                _ = await playlistTransportTask?.result
                return result
            }
            guard pendingPlaylist?.next == pending.next else { return }
            if let next = result.continuation {
                pendingPlaylist = PendingPlaylist(group: pending.group, title: pending.title, next: next)
            } else {
                stopAddingPlaylist()
            }
            if let message = PlaylistPlayback.skippedNotice(result, playlist: pending.title) { notice = message }
        } catch {
            guard pendingPlaylist?.next == pending.next else { return }
            stopAddingPlaylist()
            notice = "Stopped adding the rest of “\(pending.title)”. \(error.localizedDescription)"
        }
    }

    private func updateProgress(group: RoomGroup, title: String, added: Int, total: Int, initial: TransportState?) {
        playlistProgress = PlaylistLoadProgress(group: group, title: title, added: added, total: total)
        if let initial {
            if selectedID == group.coordinator.id { snapshot = nil }
            publish(initial, in: group.coordinator.id)
        }
    }

    private func publish(_ live: TransportState, in roomID: String) {
        guard roomID == selectedID else {
            states[roomID] = live
            rememberMusic(live, room: roomID)
            return
        }
        adopt(live)
    }

    /// Stores a transport sample without moving the visible playhead when the sample still matches it.
    private func adopt(_ live: TransportState, now: Date = Date()) {
        states[selectedID] = live
        rememberMusic(live, room: selectedID)
        guard !live.trackURI.isEmpty else { return }
        let reportedDuration = TransportState.seconds(live.duration) ?? 0
        let sameTrack = playhead?.trackURI == live.trackURI && playhead?.track == live.track
        if sameTrack {
            if reportedDuration > 0 { trackDuration = reportedDuration }
        } else {
            trackDuration = reportedDuration > 0 ? reportedDuration : nil
        }
        let reported = TransportState.seconds(live.elapsed).map(TimeInterval.init)
        let playing = live.state == "PLAYING"
        if reconcilePendingSeek(reported, playing: playing, trackURI: live.trackURI, track: live.track, sameTrack: sameTrack, now: now) {
            showArtwork(for: live)
            return
        }
        if let existing = playhead {
            let next = existing.incorporating(elapsed: reported, playing: playing, trackURI: live.trackURI, track: live.track, now: now)
            if playhead != next { playhead = next }
        } else if let reported {
            playhead = PlaybackClock(elapsed: reported, at: now, playing: playing, trackURI: live.trackURI, track: live.track)
        }
        showArtwork(for: live)
    }

    /// Keeps a seek in place while the speaker is still reporting the position that seek left.
    /// Returns true when this sample should not also move the clock.
    private func reconcilePendingSeek(_ reported: TimeInterval?, playing: Bool, trackURI: String, track: Int, sameTrack: Bool, now: Date) -> Bool {
        guard let pendingSeek else { return false }
        guard sameTrack else {
            self.pendingSeek = nil
            return false
        }
        guard let reported else { return false }
        let seekGap = abs(reported - pendingSeek)
        let clockGap = playhead.map { abs(reported - $0.position(at: now)) } ?? .greatestFiniteMagnitude
        if seekGap <= 2, seekGap < clockGap {
            self.pendingSeek = nil
            playhead = PlaybackClock(elapsed: reported, at: now, playing: playing, trackURI: trackURI, track: track)
            return true
        }
        guard clockGap <= 2 else {
            self.pendingSeek = nil
            return false
        }
        if let existing = playhead, existing.playing != playing {
            playhead = PlaybackClock(elapsed: existing.position(at: now), at: now, playing: playing, trackURI: trackURI, track: track)
        }
        return true
    }

    private func showArtwork(for live: TransportState) {
        guard !live.trackURI.isEmpty else { return }
        let art = [currentItem?.artwork, live.metadataArtwork].compactMap { $0 }.first { !$0.isEmpty }
        let sameTrack = artworkTrackURI == live.trackURI && artworkTrack == live.track
        guard let art else {
            // An incomplete sample of the track on screen keeps its cover. A different track without art does not.
            guard !sameTrack else { return }
            artworkPath = nil
            artworkTrackURI = live.trackURI
            artworkTrack = live.track
            return
        }
        if artworkPath != art { artworkPath = art }
        artworkTrackURI = live.trackURI
        artworkTrack = live.track
    }

    func canTogglePlayback(in roomID: String) -> Bool {
        guard online, !changingPlaylistTransport else { return false }
        if !busy { return true }
        guard let progress = playlistProgress, progress.group.coordinator.id == roomID else { return false }
        return progress.added < progress.total && states[roomID]?.source == "x-rincon-queue:\(roomID)#0"
    }

    func control(_ command: TransportCommand, in group: RoomGroup, enabled: @escaping @MainActor () -> Bool = { true }) async throws {
        guard busy, let progress = playlistProgress, progress.added < progress.total, progress.group.coordinator.id == group.coordinator.id,
              command == .play || command == .pause else {
            try await withChange {
                let player = try await coordinator(for: group)
                guard enabled() else { throw CancellationError() }
                try await player.control(command, group: group)
            }
            return
        }
        guard !changingPlaylistTransport else { throw ProbeError("Wait for the current playback command to finish.") }
        reads += 1
        changingPlaylistTransport = true
        defer { changingPlaylistTransport = false; playlistTransportTask = nil }
        let task = Task {
            let player = try await coordinator(for: progress.group)
            let live = try await player.transport()
            guard online, playlistProgress?.group == progress.group, enabled() else { throw CancellationError() }
            guard live.source == "x-rincon-queue:\(player.id)#0" else { throw ProbeError("The room switched away from this playlist.") }
            try await player.control(command, group: progress.group)
            publish(try await player.transport(), in: player.id)
        }
        playlistTransportTask = task
        try await task.value
    }

    func send(_ command: TransportCommand) async {
        guard let group = selected else { return }
        do { try await control(command, in: group) }
        catch { notice = error.localizedDescription }
        guard !busy else { return }
        if let player = try? await coordinator(for: group) { await updateSelected(player, group: group) }
    }

    func volume(_ level: Int, room: RoomMember? = nil) async {
        guard let group = selected else { return }
        do { try await withVolumeChange {
            if let room {
                let speaker = try await Speaker.connect(room.location, session: session)
                guard speaker.id == room.id else { throw ProbeError("The room address changed.") }
                try await speaker.changeVolume(level)
                volumes[room.id] = try await speaker.volume()
            } else {
                let player = try await coordinator(for: group)
                try await player.changeVolume(level, group: group)
                groupVolume = try await player.volume(group: true)
            }
        } } catch { notice = error.localizedDescription }
    }

    func seek(_ seconds: Int) async {
        guard let group = selected else { return }
        do {
            try await withChange { try await coordinator(for: group).seek(seconds: seconds, group: group) }
            pendingSeek = TimeInterval(seconds)
        } catch {
            notice = error.localizedDescription
        }
        if let player = try? await coordinator(for: group) { await updateSelected(player, group: group) }
    }

    func savePreset(name: String, group: RoomGroup) {
        presets.append(RoomPreset(id: UUID(), name: name, coordinator: group.coordinator.id,
                                 members: Set(group.members.filter { !$0.invisible }.map(\.id))))
        defaults.set(try? JSONEncoder().encode(presets), forKey: "localSonos.presets")
    }

    func household(of group: RoomGroup) -> [RoomGroup] {
        households.first { $0.contains(group) } ?? [group]
    }

    func configureGroup(_ group: RoomGroup, members: Set<String>) async throws {
        guard groups.contains(group) else { throw ProbeError("The group changed. Refresh Rooms and try again.") }
        let plan = try GroupConfiguration(groups: household(of: group), coordinator: group.coordinator.id, members: members)
        try await coordinator(for: group).apply(plan)
    }

    func applyPreset(_ plan: GroupConfiguration) async {
        await run {
            let player = try await Speaker.connect(plan.leader.location, session: session)
            try await player.apply(plan)
        }
        await discover(force: true)
    }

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
        let directory = backupDirectory
        let scan = Task.detached(priority: .utility) {
            try? TrialFile.pruneCompleted(in: directory, before: Date().addingTimeInterval(-7 * 24 * 3600))
            return SavedTrial.pending(in: directory)
        }
        historyTask = Task { [weak self] in
            let pending = await scan.value
            self?.recoveries = pending
        }
    }
}

extension LocalSystem {
    /// Removes one track (1-based) from the selected group's queue, then reloads the queue.
    func removeTrack(_ track: Int, from snapshot: QueueSnapshot) async {
        guard pendingPlaylist?.group.coordinator.id != snapshot.group.coordinator.id else {
            notice = "Wait until \(pendingPlaylist?.title ?? "the playlist") finishes loading, then edit the queue."
            return
        }
        await run { try await coordinator(for: snapshot.group).removeTrack(track, from: snapshot) }
        if let group = selected, let player = try? await coordinator(for: group) { await updateSelected(player, group: group) }
    }

    func playTrack(_ track: Int, from snapshot: QueueSnapshot) async {
        await run { try await coordinator(for: snapshot.group).playTrack(track, from: snapshot) }
        if let group = selected, let player = try? await coordinator(for: group) { await updateSelected(player, group: group) }
    }
}

extension LocalSystem {
    private func normalized(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    func appleVoicePlaylist(_ query: String, roomID: String?, everywhere: Bool = false,
                            libraryEntries: (LocalPlaylist) async throws -> [(track: ApplePlaylistTrack, date: Date?)] = { item in
                                let songs = try await AppleMusicLibrary.playbackSongs(for: item)
                                return songs.map { (track: $0.track, date: $0.added) }
                            },
                            libraryPlaylists: () async throws -> [LocalPlaylist] = { try await AppleMusicLibrary.voicePlaylists() }) async throws -> SonosCommandResult {
        guard canControlVoiceLocally else { throw SonosControllerError.noRoomSelected }
        let id = roomID ?? selectedID
        guard let group = groups.first(where: { $0.members.contains { $0.id == id && !$0.invisible } }) else {
            throw SonosControllerError.noRoomSelected
        }
        let player = try await coordinator(for: group)
        let favorites = try await player.applePlaylistFavorites().map(LocalPlaylist.favorite)
        let spoken = normalized(query)
        let endings: [(PlaylistOrder, [String])] = [
            (.reverse, ["in reverse order", "in reverse", "reverse order"]),
            (.original, ["in original order", "original order"]),
            (.newest, ["newest first", "newest"]), (.oldest, ["oldest first", "oldest"]),
            (.shuffle, ["on shuffle", "in shuffle order", "shuffled", "shuffle"])
        ]
        var candidates: [(String, PlaylistOrder?)] = [(spoken, nil)]
        for (mode, phrases) in endings {
            if let suffix = phrases.first(where: { spoken.hasSuffix(" " + $0) }) {
                candidates.append((String(spoken.dropLast(suffix.count + 1)), mode))
                break
            }
        }
        func resolve(_ options: [LocalPlaylist], wholeWords: Bool) throws -> (LocalPlaylist, PlaylistOrder?)? {
            for (title, mode) in candidates {
                var names = [title]
                if let prefix = ["the playlist ", "playlist "].first(where: title.hasPrefix) {
                    names.append(String(title.dropFirst(prefix.count)))
                }
                for name in names {
                    guard !name.isEmpty else { continue }
                    let matches = options.filter {
                        let title = normalized($0.title)
                        return wholeWords ? (" " + title + " ").contains(" " + name + " ") : title == name
                    }
                    // Preserve separate Sonos accounts, but count a favorite and its verified library counterpart once.
                    let favoriteIDs = matches.reduce(into: Set<String>()) { ids, item in
                        if case .favorite = item { ids.formUnion(item.providerIDs) }
                    }
                    let hits = matches.filter { item in
                        if case .library = item { return item.providerIDs.isDisjoint(with: favoriteIDs) }
                        return true
                    }
                    if hits.count > 1 { throw ProbeError("Several playlists have that name. Choose one in Music.") }
                    if let item = hits.first { return (item, mode) }
                }
            }
            return nil
        }
        var options = favorites
        var libraryError: Error?
        do {
            options += try await libraryPlaylists()
        } catch {
            try Task.checkCancellation()
            libraryError = error
        }
        let match = try resolve(options, wholeWords: false) ?? resolve(options, wholeWords: true)
        guard let (item, requestedOrder) = match else {
            if let libraryError { throw libraryError }
            throw ProbeError("Choose a playlist in Music. Connect Apple Music there to include personal playlists, or save one to Sonos Favorites.")
        }
        let stored = defaults.string(forKey: "localSonos.playlist.sort.\(item.sortKey)")
        let mode = requestedOrder ?? stored.flatMap(PlaylistOrder.init(rawValue:)) ?? .reverse
        let entries: [(track: ApplePlaylistTrack, date: Date?)]
        do {
            entries = try await libraryEntries(item)
        } catch {
            try Task.checkCancellation()
            // A date order needs every song's added date. The reader's own message may offer to let Sonos
            // open the playlist instead, which a date order cannot use, so explain the order's need here.
            if mode == .newest || mode == .oldest {
                throw ProbeError("The app could not read when the songs in “\(item.title)” were added, so it cannot play them \(mode == .newest ? "newest" : "oldest") first. Try another order, or open the playlist in Music.")
            }
            entries = []
        }
        let positions = try mode.indices(dates: entries.map(\.date))
        let playback = try PlaylistPlayback(source: item, mode: mode, tracks: entries.map(\.track), positions: positions)
        let fresh = try await player.snapshot(group)
        if let reason = fresh.playlistTrialUnavailable { throw ProbeError(reason) }
        if everywhere {
            let members = try await player.groups().flatMap(\.members).filter { !$0.invisible }
            guard canControlVoiceLocally else { throw CancellationError() }
            confirmation = .groupedPlaylist(fresh, Set(members.map(\.id)), members.map(\.name).sorted(), playback)
        } else {
            guard canControlVoiceLocally else { throw CancellationError() }
            confirmation = .playlist(fresh, playback)
        }
        return SonosCommandResult(message: "Confirm \(item.title) in \(group.name).", updatedRooms: [])
    }

    func specificVoiceCommand(_ text: String, selectedPlayerID: String?) async throws -> String? {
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
            selectRoom(member.id)
            return "Selected \(member.name)."
        }
        if words.hasPrefix("group "), words.components(separatedBy: " with ").count == 2 {
            let pair = String(words.dropFirst(6)).components(separatedBy: " with ")
            guard let (_, member) = room(pair[0]), let (target, _) = room(pair[1]) else { throw ProbeError("Name two available rooms.") }
            try await withChange {
                let player = try await Speaker.connect(member.location, session: session)
                guard player.id == member.id, canControlVoiceLocally else { throw ProbeError("The room connection changed.") }
                try await player.join(coordinator: target.coordinator)
            }
            await discover(force: true)
            return "Grouped \(member.name) with \(target.name)."
        }
        if words.hasPrefix("ungroup ") {
            guard let (_, member) = room(String(words.dropFirst(8))) else { throw ProbeError("Name an available room.") }
            try await withChange {
                let player = try await Speaker.connect(member.location, session: session)
                guard player.id == member.id, canControlVoiceLocally else { throw ProbeError("The room connection changed.") }
                try await player.leaveGroup()
            }
            await discover(force: true)
            return "Ungrouped \(member.name)."
        }
        if words.hasPrefix("reverse the queue") || words.hasPrefix("reverse queue") {
            let needle = words.components(separatedBy: " in ").dropFirst().joined(separator: " in ")
            let voiceGroup = groups.first { $0.members.contains { !$0.invisible && $0.id == selectedPlayerID } }
            guard let group = needle.isEmpty ? voiceGroup : room(needle)?.0 else { throw ProbeError("Name an available room.") }
            let fresh = try await coordinator(for: group).snapshot(group)
            if let reason = fresh.reverseUnavailable { throw ProbeError(reason) }
            guard canControlVoiceLocally else { throw CancellationError() }
            confirmation = .reverse(fresh)
            return "Confirm reversing the queue in \(group.name)."
        }
        return nil
    }
}
