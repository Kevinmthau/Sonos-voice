import Foundation
import Observation
import SonosLAN

/// The state behind the one screen: the rooms and which of them are chosen, the presets, the saved music,
/// and what the chosen rooms are playing.
///
/// The chosen rooms are kept as one Sonos group. Checking a room adds it to the group, unchecking a room
/// takes it out, and saved music always plays on the whole group.
@MainActor @Observable
final class Remote {
    enum Phase: Equatable { case searching, ready, unreachable(String) }

    private(set) var phase = Phase.searching
    private(set) var rooms: [RoomMember] = []
    private(set) var selection: Set<String>
    private(set) var volumes: [String: Int] = [:]
    private(set) var groupVolume: Int?
    private(set) var nowPlaying: NowPlaying?
    private(set) var presets: [Preset]
    private(set) var saved: [SavedItem]
    /// The saved item being started, and how far a song-by-song load has got.
    private(set) var starting: SavedItem.ID?
    private(set) var loading: String?
    /// The song a station is being made from, while it is.
    private(set) var creatingStation: String?
    /// The station last made from a song and played, so it can be saved.
    private(set) var createdStation: SavedItem?
    /// A message for the listener, shown as an alert.
    var notice: String?
    /// An address to find the speakers by when the network search finds none.
    var speakerAddress: String { didSet { defaults.set(speakerAddress, forKey: Key.address) } }

    /// Whether the chosen rooms are still being grouped.
    var roomsBusy: Bool { needsRegroup || regroupWork != nil }
    var selectedRooms: [RoomMember] { rooms.filter { selection.contains($0.id) } }
    var activePreset: Preset.ID? { presets.first { Set($0.rooms) == selection }?.id }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let discover: (URL?) async throws -> [RoomGroup]
    /// Reads a playlist's songs from Apple Music: to start a long playlist quickly, and for when Sonos will
    /// not open the playlist itself.
    @ObservationIgnored var songs: @Sendable (SavedItem) async throws -> [ApplePlaylistTrack] = { try await PlaylistSongs.tracks(for: $0) }
    /// Finds the station Apple Music makes from a song.
    @ObservationIgnored var songStation: @Sendable (AppleSongReference) async throws -> SavedItem = { try await SongStation.item(for: $0) }
    /// The coordinator of the chosen rooms' group.
    @ObservationIgnored private var leaderID: String?
    @ObservationIgnored private var speakers: [String: Speaker] = [:]
    @ObservationIgnored private var failures = 0
    /// Whether the speaker is adding a playlist in one request, behind its first song.
    @ObservationIgnored private var addingInOneGo = false
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var needsRegroup = false
    @ObservationIgnored private var regroupDelay: Task<Void, Never>?
    @ObservationIgnored private var regroupWork: Task<Bool, Never>?
    @ObservationIgnored private var presetVolumes: [String: Int]?
    @ObservationIgnored private var playTask: Task<Void, Never>?
    /// The coordinator a playlist is being added to, while it is.
    @ObservationIgnored private var loadingOn: String?
    /// Counts regroups, so a speaker reading taken before one can be told apart from one taken after.
    @ObservationIgnored private var regroups = 0
    @ObservationIgnored private var volumeQueue: [String: Int] = [:]
    @ObservationIgnored private var volumeSenders: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var volumeHold: [String: Date] = [:]
    @ObservationIgnored private let live: Bool

    private enum Key {
        static let presets = "remote.presets", saved = "remote.saved", leader = "remote.leader"
        static let selection = "remote.selection", rooms = "remote.rooms", address = "remote.address"
        static let groupVolume = "group"
        static let playlistLengths = "remote.playlistLengths"
    }

    /// A preset as the earlier version of the app stored it.
    private struct EarlierPreset: Decodable {
        let id: UUID
        let name: String
        let members: Set<String>
    }

