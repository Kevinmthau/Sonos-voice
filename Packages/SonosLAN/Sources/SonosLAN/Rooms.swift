import Foundation

/// Not all music was stopped, or Sonos did not say that it was.
public struct NotSilenced: LocalizedError {
    /// The rooms known to be playing still. Empty when Sonos only did not answer.
    public let playing: Set<String>
    /// The room that leads them, when they are in one group.
    public let leader: String?
    let reason: Error
    public var errorDescription: String? { reason.localizedDescription }
}

public enum TransportCommand: String, Sendable { case play = "Play", pause = "Pause", next = "Next", previous = "Previous" }

extension Speaker {
    /// Sends a transport command to the group this speaker coordinates.
    public func control(_ command: TransportCommand) async throws {
        _ = try await av(command.rawValue, command == .play ? [("Speed", "1")] : [])
    }

    /// This room's own volume, 0 to 100.
    public func volume() async throws -> Int {
        try await soap("RenderingControl", "GetVolume", [("InstanceID", "0"), ("Channel", "Master")]).number("CurrentVolume")
    }

    public func setVolume(_ value: Int) async throws {
        guard (0...100).contains(value) else { throw SonosError("Volume must be between 0 and 100.") }
        _ = try await soap("RenderingControl", "SetVolume", [("InstanceID", "0"), ("Channel", "Master"), ("DesiredVolume", String(value))])
    }

    /// Moves this room's own volume up or down from where it is, and returns the level it got to. Sonos stops at 0 and 100.
    public func changeVolume(by change: Int) async throws -> Int {
        try await soap("RenderingControl", "SetRelativeVolume", [("InstanceID", "0"), ("Channel", "Master"), ("Adjustment", String(change))])
            .number("NewVolume")
    }

    /// The volume of the whole group this speaker coordinates.
    public func groupVolume() async throws -> Int {
        try await soap("GroupRenderingControl", "GetGroupVolume", [("InstanceID", "0")]).number("CurrentVolume")
    }

    /// Records each room's share of the group volume. Call it once before a run of `setGroupVolume` and `changeGroupVolume`
    /// calls, so the rooms keep their balance while the group volume moves.
    public func snapshotGroupVolume() async throws {
        _ = try await soap("GroupRenderingControl", "SnapshotGroupVolume", [("InstanceID", "0")])
    }

    public func setGroupVolume(_ value: Int) async throws {
        guard (0...100).contains(value) else { throw SonosError("Volume must be between 0 and 100.") }
        _ = try await soap("GroupRenderingControl", "SetGroupVolume", [("InstanceID", "0"), ("DesiredVolume", String(value))])
    }

    /// Moves the group volume up or down from where it is, and returns the level it got to. Sonos stops at 0 and 100.
    public func changeGroupVolume(by change: Int) async throws -> Int {
        try await soap("GroupRenderingControl", "SetRelativeGroupVolume", [("InstanceID", "0"), ("Adjustment", String(change))]).number("NewVolume")
    }

    /// Whether every room of the group this speaker coordinates is muted.
    public func groupMuted() async throws -> Bool {
        try await soap("GroupRenderingControl", "GetGroupMute", [("InstanceID", "0")]).value("CurrentMute") == "1"
    }

    public func setGroupMuted(_ muted: Bool) async throws {
        _ = try await soap("GroupRenderingControl", "SetGroupMute", [("InstanceID", "0"), ("DesiredMute", muted ? "1" : "0")])
    }

    /// Whether a group in this state is heard. It is only getting its next song while it is `TRANSITIONING`.
    static func makesSound(_ state: String) -> Bool { state == "PLAYING" || state == "TRANSITIONING" }

    /// Whether the group this speaker coordinates plays the sound of a TV.
    private func playsTV() async throws -> Bool {
        try await av("GetMediaInfo").value("CurrentURI").hasPrefix("x-sonos-htastream:")
    }

    /// What is heard from a group that was asked to be quiet. The sound of a TV cannot be paused.
    private enum Sound { case none, tv, music(Error), unknown(Error) }

