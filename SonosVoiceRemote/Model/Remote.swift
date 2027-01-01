import Foundation
import Observation
import SonosLAN
import UIKit

/// The state behind the one screen: the rooms and which of them are chosen, the presets, the music played last,
/// and what the chosen rooms are playing.
///
/// The chosen rooms are kept as one Sonos group. Checking a room adds it to the group, unchecking a room
/// takes it out, and music always plays on the whole group.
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
    /// What was played last with this app, newest first.
    private var played: [RecentPlay]
    /// What was searched for last in Apple Music, newest first.
    private(set) var recentSearches: [String]
    /// What is being started. It counts only while `starting` names it.
    private var startingPlay: RecentPlay?
    let stations: StationPlayback
    var stationToEdit: CustomStation?
    @ObservationIgnored private var inBackground = false
    /// The music being started, and how many of its songs are in their place once it plays.
    private(set) var starting: SavedItem.ID?
    private(set) var loading: String?
    /// Whether some of them still have to be put in their place.
    @ObservationIgnored private var isRestMissing = false
    /// The song a station is being made from, while it is.
    private(set) var creatingStation: String?
    /// What Sonos was asked to play without it being sure that it does, until a reading of the speakers shows it playing: a
    /// station that is a guess, or a playlist or album whose songs are still being added.
    @ObservationIgnored private var unheard: SavedItem?
    /// A message for the listener, shown as an alert.
    var notice: String?
    /// Whether a long list of rooms shows those that are not checked too. Once the listener plays something, they are in the way.
    var showsAllRooms = false
    /// An address to find the speakers by when the network search finds none. Empty when the listener entered none.
    private(set) var speakerAddress: String { didSet { defaults.set(speakerAddress, forKey: Key.address) } }
    /// Whether the listener may want a Sonos system other than the one the app controls: two have answered at once, or the app
    /// has moved from one to another. It stays so, as a search can miss a system that is off for the moment.
    private(set) var hasOtherSystem: Bool { didSet { defaults.set(hasOtherSystem, forKey: Key.otherSystem) } }
    /// Whether the speakers are being looked for because the listener asked.
    var isTryingAgain: Bool { retries > 0 }

    /// Whether the chosen rooms are still being grouped.
    var roomsBusy: Bool { needsRegroup || regroupWork != nil }
    var selectedRooms: [RoomMember] { rooms.filter { selection.contains($0.id) } }
    /// The preset the checked rooms belong to: the one chosen last while its rooms are still the checked ones, since
    /// presets can have the same rooms, or else the first with exactly these rooms. A room that is off does not count
    /// against the chosen one.
    var activePreset: Preset.ID? {
        if let chosen = presets.first(where: { $0.id == chosenPreset }), !selection.isEmpty, availableRooms(in: chosen) == selection { return chosen.id }
        return presets.first { Set($0.rooms) == selection }?.id
    }
    /// The preset last tapped or saved. The rooms may have changed since.
    private var chosenPreset: Preset.ID?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let session: URLSession
    /// Finds the Sonos systems on the network, or the one the speaker at an address belongs to.
    @ObservationIgnored private let discover: (URL?) async throws -> [[RoomGroup]]
    /// Reads the songs of a playlist or album from Apple Music: for a long playlist, which the app adds song by song, and for
    /// when Sonos will not open the playlist or album itself.
    @ObservationIgnored var songs: SongLists.Reader = { try await PlaylistSongs.tracks(for: $0) }
    @ObservationIgnored private let lists: SongLists
    /// Finds the station Apple Music makes from a song.
    @ObservationIgnored var songStation: @Sendable (AppleSongReference) async throws -> SavedItem = { try await SongStation.item(for: $0) }
    /// Finds the station Apple Music makes from the artist with a catalog ID.
    @ObservationIgnored var artistStation: @Sendable (String) async throws -> SavedItem = { try await ArtistStation.item(for: $0) }
    /// The coordinator of the chosen rooms' group.
    @ObservationIgnored private var leaderID: String?
    /// A room that was to stay when the leader was asked to leave. Until Sonos says whether the leader did, the music is in this
    /// room's group.
    @ObservationIgnored private var heirID: String?
    /// The coordinator of the rooms last cleared, which still has their queue.
    @ObservationIgnored private var lastLeaderID: String?
    @ObservationIgnored private var speakers: [String: Speaker] = [:]
    /// Readings in a row that failed, for whatever reason.
    @ObservationIgnored private var failures = 0
    /// Readings since the speakers last answered in which only another Sonos system did.
    @ObservationIgnored private var otherAnswers = 0
    /// Whether the next reading may take another system, because the listener tried again when theirs did not answer.
    @ObservationIgnored private var mayMove = false
    /// Whether the listener entered the address and it has not led to speakers yet. It then says which system they want.
    @ObservationIgnored private var isAddressNew = false
    private var retries = 0
    /// The newest reading of the speakers, while anyone waits for it. Its value is false if it was given up.
    @ObservationIgnored private var reading: Task<Bool, Never>?
    @ObservationIgnored private var polling: Task<Void, Never>?
    // Observed, because the screen shows `roomsBusy`.
    private var needsRegroup = false
    private var regroupWork: Task<Bool, Never>?
    @ObservationIgnored private var regroupDelay: Task<Void, Never>?
    /// The rooms that were cleared and may still be playing.
    @ObservationIgnored private var cleared: Set<String> = []
    /// Whether the listener was told, since the rooms were last settled, that music may go on.
    @ObservationIgnored private var mayPlayOn = false
    /// The rooms last chosen on the speakers. Until the speakers follow a new choice, `selection` is ahead of them.
    @ObservationIgnored private var controlled: Set<String>
    /// The rooms sure to be in the leader's group. Unlike `controlled`, never those that may not have joined it, or may have left.
    @ObservationIgnored private var together: Set<String>
    /// The rooms unchecked one by one, whose music stops.
    @ObservationIgnored private var unchecked: Set<String> = []
    /// The rooms checked at any time since the listener last started over, from none or with a preset of other rooms. Music in
    /// them follows to the rooms checked now, once each has been unchecked, as there was always another to go to.
    @ObservationIgnored private var trail: Set<String>
    @ObservationIgnored private var presetVolumes: [String: Int]?
    @ObservationIgnored private var playTask: Task<Void, Never>?
    /// The coordinator a playlist is being added to, while it is.
    @ObservationIgnored private var loadingOn: String?
    /// The time iOS has granted to go on adding songs, or grouping and stopping rooms, after the app has left the screen.
    @ObservationIgnored private(set) var backgroundTime = UIBackgroundTaskIdentifier.invalid
    /// Counts regroups, so a speaker reading taken before one can be told apart from one taken after.
    @ObservationIgnored private var regroups = 0
    @ObservationIgnored private var volumeQueue: [String: VolumeChange] = [:]
    @ObservationIgnored private var volumeSenders: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var volumeHold: [String: Date] = [:]
    /// Whether Sonos still has to note how loud each room is, before the group volume moves.
    @ObservationIgnored private var isBalanceDue = false
    @ObservationIgnored private let live: Bool

    private enum Key {
        static let presets = "remote.presets", recent = "remote.recentPlays", leader = "remote.leader", lastLeader = "remote.lastLeader"
        static let chosenPreset = "remote.chosenPreset", selection = "remote.selection", rooms = "remote.rooms", address = "remote.address"
        static let otherSystem = "remote.otherSystem", searches = "remote.recentSearches"
        static let groupVolume = "group"
        /// The music an earlier version of the app kept on the home screen. It is only read.
        static let saved = "remote.saved"
        /// How many songs each playlist had when the earlier version of the app last played it.
        static let earlierLengths = "remote.playlistLengths"
    }

    /// What a room's volume, or the group's, is to do.
    private enum VolumeChange {
        case to(Int), by(Int)

        /// This change and a later one, as one.
        func then(_ later: VolumeChange) -> VolumeChange {
            switch (self, later) {
            case (_, .to): later
            case (.to(let level), .by(let change)): .to(min(max(level + change, 0), 100))
            case (.by(let first), .by(let second)): .by(first + second)
            }
        }
    }

    /// A preset as the earlier version of the app stored it.
    private struct EarlierPreset: Decodable {
        let id: UUID
        let name: String
        let members: Set<String>
    }

    init(defaults: UserDefaults = .standard, session: URLSession = LocalHTTP.session, lists: SongLists = SongLists(), live: Bool = true,
         discover: ((URL?) async throws -> [[RoomGroup]])? = nil) {
        self.defaults = defaults
        stations = StationPlayback(defaults: defaults)
        self.session = session
        self.lists = lists
        self.live = live
        self.discover = discover ?? { try await Discovery.households(seed: $0, session: session) }
        func stored<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
            defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
        }
        presets = stored([Readable<Preset>].self, Key.presets)?.compactMap(\.value)
            ?? stored([EarlierPreset].self, "localSonos.presets")?.map { Preset(id: $0.id, name: $0.name, rooms: $0.members.sorted()) } ?? []
        // The first items saved with an earlier version stand in until newer plays replace them.
        played = stored([Readable<RecentPlay>].self, Key.recent)?.compactMap(\.value)
            ?? stored([Readable<SavedItem>].self, Key.saved)?.compactMap(\.value).prefix(Self.recentLimit).map(RecentPlay.music) ?? []
        recentSearches = defaults.stringArray(forKey: Key.searches) ?? []
        chosenPreset = defaults.string(forKey: Key.chosenPreset).flatMap(UUID.init)
        let selected = defaults.stringArray(forKey: Key.selection)
        selection = Set(selected ?? [])
        controlled = Set(selected ?? [])
        together = Set(selected ?? [])
        trail = Set(selected ?? [])
        // Only an app that has not stored a choice yet goes by the earlier version's. A stored choice can lack a leader.
        leaderID = defaults.string(forKey: Key.leader) ?? (selected == nil ? defaults.string(forKey: "localSonos.lastCoordinator") : nil)
        lastLeaderID = defaults.string(forKey: Key.lastLeader)
        speakerAddress = (defaults.string(forKey: Key.address) ?? defaults.string(forKey: "localSonos.seed") ?? "").trimmingCharacters(in: .whitespaces)
        hasOtherSystem = defaults.bool(forKey: Key.otherSystem)
        rooms = stored([RoomMember].self, Key.rooms) ?? []
    }

    private func store<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    /// Keeps the rooms and which of them are chosen. Every reading of the speakers does, so the presets and the music are
    /// kept apart, and only when the listener changes them: they may hold what another version of the app saved and this one
    /// cannot read.
    private func saveRooms() {
        store(rooms, Key.rooms)
        defaults.set(chosenPreset?.uuidString, forKey: Key.chosenPreset)
        defaults.set(selection.sorted(), forKey: Key.selection)
        defaults.set(leaderID, forKey: Key.leader)
        defaults.set(lastLeaderID, forKey: Key.lastLeader)
    }

    private func savePresets() {
        store(presets, Key.presets)
        defaults.set(chosenPreset?.uuidString, forKey: Key.chosenPreset)
    }

    // MARK: Finding the speakers

    /// Keeps the screen current while the app is in front.
    func activate() {
        inBackground = false
        endBackgroundTime()
        guard live, polling == nil else { return }
        stations.history.prune(at: stations.now())
        readSongs()
        // A reading begun before the app left the screen may be waiting for an answer that was lost.
        reading?.cancel()
        reading = nil
        polling = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                try? await Task.sleep(for: .seconds(self?.phase == .ready ? 4 : 8))
            }
        }
    }

    func deactivate() {
        inBackground = true
        polling?.cancel()
        polling = nil
        // Songs may still be on their way to the speaker, or cleared rooms still playing. iOS lets the app go on for half a
        // minute or so.
        guard live, starting != nil || roomsBusy, backgroundTime == .invalid else { return }
        backgroundTime = UIApplication.shared.beginBackgroundTask(withName: "Finishing with the speakers") { [weak self] in
            if self?.stations.busy == true { self?.stopLoading(quietly: true) }
            self?.endBackgroundTime()
        }
    }

    /// Gives the time back once there is nothing left to do with it.
    private func finishBackgroundTime() {
        if starting == nil, !roomsBusy { endBackgroundTime() }
    }

    private func endBackgroundTime() {
        guard backgroundTime != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTime)
        backgroundTime = .invalid
    }

    /// Looks for the speakers because the listener asked. If theirs were not answering, they may have moved, so this takes
    /// another Sonos system if only that answers.
    func retry() async {
        if case .unreachable = phase { mayMove = true }
        if rooms.isEmpty { phase = .searching }
        // Who asks is told at once when the speakers do not answer.
        failures = 2
        retries += 1
        defer { retries -= 1 }
        await refresh()
    }

    /// Looks for the speakers by the address the listener entered, or without one if it is empty.
    func retry(at address: String) async {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        // Trying again with the address that was there before is no wish for another system, unless the speakers answer anyway.
        isAddressNew = !address.isEmpty && (isAddressNew || address != speakerAddress || phase == .ready)
        speakerAddress = address
        await retry()
    }

    /// Reads the speakers anew, and returns once the newest reading is over. An earlier one still under way is given up: it
    /// may be searching at an address since corrected, or have begun before the rooms last changed.
    func refresh() async {
        guard live else { return }
        reading?.cancel()
        let own = Task { [weak self] in await self?.read() ?? false }
        reading = own
        await withTaskCancellationHandler {
            _ = await newestReading()
        } onCancel: {
            own.cancel()
        }
    }

    /// Reads the speakers again, unless they are being read. The listener may have asked for that reading, and starting it over
    /// would only keep them waiting. If it is given up, as when the screen stops waiting for it, this takes its place.
    func poll() async {
        while reading != nil {
            let isDone = await newestReading()
            if isDone || Task.isCancelled { return }
        }
        await refresh()
    }

    /// Returns once no reading is under way, and whether the last one was carried through.
    private func newestReading() async -> Bool {
        var isDone = false
        while !Task.isCancelled, let newest = reading {
            isDone = await newest.value
            if reading == newest { reading = nil }
        }
        return isDone
    }

    /// Reads the speakers, and returns false if it was given up before it was over.
    private func read() async -> Bool {
        let generation = regroups
        do {
            let (found, addressProblem) = try await topology()
            // A reading that was given up says nothing about the speakers, whatever came of it.
            guard !Task.isCancelled else { return false }
            if isAddressNew, let addressProblem {
                notice = "\(addressProblem.localizedDescription) The app goes on with the speakers it found."
            }
            adopt(found, current: generation == regroups)
        } catch {
            guard !Task.isCancelled else { return false }
            speakers = [:]
            failures += 1
            mayMove = false
            let isElsewhere = error is OnlyAnotherSystem
            if isElsewhere { otherAnswers += 1 }
            // One missed reply is not worth a warning. Keep showing the rooms and ask again. But if another system answers, the
            // listener may have moved, and has to be able to say so.
            if phase != .ready || failures > 2 || isElsewhere { phase = .unreachable(error.localizedDescription) }
            return true
        }
        failures = 0
        otherAnswers = 0
        mayMove = false
        isAddressNew = false
        phase = .ready
        await refreshPlayback()
        return !Task.isCancelled
    }

    /// Another Sonos system answered, and the one the app controls did not.
    private struct OnlyAnotherSystem: LocalizedError { let errorDescription: String? }

    /// The groups of the system to control, and what is wrong with the address if it did not lead to them.
    ///
    /// Any speaker reports the whole household, so one already known is asked before the network is searched. An address just
    /// entered comes first, as the listener may want another system than the one that answers.
    private func topology() async throws -> (groups: [RoomGroup], addressProblem: Error?) {
        var addressProblem: Error?
        if isAddressNew {
            do {
                return (try await system(at: speakerAddress), nil)
            } catch {
                try Task.checkCancellation()
                addressProblem = error
            }
        }
        let known = rooms.first { $0.id == leaderID } ?? rooms.first
        if let known, let found = try? await speaker(for: known).groups(), !found.isEmpty { return (found, addressProblem) }
        try Task.checkCancellation()
        speakers = [:]
        // The router may have given the address to a speaker of another system since.
        var atAddress: [RoomGroup]?
        if !speakerAddress.isEmpty, addressProblem == nil {
            do {
                let found = try await system(at: speakerAddress)
                if isKnown(found) { return (found, nil) }
                atAddress = found
            } catch {
                try Task.checkCancellation()
                addressProblem = error
            }
        }
        let search: Result<[RoomGroup], Error>
        do { search = .success(household(among: try await discover(nil))) } catch { search = .failure(error) }
        try Task.checkCancellation()
        if case .success(let found) = search, isKnown(found) { return (found, addressProblem) }
        // With an address, the app never moves to another system by itself, as the listener chose this one by it.
        if let atAddress {
            guard mayMove else {
                throw OnlyAnotherSystem(errorDescription: "The speaker at \(speakerAddress) belongs to another Sonos system. To control that one, tap Try Again.")
            }
            return (atAddress, nil)
        }
        switch (search, addressProblem) {
        case (.success(let found), nil):
            // All speakers of a system can be gone for a while, as when they restart for an update. So another is taken only
            // once it has answered in their place twice before, or when the listener tries again.
            guard mayMove || otherAnswers > 1 else {
                throw OnlyAnotherSystem(errorDescription: "Another Sonos system answers on this network. To control that one, tap Try Again.")
            }
            return (found, nil)
        case (.success, let problem?):
            throw OnlyAnotherSystem(errorDescription: "\(problem.localizedDescription) Another Sonos system does answer. To control that one, clear the address and tap Try Again.")
        case (.failure(let error), nil):
            throw error
        case (.failure, let problem?):
            // Without Local Network access no address works, and only this says so.
            throw SonosError("\(problem.localizedDescription) A search of the network found no speakers either. Check Wi-Fi, and that this app has Local Network access in Settings.")
        }
    }

    /// The system that the speaker at `address` belongs to.
    private func system(at address: String) async throws -> [RoomGroup] {
        do {
            return household(among: try await discover(Discovery.address(address)))
        } catch is URLError {
            throw SonosError("No speaker answers at \(address).")
        }
    }

    /// Whether a room of `household` is on the screen. While there are none, any household will do.
    private func isKnown(_ household: [RoomGroup]) -> Bool {
        rooms.isEmpty || !Set(rooms.map(\.id)).isDisjoint(with: household.flatMap(\.rooms).map(\.id))
    }

    /// Two Sonos systems can share a network. Rooms of one cannot play with rooms of the other, and a speaker lists only
    /// those of its own, so the app keeps to one system: the one it has been controlling, or else the one with the most rooms.
    private func household(among found: [[RoomGroup]]) -> [RoomGroup] {
        if !hasOtherSystem, found.count > 1 || found.contains(where: { !isKnown($0) }) { hasOtherSystem = true }
        let known = Set(rooms.map(\.id))
        func rank(_ household: [RoomGroup]) -> (Int, Int, Int) {
            let ids = household.flatMap(\.rooms).map(\.id)
            return (ids.contains { $0 == leaderID } ? 1 : 0, known.intersection(ids).count, ids.count)
        }
        return found.max { rank($0) < rank($1) } ?? []
    }

    /// `current` is false when the rooms were regrouped while the reading was taken, so it may show a half-made group.
    private func adopt(_ found: [RoomGroup], current: Bool) {
        rooms = found.flatMap(\.rooms).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        // While the listener's own choice is being applied, the speakers do not yet show it.
        guard current, !roomsBusy else { return }
        let previous = selection, coordinator = leaderID
        func group(of rooms: Set<String>) -> RoomGroup? { found.first { $0.members.contains { rooms.contains($0.id) } } }
        let group = (heirID == nil ? nil : group(of: together)) ?? leaderID.flatMap { group(of: [$0]) }
        heirID = nil
        if let group {
            // Follow changes made elsewhere, such as in the Sonos app.
            leaderID = group.coordinator.id
            selection = Set(group.rooms.map(\.id))
            together = selection
        } else {
            leaderID = nil
            selection.formIntersection(rooms.map(\.id))
            together = []
        }
        if previous != selection || coordinator != leaderID { leaveCustomStation() }
        controlled = selection
        trail = selection
        unchecked = []
        saveRooms()
        // Regrouped in another app, the room a playlist is being added to plays something else now. A start that has
        // not got to its music checks the group itself.
        if loading != nil, let loadingOn, loadingOn != leaderID { stopLoading(quietly: true) }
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
            guard !Task.isCancelled else { return }
            nowPlaying = nil
            groupVolume = nil
            return
        }
        let chosen = selectedRooms
        // A reading that began earlier may show the music before.
        let awaited = unheard
        async let playing = try? coordinator.nowPlaying()
        async let together: Int? = chosen.count > 1 ? (try? await coordinator.groupVolume()) : nil
        var levels: [String: Int] = [:]
        await withTaskGroup(of: (String, Int?).self) { group in
            for room in chosen {
                group.addTask { [weak self] in (room.id, try? await self?.speaker(for: room).volume()) }
            }
            for await (id, level) in group { levels[id] = level }
        }
        guard !Task.isCancelled else { return }
        let now = Date()
        for (id, level) in levels where (volumeHold[id] ?? .distantPast) < now { volumes[id] = level }
        let (current, combined) = await (playing, together)
        guard !Task.isCancelled, leader.id == leaderID else { return }
        if let current {
            nowPlaying = current
            if let awaited, awaited == unheard, Self.isHeard(awaited, in: current) { note(.music(awaited)) }
        }
        if (volumeHold[Key.groupVolume] ?? .distantPast) < now { groupVolume = combined }
        guard let current, !roomsBusy, selection == Set(chosen.map(\.id)) else { return }
        let refill = await stations.reconcile(current, on: coordinator, rooms: selection, allowRefill: !inBackground && starting == nil)
        if let refill, !Task.isCancelled, !inBackground, starting == nil, !roomsBusy, leader.id == leaderID {
            startCustomStation(refill, action: .refill)
        }
    }

    // MARK: Rooms

    func toggle(_ room: RoomMember) {
        // Rooms checked one by one from none are a new choice.
        if selection.isEmpty { chosenPreset = nil }
        selection.formSymmetricDifference([room.id])
        if selection.contains(room.id) { unchecked.remove(room.id) } else { unchecked.insert(room.id) }
        extendTrail()
        // A room taken out of the preset is not one that is off, even if it goes off later.
        if let chosen = presets.first(where: { $0.id == chosenPreset }), availableRooms(in: chosen) != selection { chosenPreset = nil }
        presetVolumes = nil
        roomsChanged(after: .milliseconds(400))
    }

    /// Unchecks every room. As when the last room is unchecked, their music stops.
    func clearRooms() {
        guard !selection.isEmpty else { return }
        cleared.formUnion(selection.union(controlled))
        selection = []
        trail = []
        presetVolumes = nil
        roomsChanged(after: .zero)
    }

    /// Adds the rooms just checked to the trail. Once the listener has started over, rooms left behind that are checked again
    /// would join the new ones without their music, so they do not count.
    private func extendTrail() {
        if selection.isSubset(of: together) {
            trail = selection
        } else {
            trail.formUnion(trail.isDisjoint(with: together) ? selection.subtracting(together) : selection)
        }
    }

    private func availableRooms(in preset: Preset) -> Set<String> { Set(preset.rooms).intersection(rooms.map(\.id)) }

    func apply(_ preset: Preset) {
        let wanted = availableRooms(in: preset)
        guard !wanted.isEmpty else {
            notice = "None of the rooms in “\(preset.name)” are available right now."
            return
        }
        let isSame = wanted == selection
        // A preset of other rooms leaves the music where it is.
        if wanted.isDisjoint(with: selection) { trail = [] } else { unchecked.formUnion(selection) }
        unchecked.subtract(wanted)
        selection = wanted
        extendTrail()
        chosenPreset = preset.id
        presetVolumes = preset.volumes
        // The rooms already checked go on with their music. They are only asked again to be one group, at these volumes.
        if isSame { groupRooms(after: .zero) } else { roomsChanged(after: .zero) }
    }

    /// Ends what belongs to the rooms checked before, then groups the ones checked now.
    private func roomsChanged(after delay: Duration) {
        leaveCustomStation()
        // A pending play belongs to the selection at the tap, even if the listener changes back.
        // Once the first batch is playing, regroup() handles any coordinator handoff.
        if live, starting != nil, loading == nil { stopLoading() }
        groupRooms(after: delay)
    }

    /// Waits a moment for further taps, then groups the chosen rooms.
    private func groupRooms(after delay: Duration) {
        guard live else { return }
        withdrawGroupVolume()
        needsRegroup = true
        regroupDelay?.cancel()
        regroupDelay = Task { [weak self] in
            try? await Task.sleep(for: delay)
            if !Task.isCancelled { self?.startRegroup() }
        }
    }

    private func startRegroup() {
        guard needsRegroup, regroupWork == nil else { return }
        mayPlayOn = false
        regroupWork = Task { [weak self] in
            var grouped = false
            while let self, self.needsRegroup {
                self.needsRegroup = false
                grouped = await self.regroup()
            }
            self?.regroupWork = nil
            self?.finishBackgroundTime()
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
            // A reading taken in the meantime may show a half-made group too.
            regroups += 1
            // The balance noted last is that of the rooms before.
            isBalanceDue = true
            saveRooms()
            // A playlist still being added would go on filling the queue of a room that has left the group.
            if let loadingOn, loadingOn != leaderID { stopLoading() }
        }
        let moves: Bool?
        do {
            moves = try await musicMoves(to: target)
        } catch {
            // Nothing changes when the next room does not answer.
            speakers = [:]
            if !needsRegroup, !mayPlayOn { notice = error.localizedDescription }
            return false
        }
        guard !needsRegroup else { return false }
        // Cleared rooms stop, even if others were chosen since, and so does the last room unchecked. Rooms that could not be
        // grouped have no leader, and each plays its own music, so one that is unchecked has to be stopped there.
        var stopping = cleared
        cleared = []
        if target.isEmpty {
            stopping.formUnion(controlled)
        } else if leaderID == nil, !target.isDisjoint(with: controlled) {
            stopping.formUnion(controlled.subtracting(target))
        } else if moves != true, target.isDisjoint(with: together) {
            // Rooms unchecked go quiet as they leave the group, but none of those checked now is in it.
            stopping.formUnion(unchecked.intersection(controlled))
        }
        let stopped = stopping.isEmpty ? true : await stopMusic(in: stopping)
        if moves == nil, stopped { notice = "Sonos did not say whether the music could move to the rooms you checked, so it was not moved." }
        // Stopping can take a while, and a newer choice may be waiting.
        guard !target.isEmpty, !needsRegroup else { return stopped }
        controlled.formUnion(target)
        do {
            guard let entry = rooms.first(where: { target.contains($0.id) }) else {
                throw SonosError("Those rooms are not available right now.")
            }
            let speaker = try await speaker(for: entry)
            // The rooms join the one that has the music before it leaves, as when they are tapped slowly.
            if moves == true, let source = heirID ?? leaderID {
                together.formIntersection([source])
                _ = try await speaker.gather(target.union([source]), keeping: source)
                together = target.union([source])
                // That room may have been checked again in the meantime.
                guard !needsRegroup else { return false }
            }
            leaderID = try await speaker.gather(target, keeping: heirID ?? leaderID, last: lastLeaderID).coordinator.id
            heirID = nil
            controlled = target
            together = target
            if moves == true { await lookForMusic(with: speaker) }
            if !needsRegroup, let levels = presetVolumes {
                presetVolumes = nil
                for (id, level) in levels where target.contains(id) {
                    volumes[id] = level
                    sendVolume(.to(level), key: id)
                }
            }
            return true
        } catch {
            speakers = [:]
            // Rooms that were to leave the group may have done so. If the leader was one, the music is with those that stayed.
            // A group with none of the chosen rooms was left alone.
            if !target.isDisjoint(with: together) {
                together.formIntersection(target)
                heirID = leaderID.flatMap { together.contains($0) ? nil : together.first }
            }
            // Without a leader, rooms that were not chosen this time are left to themselves, as when grouping succeeds.
            if leaderID == nil { controlled = target }
            // A newer choice is about to replace this one, so its failure no longer matters. That music goes on matters more.
            if !needsRegroup, !mayPlayOn { notice = error.localizedDescription }
            return false
        }
    }

    /// Whether music is playing that has to be moved to `target`, because none of those rooms is in the group that has it. Nil
    /// when the speaker that may be playing does not say.
    private func musicMoves(to target: Set<String>) async throws -> Bool? {
        guard let source = heirID ?? leaderID, cleared.isEmpty, !target.isEmpty, target.isDisjoint(with: together),
              !trail.isDisjoint(with: together), together.isSubset(of: unchecked),
              let entry = rooms.first(where: { target.contains($0.id) }) else { return false }
        return try await speaker(for: entry).canHandOver(musicOf: source)
    }

    /// Tells the listener if music that was moved is not playing after about three seconds. A speaker may take a moment to go on
    /// with it.
    private func lookForMusic(with speaker: Speaker) async {
        for look in 0..<5 {
            if look > 0 { try? await Task.sleep(for: .milliseconds(400)) }
            guard !needsRegroup, let leaderID, (try? await speaker.canHandOver(musicOf: leaderID)) == false else { return }
        }
        if !needsRegroup, !mayPlayOn { notice = "The music stopped as it moved to the rooms you checked. Start it again there." }
    }

    /// Stops the music in rooms that were cleared or unchecked, and reports whether it did. If not, the listener is told.
    /// Rooms known to be playing still are then checked again, unless others were chosen, so that they can be controlled.
    private func stopMusic(in stopping: Set<String>) async -> Bool {
        // First of all the songs still being added, since adding them can start the music again.
        var unfinished: SavedItem?
        let filling = loadingOn
        if let loadingOn, stopping.contains(loadingOn) {
            if loading != nil, isRestMissing { unfinished = startingItem }
            stopLoading(quietly: true)
        }
        var failure: Error?
        do {
            let leaders = try await silence(stopping)
            // Another app may have changed who leads.
            lastLeaderID = [leaderID, lastLeaderID].compactMap { $0 }.first(where: leaders.contains) ?? leaders.first ?? lastLeaderID
        } catch {
            failure = error
            speakers = [:]
            // The rooms were cleared again in the meantime, which is about to try once more.
            if !cleared.isEmpty || (needsRegroup && selection.isEmpty) {
                cleared.formUnion(stopping)
                return false
            }
            lastLeaderID = leaderID ?? lastLeaderID
            mayPlayOn = true
            notice = "Sonos did not confirm that the music stopped. \(error.localizedDescription)"
                + (unfinished.map { " " + Self.restMessage($0) } ?? "")
            // The rooms chosen since may go on with that music.
            if !selection.isEmpty { return false }
        }
        let remaining = failure as? NotSilenced
        if selection.isEmpty { selection = (remaining?.playing ?? []).intersection(rooms.map(\.id)) }
        controlled = controlled.subtracting(stopping).union(remaining?.playing ?? [])
        if let leader = remaining?.leader {
            leaderID = leader
            together = selection
        } else {
            // Rooms of the group that were not to stop play on.
            together.subtract(stopping)
            if let leaderID, !together.contains(leaderID) { self.leaderID = together.first }
        }
        heirID = nil
        if leaderID == nil {
            nowPlaying = nil
            groupVolume = nil
        }
        // Who chose the room again finds the queue as it was left, and rooms of its group may play on.
        if failure == nil, starting == nil, let unfinished, let filling, selection.contains(filling) || !together.isEmpty {
            notice = Self.restMessage(unfinished)
        }
        return failure == nil
    }

    private static func restMessage(_ item: SavedItem) -> String { "The rest of “\(item.title)” was not added." }

    /// Any speaker can find and silence the groups the rooms are in, so if one does not answer another is asked. If three do
    /// not, it is the network.
    private func silence(_ stopping: Set<String>) async throws -> [String] {
        guard rooms.contains(where: { stopping.contains($0.id) }) else { return [] }
        let others = rooms.filter { $0.id != leaderID }
        let asked = [leader].compactMap { $0 } + others.filter { stopping.contains($0.id) } + others.filter { !stopping.contains($0.id) }
        var failure: Error?
        for room in asked.prefix(3) {
            do {
                return try await speaker(for: room).silence(stopping)
            } catch {
                failure = error
                if error is NotSilenced { break }
            }
        }
        guard let failure else { return [] }
        // The room known to lead may still do as it is asked, although Sonos leaves its group out of a reading, or it is adding
        // a playlist and answers nothing until it is done. That stops every room of the group.
        if (failure as? NotSilenced)?.playing.isEmpty != false, together.isSubset(of: stopping) {
            for room in rooms where stopping.contains(room.id) && [leaderID, heirID].contains(room.id) {
                try? await speaker(for: room).control(.pause)
            }
        }
        throw failure
    }

    // MARK: Presets

    func savePreset(named name: String, keepingVolumes: Bool) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !selection.isEmpty else { return }
        let preset = Preset(name: name, rooms: selection.sorted(), volumes: keepingVolumes ? volumes.filter { selection.contains($0.key) } : nil)
        presets.append(preset)
        chosenPreset = preset.id
        savePresets()
    }

    func rename(_ preset: Preset, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = presets.firstIndex(where: { $0.id == preset.id }) else { return }
        presets[index].name = name
        savePresets()
    }

    func delete(_ preset: Preset) {
        presets.removeAll { $0.id == preset.id }
        savePresets()
    }

    func roomNames(in preset: Preset) -> String {
        let names = preset.rooms.compactMap { id in rooms.first { $0.id == id }?.name }
        return names.isEmpty ? "Rooms unavailable" : names.joined(separator: ", ")
    }

    // MARK: Recent plays

    static let recentLimit = 5

    /// What the listener played last, newest first. What is being started leads the list, and stays there once it plays.
    var recentPlays: [RecentPlay] {
        guard let startingPlay, startingPlay.id == starting else { return played }
        return Self.adding(startingPlay, to: played)
    }

    private static func adding(_ play: RecentPlay, to plays: [RecentPlay]) -> [RecentPlay] {
        Array(([play] + plays.filter { !$0.isSame(as: play) }).prefix(recentLimit))
    }

    /// Remembers what has begun to play.
    private func note(_ play: RecentPlay) {
        unheard = nil
        played = Self.adding(play, to: played)
        store(played, Key.recent)
    }

    private var playedMusic: [SavedItem] { played.compactMap(\.music) }

    /// The playlist, album, song or station being started, if it is one.
    private var startingItem: SavedItem? { startingPlay?.id == starting ? startingPlay?.music : nil }

    /// Reads the songs of the playlists played last ahead of time, so that a long one starts at once.
    private func readSongs() {
        guard live else { return }
        let playlists = playedMusic.filter { $0.kind == .playlist }
        Task(priority: .utility) { [lists, songs] in await lists.refresh(playlists, read: songs) }
    }

    /// The station made from this catalog song, if it was played lately.
    private func recentStation(ofSong catalogID: String) -> SavedItem? {
        let id = SongStation.stationID(forSong: catalogID)
        return playedMusic.first { $0.appleIDs.contains(id) }
    }

    /// After it accepts a station, a real speaker says TRANSITIONING for a second or so, then PLAYING. Anything else plays
    /// from the queue, which holds nothing but its songs while they are being added.
    private static func isHeard(_ item: SavedItem, in playing: NowPlaying) -> Bool {
        let source = item.kind == .station ? "x-sonosapi-radio:radio%3a\(item.id.lowercased())?" : "x-rincon-queue:"
        return playing.state == "PLAYING" && playing.source.lowercased().hasPrefix(source)
    }

    // MARK: Recent searches

    static let searchLimit = 3

    /// Remembers a search of Apple Music. One made before moves to the front, however it was capitalized.
    func noteSearch(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let others = recentSearches.filter { $0.localizedCaseInsensitiveCompare(text) != .orderedSame }
        recentSearches = Array(([text] + others).prefix(Self.searchLimit))
        defaults.set(recentSearches, forKey: Key.searches)
    }

    // MARK: Playing

    /// Plays an item in the chosen rooms. Anything but a station replaces their queue. A playlist or album plays in
    /// `order`.
    func play(_ item: SavedItem, order: PlaylistOrder = .original) {
        guard !selection.isEmpty else {
            notice = "Choose a room to play in first."
            return
        }
        showsAllRooms = false
        leaveCustomStation()
        playTask?.cancel()
        let target = selection
        loadingOn = nil
        starting = item.id
        startingPlay = .music(item)
        unheard = nil
        loading = nil
        creatingStation = nil
        playTask = Task { [weak self] in
            await self?.start(item, order: order, target: target)
            guard let self, self.starting == item.id, !Task.isCancelled else { return }
            self.starting = nil
            self.loading = nil
            self.finishBackgroundTime()
        }
    }

    /// Plays the station Apple Music makes from a catalog song in the chosen rooms, as Create Station does.
    func playStation(ofSong catalogID: String, title: String, artist: String = "") {
        let resolve = songStation
        playStation(title: title, artist: artist) { try await resolve(.catalog(catalogID)) }
    }

    /// Plays the station Apple Music makes from an artist in the chosen rooms.
    func playStation(ofArtist catalogID: String, name: String) {
        let resolve = artistStation
        playStation(title: name, artist: name) { try await resolve(catalogID) }
    }

    /// Whether the song playing now is from Apple Music, so a station can be made from it.
    var canMakeStationOfCurrentSong: Bool { nowPlaying?.appleSong != nil }

    func playStationOfCurrentSong() {
        guard live, let leader, let playing = nowPlaying, playing.appleSong != nil else { return }
        let resolve = songStation
        // The song shown at the tap, even if the next one has started by the time the speaker answers.
        playStation(title: playing.title, artist: playing.artist) { [weak self] in
            guard let self, let song = try await self.speaker(for: leader).appleSong(trackURI: playing.track) else {
                throw SonosError("The song playing now is not from Apple Music.")
            }
            return try await resolve(song)
        }
    }

    /// The station is found first, then started on the rooms chosen at the tap, through the same checks as other music.
    /// Changing rooms while the station is being found cancels it.
    ///
    /// When Apple Music gives no answer about a catalog song, the station is the one played lately, which is known to
    /// exist, or else the one the song's ID names, under the song's name. That one is a guess. Sonos refuses a station
    /// Apple Music lacks, and a guess joins the recent plays only once it was heard.
    private func playStation(title: String, artist: String, find: @escaping () async throws -> SavedItem) {
        guard !selection.isEmpty else {
            notice = "Choose a room to play in first."
            return
        }
        showsAllRooms = false
        leaveCustomStation()
        playTask?.cancel()
        let target = selection
        let pending = "station-of:" + UUID().uuidString
        loadingOn = nil
        starting = pending
        unheard = nil
        loading = nil
        creatingStation = title
        playTask = Task { [weak self] in
            let item: SavedItem
            // Why Apple Music could not be asked, when the station is a guess.
            var unasked: String?
            do {
                do {
                    item = try await find()
                } catch let lookup as SongStation.Unanswered {
                    guard let self else { return }
                    if let kept = self.recentStation(ofSong: lookup.songID) {
                        item = kept
                    } else {
                        item = try lookup.station ?? SongStation.unconfirmed(songID: lookup.songID, title: title, artist: artist)
                        unasked = lookup.cause.localizedDescription
                    }
                }
            } catch {
                guard let self, !Task.isCancelled, self.starting == pending else { return }
                self.notice = error.localizedDescription
                self.starting = nil
                self.creatingStation = nil
                self.finishBackgroundTime()
                return
            }
            guard let self, !Task.isCancelled, self.starting == pending else { return }
            self.starting = item.id
            self.startingPlay = .music(item)
            await self.start(item, target: target, unasked: unasked)
            guard self.starting == item.id, !Task.isCancelled else { return }
            self.starting = nil
            self.loading = nil
            self.creatingStation = nil
            self.finishBackgroundTime()
        }
    }

    /// Returns once the item last asked for has started, with all of its songs, or failed.
    func finishStarting() async { await playTask?.value }

    /// Starts the item, and notes it once it plays. `unasked` is why Apple Music could not be asked about the song of a
    /// station that is a guess. It is told along with a refusal by Sonos, which alone would blame the country or the account.
    private func start(_ item: SavedItem, order: PlaylistOrder = .original, target: Set<String>, unasked: String? = nil) async {
        guard !Task.isCancelled, selection == target else { return }
        if leaderID == nil && !roomsBusy { needsRegroup = true }
        guard await settle(), !Task.isCancelled, selection == target, let leader else { return }
        var isStarted = false
        // Later music from the queue is no sign of an item that failed.
        defer { if !isStarted, !Task.isCancelled { unheard = nil } }
        do {
            let coordinator = try await speaker(for: leader)
            guard !Task.isCancelled, !roomsBusy, selection == target, leaderID == coordinator.id else { return }
            loadingOn = leader.id
            defer { if !Task.isCancelled, loadingOn == leader.id { loadingOn = nil } }
            switch item.kind {
            case .station:
                guard let id = AppleStationID(item.id) else { throw SonosError("“\(item.title)” is not a station Sonos can play.") }
                try await coordinator.playAppleStation(id, title: item.title, expectedRooms: target)
            case .playlist:
                let length = await lists.length(of: item) ?? defaults.dictionary(forKey: Key.earlierLengths)?[item.id] as? Int
                let result = try await coordinator.playApplePlaylist(item.appleIDs.compactMap(ApplePlaylistID.init), title: item.title, order: order,
                                                                     expectedRooms: target, expectedLength: length,
                                                                     songs: { [lists, songs] in try await lists.songs(of: item, read: songs) },
                                                                     progress: { [weak self] ready, total in await self?.report(item, ready, total) })
                await lists.note(result.added + result.skipped.count, of: item)
                sayWhatWasLeftOut(result)
            case .album:
                let result = try await coordinator.playAppleAlbum(item.appleIDs.compactMap(AppleAlbumID.init), title: item.title, order: order,
                                                                  expectedRooms: target, songs: { [songs] in try await songs(item) },
                                                                  progress: { [weak self] ready, total in await self?.report(item, ready, total) })
                sayWhatWasLeftOut(result)
            case .song:
                try await coordinator.playAppleSong(ApplePlaylistTrack(identifiers: Set(item.appleIDs), title: item.title), expectedRooms: target)
            }
            isStarted = true
            if !Task.isCancelled {
                // The reading below may already show a guess playing. Later readings look again.
                if unasked == nil { note(.music(item)) } else { unheard = item }
            }
            await refreshPlayback()
        } catch is CancellationError {
            // Someone has put other music in the queue, unless the listener has just unchecked the room that leads the
            // group: its queue empties as it leaves, which can show before the new group does.
            if !Task.isCancelled, roomsBusy, !selection.contains(leader.id) { sayTheRestWasNotAdded(item) }
        } catch let refusal as StationRefused {
            let guess = unasked.map { " Apple Music could not be asked about this song (\($0)), so the station was a guess." } ?? ""
            if !Task.isCancelled { notice = refusal.localizedDescription + guess }
        } catch {
            if !Task.isCancelled { notice = error.localizedDescription }
        }
    }

    private func sayWhatWasLeftOut(_ result: PlaylistResult) {
        // Over the years a long playlist loses a few songs to Apple Music. One or two in a hundred are no news, and would
        // come long after the music started.
        let isNews = result.added <= Speaker.wholePlaylistLimit || result.skipped.count * 50 > result.added
        if !result.skipped.isEmpty, isNews, !Task.isCancelled { notice = Self.skippedMessage(result) }
    }

    private func stopLoading(quietly: Bool = false) {
        guard let task = playTask else { return }
        task.cancel()
        if stations.busy { stations.cancel(forgetQueue: false) }
        playTask = nil
        loadingOn = nil
        unheard = nil
        if !quietly, let item = startingItem { sayTheRestWasNotAdded(item) }
        starting = nil
        loading = nil
        creatingStation = nil
        finishBackgroundTime()
    }

    private func sayTheRestWasNotAdded(_ item: SavedItem) {
        // With no room left the music has stopped, and the listener knows why.
        guard loading != nil, isRestMissing, !selection.isEmpty else { return }
        notice = "The rest of “\(item.title)” was not added, because the room it was playing in left the group."
    }

    /// A long playlist plays from its first song on, while the others are still being put in their place.
    private func report(_ item: SavedItem, _ ready: Int, _ total: Int) {
        guard !Task.isCancelled, starting == item.id else { return }
        if loading == nil {
            // Sonos can take the songs and refuse to play them, so this waits for a reading.
            unheard = item
            Task { await refreshPlayback() }
        }
        isRestMissing = ready < total
        loading = isRestMissing ? "Playing · \(ready.formatted()) of \(total.formatted()) ready" : "Playing"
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
        if !playing.isPlaying { showsAllRooms = false }
        nowPlaying = NowPlaying(state: playing.isPlaying ? "PAUSED_PLAYBACK" : "PLAYING", source: playing.source,
                                title: playing.title, artist: playing.artist, artwork: playing.artwork, track: playing.track,
                                queueIndex: playing.queueIndex, elapsed: playing.elapsed)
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
        withdrawGroupVolume()
        volumes[roomID] = level
        sendVolume(.to(level), key: roomID)
    }

    /// Moves a room's volume from where the speaker has it. The level shown can be an old one, as when someone has turned the
    /// room down since, and going by it could make the room loud all at once.
    func stepVolume(by change: Int, for roomID: String) {
        guard let level = volumes[roomID] else { return }
        let next = min(max(level + change, 0), 100)
        guard next != level else { return }
        volumes[roomID] = next
        sendVolume(.by(next - level), key: roomID)
    }

    /// Call when the listener starts moving the group volume, so the rooms keep their balance.
    func beginGroupVolume() { isBalanceDue = true }

    func setGroupVolume(_ level: Int) {
        groupVolume = level
        sendVolume(.to(level), key: Key.groupVolume)
    }

    /// Moves the group volume from where Sonos has it. Steps soon after one another, or after the slider, are one move and keep
    /// the balance from its start, since noting it anew each time would lose it bit by bit.
    func stepGroupVolume(by change: Int) {
        guard let level = groupVolume else { return }
        let next = min(max(level + change, 0), 100)
        guard next != level else { return }
        if (volumeHold[Key.groupVolume] ?? .distantPast) < Date() { beginGroupVolume() }
        groupVolume = next
        sendVolume(.by(next - level), key: Key.groupVolume)
    }

    /// Sends the newest level for a room, one request at a time, so a moving slider does not flood the speaker. Steps that wait
    /// are sent as one.
    private func sendVolume(_ change: VolumeChange, key: String) {
        volumeQueue[key] = volumeQueue[key]?.then(change) ?? change
        volumeHold[key] = Date().addingTimeInterval(3)
        // A room changed by itself has another share of the group volume from then on.
        if key != Key.groupVolume { isBalanceDue = true }
        guard live, volumeSenders[key] == nil else { return }
        volumeSenders[key] = Task {
            while let next = volumeQueue[key] {
                // It stays in the queue while it waits, so it can still be withdrawn.
                if key == Key.groupVolume, let roomSender {
                    await roomSender.value
                    continue
                }
                volumeQueue[key] = nil
                do {
                    if key == Key.groupVolume {
                        guard let leader else { break }
                        let coordinator = try await speaker(for: leader)
                        if isBalanceDue { try await noteBalance(on: coordinator) }
                        if leader.id != leaderID {
                            // The rooms were regrouped in the meantime, and the one that leads them now has not noted theirs.
                            isBalanceDue = true
                        } else if isBalanceDue {
                            // Once more, as a room was changed in the meantime.
                            volumeQueue[key] = volumeQueue[key].map(next.then) ?? next
                            continue
                        }
                        switch next {
                        case .to(let level):
                            try await coordinator.setGroupVolume(level)
                        case .by(let change):
                            let reached = VolumeChange.to(try await coordinator.changeGroupVolume(by: change))
                            if case .to(let level) = reached.then(volumeQueue[key] ?? .by(0)) { groupVolume = level }
                        }
                    } else {
                        guard let room = rooms.first(where: { $0.id == key }) else { break }
                        let speaker = try await speaker(for: room)
                        switch next {
                        case .to(let level):
                            try await speaker.setVolume(level)
                        case .by(let change):
                            // Show where the room really got to, with what was asked for since.
                            let reached = VolumeChange.to(try await speaker.changeVolume(by: change))
                            if case .to(let level) = reached.then(volumeQueue[key] ?? .by(0)) { volumes[key] = level }
                        }
                    }
                } catch {
                    volumeHold[key] = nil
                }
            }
            volumeSenders[key] = nil
            // The group volume moves every room's own volume, also that of a room changed by itself just before.
            if key == Key.groupVolume {
                for room in selection where volumeSenders[room] == nil { volumeHold[room] = nil }
                await refreshPlayback()
            }
        }
    }

    /// Sends a room's volume that the group volume has to wait for.
    private var roomSender: Task<Void, Never>? { isBalanceDue ? volumeSenders.first { $0.key != Key.groupVolume }?.value : nil }

    /// Takes back a change of the group volume that still waits for a room. What the listener asks for now goes ahead of it, and
    /// would be undone by it: the rooms of a quiet preset would get as loud as the rooms before were to be.
    private func withdrawGroupVolume() {
        guard roomSender != nil, volumeQueue.removeValue(forKey: Key.groupVolume) != nil else { return }
        volumeHold[Key.groupVolume] = nil
    }

    /// Has Sonos note how loud each room is now, as it goes by the balance it last noted. Throws when the request got lost twice:
    /// the level is then not sent, and the next one asks again.
    private func noteBalance(on coordinator: Speaker) async throws {
        // A room that has yet to get its volume would be noted with the one before, and the group would take it back there.
        while let sender = volumeSenders.first(where: { $0.key != Key.groupVolume })?.value { await sender.value }
        // Cleared first, since the listener may take hold of the slider again in the meantime.
        isBalanceDue = false
        do {
            do {
                try await coordinator.snapshotGroupVolume()
            } catch let error as URLError where error.code != .timedOut {
                try await coordinator.snapshotGroupVolume()
            }
        } catch let error as URLError {
            isBalanceDue = true
            throw error
        } catch {
            // A speaker that refuses would do so again, and the volume matters more than the balance.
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
        remote.volumes = [ids("Dining Room")[0]: 24, ids("Kitchen")[0]: 28, ids("Living Room")[0]: 22]
        remote.groupVolume = 25
        remote.presets = [Preset(name: "Downstairs", rooms: ids("Kitchen", "Living Room")),
                          Preset(name: "Dinner", rooms: ids("Kitchen", "Dining Room"), volumes: [:]),
                          Preset(name: "Everywhere", rooms: remote.rooms.map(\.id))]
        remote.nowPlaying = NowPlaying(state: "PLAYING", source: "x-rincon-queue:RINCON_SAMPLE2#0", title: "Blue in Green", artist: "Miles Davis", artwork: nil,
                                       track: "x-sonos-http:song%3a268443131.mp4?sid=204&flags=8232")
        let mix = CustomStation(name: "Late Night Jazz", seeds: [
            StationSeed(kind: .song, catalogID: "268443131", title: "Blue in Green", artist: "Miles Davis")
        ])
        remote.saveCustomStation(mix)
        remote.played = [
            .music(SavedItem(id: "pl.sample1", kind: .playlist, appleIDs: ["pl.sample1"], title: "Sunday Morning", subtitle: "Playlist · 42 songs", artwork: nil)),
            .music(SavedItem(id: "ra.sample1", kind: .station, appleIDs: ["ra.sample1"], title: "Jazz Station", subtitle: "Station", artwork: nil)),
            .station(mix),
            .music(SavedItem(id: "268443092", kind: .album, appleIDs: ["268443092"], title: "Kind of Blue", subtitle: "Album · Miles Davis", artwork: nil)),
            .music(SavedItem(id: "268443131", kind: .song, appleIDs: ["268443131"], title: "Blue in Green", subtitle: "Song · Miles Davis", artwork: nil))
        ]
        remote.recentSearches = ["Miles Davis", "Jazz Chill", "Kind of Blue"]
        remote.phase = .ready
        return remote
    }
}
#endif