    init(defaults: UserDefaults = .standard, session: URLSession = LocalHTTP.session, live: Bool = true,
         discover: ((URL?) async throws -> [RoomGroup])? = nil) {
        self.defaults = defaults
        self.session = session
        self.live = live
        self.discover = discover ?? { try await Discovery.groups(seed: $0, session: session) }
        func stored<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
            defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
        }
        presets = stored([Preset].self, Key.presets)
            ?? stored([EarlierPreset].self, "localSonos.presets")?.map { Preset(id: $0.id, name: $0.name, rooms: $0.members.sorted()) } ?? []
        saved = stored([SavedItem].self, Key.saved) ?? []
        selection = Set(defaults.stringArray(forKey: Key.selection) ?? [])
        leaderID = defaults.string(forKey: Key.leader) ?? defaults.string(forKey: "localSonos.lastCoordinator")
        speakerAddress = defaults.string(forKey: Key.address) ?? defaults.string(forKey: "localSonos.seed") ?? ""
        rooms = stored([RoomMember].self, Key.rooms) ?? []
    }

    private func save() {
        func store<T: Encodable>(_ value: T, _ key: String) { defaults.set(try? JSONEncoder().encode(value), forKey: key) }
        store(presets, Key.presets)
        store(saved, Key.saved)
        store(rooms, Key.rooms)
        defaults.set(selection.sorted(), forKey: Key.selection)
        defaults.set(leaderID, forKey: Key.leader)
        // Lengths are kept only for playlists that are still saved.
        if let lengths = defaults.dictionary(forKey: Key.playlistLengths) {
            let kept = Set(saved.map(\.id))
            defaults.set(lengths.filter { kept.contains($0.key) }, forKey: Key.playlistLengths)
        }
    }

    // MARK: Finding the speakers

    /// Keeps the screen current while the app is in front.
    func activate() {
        guard live, polling == nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(self?.phase == .ready ? 4 : 8))
            }
        }
    }

    func deactivate() {
        polling?.cancel()
        polling = nil
    }

    func retry() async {
        phase = rooms.isEmpty ? .searching : phase
        failures = 2
        await refresh()
    }

    func refresh() async {
        guard live, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let generation = regroups
        do {
            adopt(try await topology(), current: generation == regroups)
        } catch {
            speakers = [:]
            failures += 1
            // One missed reply is not worth a warning. Keep showing the rooms and ask again.
            if phase != .ready || failures > 2 { phase = .unreachable(error.localizedDescription) }
            return
        }
        failures = 0
        phase = .ready
        await refreshPlayback()
    }

    /// Any speaker reports the whole household, so ask one already known before searching the network.
    private func topology() async throws -> [RoomGroup] {
        let known = rooms.first { $0.id == leaderID } ?? rooms.first
        if let known, let found = try? await speaker(for: known).groups(), !found.isEmpty { return found }
        speakers = [:]
        let address = speakerAddress.trimmingCharacters(in: .whitespaces)
        return try await discover(address.isEmpty ? nil : Discovery.address(address))
    }

    /// `current` is false when the rooms were regrouped while the reading was taken, so it may show a half-made group.
    private func adopt(_ found: [RoomGroup], current: Bool) {
        rooms = found.flatMap(\.rooms).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        // While the listener's own choice is being applied, the speakers do not yet show it.
        guard current, !roomsBusy else { return }
        if let group = found.first(where: { group in group.members.contains { $0.id == leaderID } }) {
            // Follow changes made elsewhere, such as in the Sonos app.
            leaderID = group.coordinator.id
            selection = Set(group.rooms.map(\.id))
        } else {
            leaderID = nil
            selection.formIntersection(rooms.map(\.id))
        }
        save()
    }

    private func speaker(for room: RoomMember) async throws -> Speaker {
        let key = room.id + room.location.absoluteString
        if let known = speakers[key] { return known }
        let speaker = try await Speaker.connect(room.location, session: session)
        guard speaker.id == room.id else { throw SonosError("\(room.name) changed address. Try again in a moment.") }
        speakers[key] = speaker
        return speaker
    }

    private var leader: RoomMember? { rooms.first { $0.id == leaderID } }

    private func refreshPlayback() async {
        guard let leader, let coordinator = try? await speaker(for: leader) else {
            nowPlaying = nil
            groupVolume = nil
            return
        }
        let chosen = selectedRooms
        async let playing = try? coordinator.nowPlaying()
        async let together: Int? = chosen.count > 1 ? (try? await coordinator.groupVolume()) : nil
        var levels: [String: Int] = [:]
        await withTaskGroup(of: (String, Int?).self) { group in
            for room in chosen {
                group.addTask { [weak self] in (room.id, try? await self?.speaker(for: room).volume()) }
            }
            for await (id, level) in group { levels[id] = level }
        }
        let now = Date()
        for (id, level) in levels where (volumeHold[id] ?? .distantPast) < now { volumes[id] = level }
        let (current, combined) = await (playing, together)
        guard leader.id == leaderID else { return }
        if let current { nowPlaying = current }
        if (volumeHold[Key.groupVolume] ?? .distantPast) < now { groupVolume = combined }
    }

    // MARK: Rooms

    func toggle(_ room: RoomMember) {
        selection.formSymmetricDifference([room.id])
        presetVolumes = nil
        roomsChanged(after: .milliseconds(400))
    }

    func apply(_ preset: Preset) {
        let wanted = Set(preset.rooms).intersection(rooms.map(\.id))
        guard !wanted.isEmpty else {
            notice = "None of the rooms in “\(preset.name)” are available right now."
            return
        }
        selection = wanted
        presetVolumes = preset.volumes
        roomsChanged(after: .zero)
    }

    /// Waits a moment for further taps, then groups the chosen rooms.
    private func roomsChanged(after delay: Duration) {
        guard live else { return }
        // A pending play belongs to the selection at the tap, even if the listener changes back.
        // Once the first batch is playing, regroup() handles any coordinator handoff.
        if starting != nil, loading == nil { stopLoading() }
        needsRegroup = true
        regroupDelay?.cancel()
        regroupDelay = Task { [weak self] in
            try? await Task.sleep(for: delay)
            if !Task.isCancelled { self?.startRegroup() }
        }
    }

    private func startRegroup() {
        guard needsRegroup, regroupWork == nil else { return }
        regroupWork = Task { [weak self] in
            var grouped = false
            while let self, self.needsRegroup {
                self.needsRegroup = false
                grouped = await self.regroup()
            }
            self?.regroupWork = nil
            await self?.refresh()
            return grouped
        }
    }

    /// Waits for pending volume sends and reports whether the final regroup succeeded.
    @discardableResult
    func settle() async -> Bool {
        regroupDelay?.cancel()
        startRegroup()
        let grouped = await regroupWork?.value ?? true
        for sender in volumeSenders.values { await sender.value }
        return grouped && !roomsBusy
    }

    private func regroup() async -> Bool {
        let target = selection
        regroups += 1
        defer {
            save()
            // A playlist still being added would go on filling the queue of a room that has left the group.
            if let loadingOn, loadingOn != leaderID { stopLoading() }
        }
        guard !target.isEmpty else {
            // Unchecking the last room stops the music there too.
            if let leader { try? await speaker(for: leader).control(.pause) }
            leaderID = nil
            nowPlaying = nil
            groupVolume = nil
            return true
        }
        do {
            guard let entry = rooms.first(where: { target.contains($0.id) }) else {
                throw SonosError("Those rooms are not available right now.")
            }
            leaderID = try await speaker(for: entry).gather(target, keeping: leaderID).coordinator.id
            if !needsRegroup, let levels = presetVolumes {
                presetVolumes = nil
                for (id, level) in levels where target.contains(id) { setVolume(level, for: id) }
            }
            return true
        } catch {
            speakers = [:]
            // A newer choice is about to replace this one, so its failure no longer matters.
            if !needsRegroup { notice = error.localizedDescription }
            return false
        }
    }

    // MARK: Presets

    func savePreset(named name: String, keepingVolumes: Bool) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !selection.isEmpty else { return }
        presets.append(Preset(name: name, rooms: selection.sorted(), volumes: keepingVolumes ? volumes.filter { selection.contains($0.key) } : nil))
        save()
    }

    func rename(_ preset: Preset, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = presets.firstIndex(where: { $0.id == preset.id }) else { return }
        presets[index].name = name
        save()
    }

    func delete(_ preset: Preset) {
        presets.removeAll { $0.id == preset.id }
        save()
    }

    func roomNames(in preset: Preset) -> String {
        let names = preset.rooms.compactMap { id in rooms.first { $0.id == id }?.name }
        return names.isEmpty ? "Rooms unavailable" : names.joined(separator: ", ")
    }

    // MARK: Saved music

    func isSaved(_ item: SavedItem) -> Bool {
        saved.contains { !Set($0.appleIDs).isDisjoint(with: item.appleIDs) }
    }

    func toggleSaved(_ item: SavedItem) {
        if isSaved(item) {
            saved.removeAll { !Set($0.appleIDs).isDisjoint(with: item.appleIDs) }
        } else {
            saved.append(item)
        }
        save()
    }

    /// Whether the station made from this catalog song is saved.
    func isStationSaved(ofSong catalogID: String) -> Bool {
        let id = SongStation.stationID(forSong: catalogID)
        return saved.contains { $0.appleIDs.contains(id) }
    }

    /// Saves, or removes, the station made from a catalog song, without playing it.
    func toggleStation(ofSong catalogID: String) async {
        let id = SongStation.stationID(forSong: catalogID)
        if let existing = saved.first(where: { $0.appleIDs.contains(id) }) {
            toggleSaved(existing)
            return
        }
        do {
            let item = try await songStation(.catalog(catalogID))
            if !isSaved(item) { toggleSaved(item) }
        } catch {
            notice = error.localizedDescription
        }
    }

    /// The station made from a song that is playing now and is not saved yet.
    var stationToSave: SavedItem? {
        guard let station = createdStation, !isSaved(station),
              let source = nowPlaying?.source.lowercased(),
              source.hasPrefix("x-sonosapi-radio:radio%3a\(station.id.lowercased())?") else { return nil }
        return station
    }

    func removeSaved(at offsets: IndexSet) {
        saved.remove(atOffsets: offsets)
        save()
    }

    func moveSaved(from offsets: IndexSet, to destination: Int) {
        saved.move(fromOffsets: offsets, toOffset: destination)
        save()
    }

    // MARK: Playing

    /// Plays a saved item in the chosen rooms. A playlist replaces their queue.
    func play(_ item: SavedItem, shuffle: Bool = false) {
        guard !selection.isEmpty else {
            notice = "Choose a room to play in first."
            return
        }
        playTask?.cancel()
        let target = selection
        loadingOn = nil
        starting = item.id
        loading = nil
        creatingStation = nil
        playTask = Task { [weak self] in
            await self?.start(item, shuffle: shuffle, target: target)
            guard let self, self.starting == item.id, !Task.isCancelled else { return }
            self.starting = nil
            self.loading = nil
        }
    }

    /// Plays the station Apple Music makes from a catalog song in the chosen rooms, as Create Station does.
    func playStation(ofSong catalogID: String, title: String) {
        playStation(title: title) { .catalog(catalogID) }
    }

    /// Whether the song playing now is from Apple Music, so a station can be made from it.
    var canMakeStationOfCurrentSong: Bool { nowPlaying?.appleSong != nil }

    func playStationOfCurrentSong() {
        guard live, let leader, let playing = nowPlaying, playing.appleSong != nil else { return }
        // The song shown at the tap, even if the next one has started by the time the speaker answers.
        playStation(title: playing.title) { [weak self] in
            guard let self, let song = try await self.speaker(for: leader).appleSong(trackURI: playing.track) else {
                throw SonosError("The song playing now is not from Apple Music.")
            }
            return song
        }
    }

    /// The station is found first, then started on the rooms chosen at the tap, through the same checks as saved music.
    /// Changing rooms while the station is being found cancels it.
    private func playStation(title: String, song: @escaping () async throws -> AppleSongReference) {
        guard !selection.isEmpty else {
            notice = "Choose a room to play in first."
            return
        }
        playTask?.cancel()
        let target = selection
        let pending = "station-of:" + UUID().uuidString
        let resolve = songStation
        loadingOn = nil
        starting = pending
        loading = nil
        creatingStation = title
        playTask = Task { [weak self] in
            let item: SavedItem
            do {
                item = try await resolve(song())
            } catch {
                guard let self, !Task.isCancelled, self.starting == pending else { return }
                self.notice = error.localizedDescription
                self.starting = nil
                self.creatingStation = nil
                return
            }
            guard let self, !Task.isCancelled, self.starting == pending else { return }
            self.starting = item.id
            let started = await self.start(item, shuffle: false, target: target)
            guard self.starting == item.id, !Task.isCancelled else { return }
            if started { self.createdStation = item }
            self.starting = nil
            self.loading = nil
            self.creatingStation = nil
        }
    }

    /// Returns once the item last asked for has started or failed.
    func finishStarting() async { await playTask?.value }

    /// Reports whether the item started.
    @discardableResult
    private func start(_ item: SavedItem, shuffle: Bool, target: Set<String>) async -> Bool {
        guard !Task.isCancelled, selection == target else { return false }
        if leaderID == nil && !roomsBusy { needsRegroup = true }
        guard await settle(), !Task.isCancelled, selection == target, let leader else { return false }
        do {
            let coordinator = try await speaker(for: leader)
            guard !Task.isCancelled, !roomsBusy, selection == target, leaderID == coordinator.id else { return false }
            loadingOn = leader.id
            defer { if !Task.isCancelled, loadingOn == leader.id { loadingOn = nil } }
            switch item.kind {
            case .station:
                guard let id = AppleStationID(item.id) else { throw SonosError("“\(item.title)” is not a station Sonos can play.") }
                try await coordinator.playAppleStation(id, title: item.title, expectedRooms: target)
            case .playlist:
                let songs = songs
                // A playlist known to be short is not read from Apple Music first.
                let known = playlistLengths()[item.id]
                let result = try await coordinator.playApplePlaylist(item.appleIDs.compactMap(ApplePlaylistID.init), title: item.title, shuffle: shuffle,
                                                                     expectedRooms: target, expectedLength: known,
                                                                     songs: { try await songs(item) },
                                                                     opening: { [weak self] total in await self?.reportOpening(item, total) },
                                                                     progress: { [weak self] added, total in await self?.report(item, added, total) })
                if saved.contains(where: { $0.id == item.id }) {
                    var lengths = playlistLengths()
                    lengths[item.id] = result.added + result.skipped.count
                    defaults.set(lengths, forKey: Key.playlistLengths)
                }
                if !result.skipped.isEmpty, !Task.isCancelled { notice = Self.skippedMessage(result) }
            }
            await refreshPlayback()
            return true
        } catch {
            if !Task.isCancelled { notice = error.localizedDescription }
            return false
        }
    }

    private func stopLoading() {
        guard let task = playTask else { return }
        task.cancel()
        playTask = nil
        loadingOn = nil
        if loading != nil, let item = saved.first(where: { $0.id == starting }) {
            // While a long playlist's first song plays, the speaker goes on adding the rest regardless.
            notice = addingInOneGo
                ? "“\(item.title)” is still being added to the queue, but its first song will not lead into it, because the room it was playing in left the group."
                : "The rest of “\(item.title)” was not added, because the room it was playing in left the group."
        }
        starting = nil
        loading = nil
        addingInOneGo = false
        creatingStation = nil
    }

    /// The number of songs each saved playlist had when last played. A value that is not a number is ignored.
    private func playlistLengths() -> [String: Int] {
        (defaults.dictionary(forKey: Key.playlistLengths) ?? [:]).compactMapValues { $0 as? Int }
    }

    private func report(_ item: SavedItem, _ added: Int, _ total: Int) {
        guard !Task.isCancelled, starting == item.id else { return }
        addingInOneGo = false
        loading = added < total ? "Adding songs: \(added) of \(total)" : nil
    }

    /// A long playlist plays its first song while Sonos adds the rest in one go, which gives no count.
    private func reportOpening(_ item: SavedItem, _ total: Int) {
        guard !Task.isCancelled, starting == item.id else { return }
        addingInOneGo = true
        loading = "Playing · adding \(total - 1) more songs"
    }

    static func skippedMessage(_ result: PlaylistResult) -> String {
        let count = result.skipped.count
        let named = result.skipped.prefix(3).map { "“\($0)”" }.joined(separator: ", ")
        let rest = count > 3 ? " and \(count - 3) more" : ""
        let playing = result.added == 1 ? "1 song is" : "\(result.added) songs are"
        return "\(playing) playing. \(count == 1 ? "1 song was" : "\(count) songs were") left out because Sonos or Apple Music could not find \(count == 1 ? "it" : "them"): \(named)\(rest)."
    }

    func togglePlayback() {
        guard let playing = nowPlaying else { return }
        nowPlaying = NowPlaying(state: playing.isPlaying ? "PAUSED_PLAYBACK" : "PLAYING", source: playing.source,
                                title: playing.title, artist: playing.artist, artwork: playing.artwork, track: playing.track)
        send(playing.isPlaying ? .pause : .play)
    }

    func send(_ command: TransportCommand) {
        guard live, let leader else { return }
        Task {
            do {
                try await speaker(for: leader).control(command)
            } catch {
                notice = "Sonos did not accept that. \(error.localizedDescription)"
            }
            try? await Task.sleep(for: .milliseconds(400))
            await refreshPlayback()
        }
    }

    // MARK: Volume

    func setVolume(_ level: Int, for roomID: String) {
        volumes[roomID] = level
        sendVolume(level, key: roomID)
    }

    /// Call when the listener starts moving the group volume, so the rooms keep their balance.
    func beginGroupVolume() {
        guard live, let leader else { return }
        Task { try? await speaker(for: leader).snapshotGroupVolume() }
    }

    func setGroupVolume(_ level: Int) {
        groupVolume = level
        sendVolume(level, key: Key.groupVolume)
    }

    /// Sends the newest level for a room, one request at a time, so a moving slider does not flood the speaker.
    private func sendVolume(_ level: Int, key: String) {
        volumeQueue[key] = level
        volumeHold[key] = Date().addingTimeInterval(3)
        guard live, volumeSenders[key] == nil else { return }
        volumeSenders[key] = Task {
            while let next = volumeQueue.removeValue(forKey: key) {
                do {
                    if key == Key.groupVolume {
                        guard let leader else { break }
                        try await speaker(for: leader).setGroupVolume(next)
                    } else {
                        guard let room = rooms.first(where: { $0.id == key }) else { break }
                        try await speaker(for: room).setVolume(next)
                    }
                } catch {
                    volumeHold[key] = nil
                }
            }
            volumeSenders[key] = nil
            // The group volume moves every room's own volume.
            if key == Key.groupVolume { await refreshPlayback() }
        }
    }
}