    /// Pauses the group this speaker coordinates.
    ///
    /// Sonos can refuse to pause a group that is not playing, and its answer can get lost. The group is quiet when that is
    /// seen twice in a row, as it may not have got to its song yet. A song that is only starting is given about three
    /// seconds. Music that Sonos still will not pause is stopped.
    private func quiet() async -> Sound {
        func isTV() async -> Bool { (try? await playsTV()) == true }
        var refusals = 0, losses = 0, silences = 0
        while true {
            do {
                try await control(.pause)
                return await isTV() ? .tv : .none
            } catch {
                let state = await transportState()
                silences = state.map(Self.makesSound) == false ? silences + 1 : 0
                if silences == 2 { return .none }
                if silences == 0, state != nil, await isTV() { return .tv }
                if error is URLError { losses += 1 } else { refusals += 1 }
                let failure = state == nil ? Sound.unknown(error) : .music(error)
                if refusals == 10 || (refusals > 1 && state == "PLAYING") {
                    if (try? await av("Stop")) != nil { return .none }
                    return await transportState().map(Self.makesSound) == false ? .none : failure
                }
                // A speaker that takes too long twice in a row is not there. Other losses can be a moment of bad Wi-Fi.
                let isGone = state == nil && (error as? URLError)?.code == .timedOut
                if losses == 3 || isGone { return failure }
            }
            try? await Task.sleep(for: .milliseconds(300))
            if Task.isCancelled { return .unknown(CancellationError()) }
        }
    }
}

extension Speaker {
    /// Joins this room to the group led by `coordinator`. It then plays whatever that group plays.
    public func join(coordinator: RoomMember) async throws {
        let reading = try await household()
        let household = reading.groups
        guard let target = household.first(where: { $0.coordinator.id == coordinator.id }),
              household.contains(where: { $0.rooms.contains { $0.id == id } }) else {
            if !reading.complete { throw Self.regrouping }
            throw SonosError("Both rooms must be available in the same household.")
        }
        if target.members.contains(where: { $0.id == id }) { return }
        try await requestJoin(coordinator.id)
        _ = try await waitForHousehold { household in
            household.contains { $0.coordinator.id == coordinator.id && $0.members.contains { $0.id == self.id } }
        }
    }

    /// Takes this room out of its group. The room goes quiet. If it led the group, Sonos hands the music
    /// to one of the rooms that stay.
    public func leaveGroup() async throws {
        let reading = try await household()
        guard let current = reading.groups.first(where: { $0.rooms.contains { $0.id == id } }) else {
            if !reading.complete { throw Self.regrouping }
            throw SonosError("The room is unavailable.")
        }
        if current.coordinator.id == id && current.rooms.count == 1 { return }
        try await requestLeave()
        _ = try await waitForHousehold { Self.standsAlone(self.id, in: $0) }
    }

    private func requestJoin(_ coordinatorID: String) async throws {
        _ = try await av("SetAVTransportURI", [("CurrentURI", "x-rincon:\(coordinatorID)"), ("CurrentURIMetaData", "")])
    }

    private func requestLeave() async throws {
        _ = try await av("BecomeCoordinatorOfStandaloneGroup")
    }

    private static func standsAlone(_ room: String, in household: [RoomGroup]) -> Bool {
        household.contains { $0.coordinator.id == room && $0.rooms.count == 1 }
    }

    static let regrouping = SonosError("Sonos is still regrouping rooms. Try again in a moment.")