extension Remote {
    var isSample: Bool { !live }
    var customStations: [CustomStation] { stations.saved }
    var customProgress: String? { stations.progress }
    var endedStation: CustomStation? { stations.ended }
    var activeStationName: String? { stations.activeName }
    var feedbackAvailable: Bool { stations.feedbackMatches(nowPlaying) }
    var currentFeedback: StationFeedback? { feedbackAvailable ? stations.feedback : nil }
    var canUndoFeedback: Bool { stations.undoTitle != nil }
    var undoFeedbackTitle: String? { stations.undoTitle }

    func saveCustomStation(_ station: CustomStation) {
        stations.save(station)
        guard let index = played.firstIndex(where: { $0.isSame(as: .station(station)) }) else { return }
        played[index] = .station(station)
        store(played, Key.recent)
    }

    func deleteCustomStation(_ station: CustomStation) {
        if starting == station.id.uuidString || stations.owns(station) { leaveCustomStation() }
        stations.delete(station)
        guard played.contains(where: { $0.isSame(as: .station(station)) }) else { return }
        played.removeAll { $0.isSame(as: .station(station)) }
        store(played, Key.recent)
    }

    func clearStationHistory() { stations.history.clear() }
    func undoFeedback() { stations.undoFeedback() }

    func giveFeedback(_ feedback: StationFeedback, for displayed: NowPlaying? = nil) {
        guard live, !roomsBusy, let reading = nowPlaying, let leader,
              let speaker = speakers[leader.id + leader.location.absoluteString] else { return }
        if let displayed {
            guard displayed.source == reading.source, displayed.track == reading.track,
                  displayed.queueIndex == reading.queueIndex else { return }
        }
        stations.rate(feedback, for: reading, on: speaker) { [weak self] in await self?.refreshPlayback() }
    }