#if DEBUG
extension Remote {
    /// Sample rooms and music with no network behind them, for previews and screenshots.
    static func sample() -> Remote {
        let name = "remote.sample"
        UserDefaults().removePersistentDomain(forName: name)
        let remote = Remote(defaults: UserDefaults(suiteName: name)!, live: false)
        let names = ["Bedroom", "Dining Room", "Kitchen", "Living Room", "Office", "Patio"]
        remote.rooms = names.enumerated().map { index, name in
            RoomMember(id: "RINCON_SAMPLE\(index)", name: name, location: URL(string: "http://10.0.0.\(index + 2):1400/xml/device_description.xml")!)
        }
        func ids(_ wanted: String...) -> [String] { remote.rooms.filter { wanted.contains($0.name) }.map(\.id) }
        remote.selection = Set(ids("Kitchen", "Living Room"))
        remote.leaderID = ids("Kitchen")[0]
        remote.volumes = [ids("Kitchen")[0]: 28, ids("Living Room")[0]: 22]
        remote.groupVolume = 25
        remote.presets = [Preset(name: "Downstairs", rooms: ids("Kitchen", "Living Room")),
                          Preset(name: "Dinner", rooms: ids("Kitchen", "Dining Room"), volumes: [:]),
                          Preset(name: "Everywhere", rooms: remote.rooms.map(\.id))]
        remote.saved = [
            SavedItem(id: "pl.sample1", kind: .playlist, appleIDs: ["pl.sample1"], title: "Sunday Morning", subtitle: "Playlist · 42 songs", artwork: nil),
            SavedItem(id: "ra.sample1", kind: .station, appleIDs: ["ra.sample1"], title: "Jazz Station", subtitle: "Station", artwork: nil),
            SavedItem(id: "p.sample2", kind: .playlist, appleIDs: ["p.sample2"], title: "Dinner Party", subtitle: "Playlist", artwork: nil),
            SavedItem(id: "ra.sample2", kind: .station, appleIDs: ["ra.sample2"], title: "Apple Music Chill", subtitle: "Station", artwork: nil)
        ]
        remote.nowPlaying = NowPlaying(state: "PLAYING", source: "x-rincon-queue:RINCON_SAMPLE2#0", title: "Blue in Green", artist: "Miles Davis", artwork: nil,
                                       track: "x-sonos-http:song%3a268443131.mp4?sid=204&flags=8232")
        remote.phase = .ready
        return remote
    }
}
#endif