    /// Reads the household until it lists every group in full and `done` holds, and returns that reading.
    /// A reading that leaves out a group would make the rooms of that group look absent.
    private func waitForHousehold(_ done: ([RoomGroup]) -> Bool) async throws -> [RoomGroup] {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            let reading = try await household()
            if reading.complete && done(reading.groups) { return reading.groups }
            guard ContinuousClock.now < deadline else { throw SonosError("Sonos has not confirmed the new group. Try again.") }
            try await Task.sleep(for: .milliseconds(150))
        }
    }

    /// Connects to each room at once. The rooms' own addresses answer their own actions.
    private func members(_ rooms: [RoomMember]) async throws -> [String: Speaker] {
        try await withThrowingTaskGroup(of: Speaker.self) { group in
            for room in rooms {
                group.addTask {
                    if room.id == id { return self }
                    let speaker = try await Speaker.connect(room.location, session: session)
                    guard speaker.id == room.id else { throw SonosError("\(room.name) changed address. Try again.") }
                    return speaker
                }
            }
            var found: [String: Speaker] = [:]
            for try await speaker in group { found[speaker.id] = speaker }
            return found
        }
    }

    /// Sends `action` to each speaker at once.
    private static func each(_ speakers: [Speaker], _ action: @escaping @Sendable (Speaker) async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for speaker in speakers { group.addTask { try await action(speaker) } }
            try await group.waitForAll()
        }
    }

    /// Makes `rooms` one group and returns it. Any speaker in the household can be asked.
    ///
    /// `previous` is a room of the group the listener was controlling. When that group shares a room with
    /// `rooms`, it keeps its music: the rooms no longer wanted leave it and go quiet, and the new rooms join.
    /// Otherwise the wanted rooms are separated from any other rooms they were grouped with, and those other
    /// rooms keep playing. `last` led the rooms that were silenced last and still has their queue, so it leads unless
    /// another of the rooms is playing.
    ///
    /// Rooms that move are asked at the same time, and the household is read again only to confirm a change.
    public func gather(_ rooms: Set<String>, keeping previous: String? = nil, last: String? = nil) async throws -> RoomGroup {
        let reading = try await household()
        var household = reading.groups
        func group(of room: String) -> RoomGroup? { household.first { $0.members.contains { $0.id == room } } }
        func isWanted(_ room: RoomMember) -> Bool { room.invisible || rooms.contains(room.id) }
        func finished(_ household: [RoomGroup]) -> RoomGroup? {
            household.first { rooms.contains($0.coordinator.id) && Set($0.rooms.map(\.id)) == rooms }
        }
        let wanted = household.flatMap(\.rooms).filter { rooms.contains($0.id) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        guard !wanted.isEmpty, wanted.count == rooms.count else {
            if !reading.complete { throw Self.regrouping }
            throw SonosError("Some of those rooms are not available right now.")
        }
        if let done = finished(household) { return done }
        var connected: [String: Speaker] = [id: self]
        func members(_ rooms: [RoomMember]) async throws -> [String: Speaker] {
            connected.merge(try await self.members(rooms.filter { connected[$0.id] == nil })) { old, _ in old }
            return connected
        }

        var leader: RoomMember?
        if let previous, let kept = group(of: previous), let staying = kept.rooms.first(where: { rooms.contains($0.id) }) {
            let leaving = kept.rooms.filter { !rooms.contains($0.id) }
            if !leaving.isEmpty {
                let speakers = try await members(leaving)
                // The rooms that follow leave first, so the leader hands its music to a room that stays.
                let followers = leaving.filter { $0.id != kept.coordinator.id }.compactMap { speakers[$0.id] }
                try await Self.each(followers) { try await $0.requestLeave() }
                // The connections include rooms that stay, this one among them, so ask only a leader that leaves.
                if leaving.contains(where: { $0.id == kept.coordinator.id }), let coordinator = speakers[kept.coordinator.id] {
                    if !followers.isEmpty {
                        household = try await waitForHousehold { now in followers.allSatisfy { Self.standsAlone($0.id, in: now) } }
                    }
                    try await coordinator.requestLeave()
                }
                household = try await waitForHousehold { now in leaving.allSatisfy { Self.standsAlone($0.id, in: now) } }
            }
            if let coordinator = group(of: staying.id)?.coordinator, rooms.contains(coordinator.id) { leader = coordinator }
        }
        if leader == nil {
            // A room that already leads only wanted rooms can stay as it is. Prefer one that is playing, then the one that
            // led last, which still has its queue.
            let leading = wanted.filter { room in
                group(of: room.id).map { $0.coordinator.id == room.id && $0.members.allSatisfy(isWanted) } == true
            }
            leader = leading.first
            if leading.count > 1 {
                let speakers = try await members(leading)
                let playing = await withTaskGroup(of: String?.self) { group in
                    for speaker in leading.compactMap({ speakers[$0.id] }) {
                        group.addTask { await speaker.transportState().map(Self.makesSound) == true ? speaker.id : nil }
                    }
                    var found = Set<String>()
                    for await id in group { if let id { found.insert(id) } }
                    return found
                }
                leader = leading.first { playing.contains($0.id) } ?? leading.first { $0.id == last } ?? leader
            }
        }
        if leader == nil {
            // Every wanted room is grouped with a room that is not wanted. Take one out to lead.
            let first = wanted[0]
            try await members([first])[first.id]?.requestLeave()
            household = try await waitForHousehold { Self.standsAlone(first.id, in: $0) }
            leader = first
        }
        guard let leader else { throw SonosError("Sonos could not choose a room to lead the group.") }

        let moving = wanted.filter { group(of: $0.id)?.coordinator.id != leader.id }
        if !moving.isEmpty {
            let speakers = try await members(moving)
            // A room that leads other rooms hands them its music before it moves. The room that inherits it
            // may itself be moving, so look again until no moving room leads others.
            for _ in 0..<moving.count {
                let leadingOthers = moving.filter { room in
                    group(of: room.id).map { $0.coordinator.id == room.id && $0.rooms.count > 1 } == true
                }
                if leadingOthers.isEmpty { break }
                try await Self.each(leadingOthers.compactMap { speakers[$0.id] }) { try await $0.requestLeave() }
                household = try await waitForHousehold { now in leadingOthers.allSatisfy { Self.standsAlone($0.id, in: now) } }
            }
            try await Self.each(moving.compactMap { speakers[$0.id] }) { try await $0.requestJoin(leader.id) }
            household = try await waitForHousehold { finished($0) != nil }
        }

        guard let result = finished(household), result.coordinator.id == leader.id else {
            throw SonosError("Sonos did not finish grouping those rooms. Try again.")
        }
        return result
    }

    /// Does `work`, and does it once more if a request got lost, as in a moment of bad Wi-Fi. A speaker that takes too long is
    /// not asked again.
    private static func retrying<T>(_ work: () async throws -> T) async throws -> T {
        do { return try await work() } catch let error as URLError where error.code != .timedOut {
            try await Task.sleep(for: .milliseconds(300))
            return try await work()
        }
    }

    /// Whether the group that `room` is in plays music that other rooms can take over from it. The sound of a TV stays with its
    /// speaker. Nil when Sonos or the group's leader does not say. Any speaker in the household can be asked.
    public func canHandOver(musicOf room: String) async throws -> Bool? {
        func leader(in household: [RoomGroup]) -> RoomMember? {
            household.first { $0.members.contains { $0.id == room } }?.coordinator
        }
        let reading = try await Self.retrying { try await household() }
        var found = leader(in: reading.groups)
        if found == nil, !reading.complete {
            // Sonos is still regrouping the rooms.
            guard let settled = try? await waitForHousehold({ _ in true }) else { return nil }
            found = leader(in: settled)
        }
        guard let found else { return false }
        do {
            guard let coordinator = try await Self.retrying({ try await members([found]) })[found.id] else { return nil }
            func state() async throws -> String {
                try await Self.retrying { try await coordinator.av("GetTransportInfo").value("CurrentTransportState") }
            }
            var now = try await state()
            if now == "STOPPED" {
                // It may only not have got to its next song yet.
                try await Task.sleep(for: .milliseconds(300))
                now = try await state()
            }
            guard Self.makesSound(now) else { return false }
            return try await !Self.retrying { try await coordinator.playsTV() }
        } catch { return nil }
    }

    /// Takes `leaving` out of `group`, and returns why some may still be with other rooms, and which of them are known to be,
    /// as they answered. Each is asked on its own, so one that does not answer keeps no other there.
    private func release(_ leaving: Set<String>, from group: RoomGroup) async -> (staying: Set<String>, reason: Error)? {
        let rooms = group.rooms.filter { leaving.contains($0.id) }
        var failure: Error?
        var unanswered: Set<String> = []
        // The leader goes last, so it hands its music to a room that stays.
        for part in [rooms.filter { $0.id != group.coordinator.id }, rooms.filter { $0.id == group.coordinator.id }] where !part.isEmpty {
            let failures = await withTaskGroup(of: (String, Error?).self) { tasks in
                for room in part {
                    tasks.addTask {
                        do {
                            try await Self.retrying { try await members([room])[room.id]?.requestLeave() }
                            return (room.id, nil)
                        } catch { return (room.id, error) }
                    }
                }
                var found: [String: Error] = [:]
                for await (id, error) in tasks { found[id] = error }
                return found
            }
            failure = failure ?? failures.values.first
            unanswered.formUnion(failures.filter { $0.value is URLError }.keys)
            do {
                _ = try await waitForHousehold { now in part.allSatisfy { failures[$0.id] != nil || Self.standsAlone($0.id, in: now) } }
            } catch { failure = failure ?? error }
        }
        guard let failure else { return nil }
        let now = (try? await household().groups) ?? []
        let staying = leaving.filter { !Self.standsAlone($0, in: now) }
        return staying.isEmpty ? nil : (staying.subtracting(unanswered), failure)
    }

    /// Stops the music in `rooms` and takes them apart, as when they leave their group one by one. Any speaker in the
    /// household can be asked.
    ///
    /// A group of only these rooms is paused, and the room that led it keeps its queue. Rooms grouped with any others
    /// leave them, and those others keep playing. Rooms that are off are passed over. Every group is tried before
    /// `NotSilenced` is thrown for those whose music may go on. Returns the rooms that led groups of only these rooms, and
    /// so have their queues.
    @discardableResult
    public func silence(_ rooms: Set<String>) async throws -> [String] {
        let reading = try await household()
        var household = reading.groups
        var failures: [NotSilenced] = []
        let listed = Set(household.flatMap(\.rooms).map(\.id))
        if !reading.complete, !rooms.isSubset(of: listed) {
            do {
                household = try await waitForHousehold { _ in true }
            } catch {
                failures.append(NotSilenced(playing: [], leader: nil, reason: error))
            }
        }
        let groups = household.filter { $0.rooms.contains { rooms.contains($0.id) } }
        // Coming apart takes a while, so all the music stops first.
        let sounds = await withTaskGroup(of: (String, Sound).self) { tasks in
            for group in groups where group.rooms.allSatisfy({ rooms.contains($0.id) }) {
                tasks.addTask {
                    do {
                        return (group.id, try await members([group.coordinator])[group.coordinator.id]?.quiet() ?? .none)
                    } catch { return (group.id, .unknown(error)) }
                }
            }
            return await tasks.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
        var leaders: [String] = []
        for group in groups {
            let leader = group.coordinator.id
            let listed = Set(group.rooms.map(\.id))
            // A room with others to leave the music to goes too. Otherwise the leader stays where it is, with its queue.
            let isShared = !listed.isSubset(of: rooms)
            let leaving = listed.intersection(rooms).subtracting(isShared ? [] : [leader])
            switch sounds[group.id] {
            case .some(.none):
                leaders.append(leader)
                // It does no harm if rooms that are quiet stay together after all.
                _ = await release(leaving, from: group)
            case .music(let error): failures.append(NotSilenced(playing: listed, leader: leader, reason: error))
            case .unknown(let error):
                failures.append(NotSilenced(playing: [], leader: nil, reason: error))
                // The others go quiet when they leave a leader that does not answer.
                _ = await release(leaving, from: group)
            case .tv, nil:
                // The rooms leave the TV, or the others in the group. They are quiet once they have.
                guard let (staying, reason) = await release(leaving, from: group) else { continue }
                if staying.isEmpty {
                    failures.append(NotSilenced(playing: [], leader: nil, reason: reason))
                    continue
                }
                let now = try? await self.household().groups.first { $0.rooms.contains { staying.contains($0.id) } }
                let coordinator = now?.coordinator ?? group.coordinator
                let state = try? await members([coordinator])[coordinator.id]?.transportState()
                if let state, !Self.makesSound(state) { continue }
                let playing = isShared ? staying : staying.union([leader])
                // Rooms in a group led by one that was not silenced are not the listener's to control.
                failures.append(NotSilenced(playing: state == nil ? [] : playing, leader: playing.contains(coordinator.id) ? coordinator.id : nil,
                                            reason: reason))
            }
        }
        if let first = failures.first {
            let playing = failures.filter { !$0.playing.isEmpty }
            throw NotSilenced(playing: playing.reduce(into: []) { $0.formUnion($1.playing) }, leader: playing.count == 1 ? playing[0].leader : nil,
                              reason: first.reason)
        }
        return leaders
    }
}