    func customStationOfCurrentSong() async -> CustomStation? {
        guard let playing = nowPlaying, let leader else { return nil }
        if !live, case .catalog(let id) = playing.appleSong {
            return draft(id, title: playing.title, artist: playing.artist)
        }
        do {
            guard let reference = try await speaker(for: leader).appleSong(trackURI: playing.track) else {
                throw SonosError("The song playing now is not from Apple Music.")
            }
            if case .catalog(let id) = reference { return draft(id, title: playing.title, artist: playing.artist) }
            let song = try await stations.resolve(reference)
            return draft(song.id, title: song.title, artist: song.artist)
        } catch {
            if !Task.isCancelled { notice = error.localizedDescription }
            return nil
        }
    }

    /// A custom station to edit and play, made from a song found in Apple Music.
    func customStation(of song: SongChoice) -> CustomStation { draft(song.catalogID, title: song.item.title, artist: song.artist) }

    /// The same, made from an artist.
    func customStation(ofArtist catalogID: String, name: String) -> CustomStation {
        draft(StationSeed(kind: .artist, catalogID: catalogID, title: name))
    }

    private func draft(_ id: String, title: String, artist: String) -> CustomStation {
        draft(StationSeed(kind: .song, catalogID: id, title: title, artist: artist))
    }

    private func draft(_ seed: StationSeed) -> CustomStation {
        CustomStation(name: seed.title.isEmpty ? "Custom Station" : "\(seed.title) Mix", seeds: [seed])
    }

    private func leaveCustomStation() {
        if stations.busy { stopLoading(quietly: true) }
        stations.cancel(forgetQueue: true)
        stationToEdit = nil
    }

    func playCustomStation(_ station: CustomStation) { startCustomStation(station, action: .start) }

    func continueCustomStation() {
        guard let endedStation, starting == nil else { return }
        startCustomStation(endedStation, action: .resumeEnded)
    }

    private func startCustomStation(_ station: CustomStation, action: StationPlayback.Action) {
        guard !selection.isEmpty else { notice = "Choose a room to play in first."; return }
        guard !station.seeds.isEmpty else { notice = "Add a song or artist to this station first."; return }
        // A refill is the app's own doing, and the listener may be choosing rooms.
        if action != .refill { showsAllRooms = false }
        guard live else { return }
        playTask?.cancel()
        let target = selection
        stationToEdit = nil
        starting = station.id.uuidString
        // Going on with a station that plays is no new play.
        startingPlay = action == .refill ? nil : .station(station)
        unheard = nil
        loading = nil
        loadingOn = nil
        creatingStation = nil
        stations.begin(action)
        playTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled {
                    self.stations.finish()
                    self.starting = nil
                    self.loadingOn = nil
                    self.finishBackgroundTime()
                }
            }
            if action == .start, self.leaderID == nil && !self.roomsBusy { self.needsRegroup = true }
            guard await self.settle(), !Task.isCancelled, self.selection == target, let leader = self.leader else { return }
            do {
                let speaker = try await self.speaker(for: leader)
                guard !Task.isCancelled, !self.roomsBusy, self.selection == target, self.leaderID == speaker.id else { return }
                self.loadingOn = speaker.id
                let message = try await self.stations.load(station, on: speaker, rooms: target, action: action,
                                                           savedMusic: self.playedMusic, lists: self.lists) { [weak self] in
                    if action != .refill { self?.note(.station(station)) }
                    Task { await self?.refreshPlayback() }
                }
                guard !Task.isCancelled else { return }
                if let message {
                    self.notice = message
                    self.stationToEdit = station
                }
            } catch is CancellationError {
                guard !Task.isCancelled else { return }
                self.stations.loseQueue()
                self.notice = "The rooms, source or queue changed. The station stopped adding songs."
            } catch is StationEnded {
                // The next reading offers Continue. The speaker decides when to stop.
            } catch {
                guard !Task.isCancelled else { return }
                // A refill that failed is tried again while the music plays on.
                if action != .refill {
                    self.notice = error.localizedDescription
                    self.stationToEdit = station
                }
            }
            guard !Task.isCancelled else { return }
            self.stations.finish()
            await self.refreshPlayback()
        }
    }
}
