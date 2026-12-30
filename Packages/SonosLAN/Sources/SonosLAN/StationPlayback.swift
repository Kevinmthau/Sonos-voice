import Foundation

/// The session still owns the queue, but Sonos is no longer playing it. Another start needs a listener's tap.
public struct StationEnded: Error { public init() {} }

/// Read before looking for music. A start is conditional on the same group, source and queue still being there. The song
/// may be another one by then.
public struct StationSnapshot: Sendable {
    public let playing: NowPlaying
    public var source: String { playing.source }
    public var householdID: String { target.householdID }
    fileprivate let target: StationTarget
    fileprivate let version: QueueVersion
}

/// What the speaker accepted, in queue order. Persist this after each addition. A receipt by itself never
/// authorizes a command. Verify it against the speaker again, including after returning to the app.
public struct StationQueue: Codable, Sendable, Equatable {
    public var coordinator: String { target.coordinator }
    public var rooms: Set<String> { target.rooms }
    public var householdID: String { target.householdID }
    public fileprivate(set) var revision: Int
    public fileprivate(set) var catalogIDs: [String]
    /// Identifies a reading during an in-flight addition. A full verification is still required for writes.
    public func matches(_ reading: NowPlaying) -> Bool {
        guard reading.source == "x-rincon-queue:\(coordinator)#0", let number = reading.queueIndex,
              number > 0, number <= catalogIDs.count else { return false }
        return AppleSongReference(trackURI: reading.track, serviceID: serviceID) == .catalog(catalogIDs[number - 1])
    }

    fileprivate let target: StationTarget
    fileprivate let serviceID: String
    fileprivate var version: QueueVersion { QueueVersion(length: catalogIDs.count, revision: revision) }
}

private struct StationTarget: Codable, Sendable, Equatable {
    let householdID: String
    let coordinator: String
    let rooms: Set<String>
    let groupID: String
}

private struct QueueVersion: Equatable, Sendable {
    let length: Int
    let revision: Int
}

private extension ServiceResource {
    /// An item key alone is ambiguous between music services.
    func matchesStationTrack(_ address: String) -> Bool {
        guard let sid = URLComponents(string: uri)?.queryItems?.first(where: { $0.name == "sid" })?.value,
              let expected = AppleSongReference(trackURI: uri) else { return false }
        return AppleSongReference(trackURI: address, serviceID: sid) == expected
    }
}

extension Speaker {
    public func householdID() async throws -> String {
        let household = try await soap("DeviceProperties", "GetHouseholdID").value("CurrentHouseholdID")
        guard !household.isEmpty else { throw SonosError("Sonos did not identify this household.") }
        return household
    }

    private func stationTarget(_ rooms: Set<String>) async throws -> StationTarget {
        async let household = householdID()
        guard let group = try await groups().first(where: { $0.coordinator.id == id }),
              group.coordinator.location.host == location.host, group.coordinator.location.port == location.port,
              Set(group.rooms.map(\.id)) == rooms else { throw CancellationError() }
        return try await StationTarget(householdID: household, coordinator: id, rooms: rooms, groupID: group.id)
    }

    public func stationSnapshot(expectedRooms: Set<String>) async throws -> StationSnapshot {
        await finishQueueAdds()
        try Task.checkCancellation()
        async let target = stationTarget(expectedRooms)
        async let playing = nowPlaying()
        let page = try await browseQueue(from: 0, count: 1)
        let version = try QueueVersion(length: page.number("TotalMatches"), revision: page.number("UpdateID"))
        // A revision of zero is a wildcard in Sonos write requests.
        guard version.length == 0 || version.revision != 0 else { throw CancellationError() }
        return try await StationSnapshot(playing: playing, target: target, version: version)
    }

    /// The entire ordered queue must agree when returning, refilling or skipping. While loading continuously,
    /// the revision in every AddMultipleURIsToQueue request protects the already verified prefix.
    public func verifyStationQueue(_ queue: StationQueue) async throws -> NowPlaying {
        try Task.checkCancellation()
        guard !queue.catalogIDs.isEmpty, queue.revision != 0, queue.coordinator == id else { throw CancellationError() }
        var index = 0
        while index < queue.catalogIDs.count {
            let page = try await browseQueue(from: index, count: 100)
            guard try page.number("TotalMatches") == queue.catalogIDs.count, try page.number("UpdateID") == queue.revision else {
                throw CancellationError()
            }
            let entries = try Element.parse(page.value("Result")).children
            guard !entries.isEmpty else { throw CancellationError() }
            for entry in entries {
                guard index < queue.catalogIDs.count,
                      AppleSongReference(trackURI: try entry.value("res"), serviceID: queue.serviceID) == .catalog(queue.catalogIDs[index]) else {
                    throw CancellationError()
                }
                index += 1
            }
        }
        async let target = stationTarget(queue.rooms)
        async let mode = av("GetTransportSettings")
        let playing = try await nowPlaying()
        guard try await target == queue.target, try await mode.value("PlayMode") == "NORMAL",
              playing.source == queueURI else { throw CancellationError() }
        // At the end the track number may be zero, or back at one. Neither is a reason to play.
        if playing.state == "PLAYING" || playing.state == "PAUSED_PLAYBACK" {
            guard queue.matches(playing) else { throw CancellationError() }
        }
        try Task.checkCancellation()
        return playing
    }

    /// One-based index of the track the listener disliked. Never retry a Next whose answer was lost.
    public func skipStationTrack(in queue: StationQueue, at index: Int) async throws {
        let playing = try await verifyStationQueue(queue)
        guard playing.state == "PLAYING", playing.queueIndex == index else { return }
        // A natural advance while checking the queue must not turn one thumbs down into two skips.
        async let ownership = checkStation(queue.target, source: queueURI, version: queue.version, normal: true)
        let current = try await nowPlaying()
        _ = try await ownership
        guard current.state == "PLAYING", current.queueIndex == index, current.track == playing.track else { return }
        try Task.checkCancellation()
        try await control(index == queue.catalogIDs.count ? .pause : .next)
    }

    public typealias StationProgress = @Sendable (StationQueue) async -> Void

    /// Start on the first accepted song. A refusal leaves the old source and queue in place until one is accepted.
    @discardableResult
    public func playStationTracks(_ tracks: [ApplePlaylistTrack], replacing snapshot: StationSnapshot,
                                  progress: StationProgress = { _ in }) async throws -> PlaylistResult {
        try await loadStation(tracks, replacing: snapshot, extending: nil, progress: progress)
    }

    /// Never selects a source, seeks, changes modes or asks for playback, even if the queue has stopped.
    @discardableResult
    public func appendStationTracks(_ tracks: [ApplePlaylistTrack], to queue: StationQueue,
                                    progress: StationProgress = { _ in }) async throws -> PlaylistResult {
        try await loadStation(tracks, replacing: nil, extending: queue, progress: progress)
    }

    private func loadStation(_ tracks: [ApplePlaylistTrack], replacing snapshot: StationSnapshot?, extending original: StationQueue?,
                             progress: StationProgress) async throws -> PlaylistResult {
        await finishQueueAdds()
        try Task.checkCancellation()
        guard let target = snapshot?.target ?? original?.target, target.coordinator == id else { throw CancellationError() }
        let context = try await appleContext().context
        var queue = original ?? StationQueue(revision: 0, catalogIDs: [], target: target, serviceID: context.serviceID)
        if let original {
            guard original.serviceID == context.serviceID else { throw CancellationError() }
            _ = try await verifyStationQueue(original)
        }
        var seen = Set(queue.catalogIDs)
        if let playing = snapshot?.playing, playing.isPlaying,
           case .catalog(let current) = AppleSongReference(trackURI: playing.track, serviceID: context.serviceID) {
            seen.insert(current)
        }
        let found = try context.songs(tracks)
        var skipped = found.unidentified
        let songs = found.resources.filter { song in
            guard case .catalog(let id) = AppleSongReference(trackURI: song.uri, serviceID: context.serviceID),
                  seen.insert(id).inserted else {
                skipped.append(song.title)
                return false
            }
            return true
        }
        do {
            return try await addSongs(songs, leftOut: skipped, title: "Custom Station",
                                      allowEmptyBatch: true, alreadyPlaying: original != nil) { song, _, _ in
                let before = queue.catalogIDs.isEmpty ? snapshot : nil
                return try await addStationSong(song, replacing: before, queue: queue)
            } accepted: { song, _, length, revision in
                guard case .catalog(let id) = AppleSongReference(trackURI: song.uri, serviceID: context.serviceID) else {
                    throw CancellationError()
                }
                if queue.catalogIDs.isEmpty, let snapshot {
                    queue.revision = try await startStation(snapshot, version: QueueVersion(length: length, revision: revision), first: song)
                } else {
                    queue.revision = revision
                }
                queue.catalogIDs.append(id)
                await progress(queue)
            }
        } catch let refusal as SongsRefused {
            throw SonosError("Sonos could not add the station’s songs (error \(refusal.code)). Check that Apple Music plays in the Sonos app.")
        } catch let fault as SOAPFault where fault.code == Self.staleRevision {
            throw CancellationError()
        }
    }

    /// Verify the target just before each write, including retries. Use the queue's own revision check on
    /// every add and remove. Sonos has no equivalent atomic group or source condition for transport commands.
    private func checkStation(_ target: StationTarget, source: String, version: QueueVersion, normal: Bool,
                              last: ServiceResource? = nil, afterShuffle: Bool = false) async throws -> QueueVersion {
        try Task.checkCancellation()
        async let group = stationTarget(target.rooms)
        async let media = av("GetMediaInfo")
        async let page = browseQueue(from: max(0, version.length - 1), count: 1)
        if normal, try await av("GetTransportSettings").value("PlayMode") != "NORMAL" { throw CancellationError() }
        let result = try await page
        let actual = try QueueVersion(length: result.number("TotalMatches"), revision: result.number("UpdateID"))
        guard try await group == target, try await media.value("CurrentURI") == source,
              actual.length == version.length,
              actual.revision == version.revision || (afterShuffle && actual.revision == version.revision + 1) else {
            throw CancellationError()
        }
        if let last {
            guard let uri = try Element.parse(result.value("Result")).children.first?.child("res")?.text,
                  last.matchesStationTrack(uri) else { throw CancellationError() }
        }
        try Task.checkCancellation()
        return actual
    }

    /// Whether a queue that has stopped is where it ends up by itself: at no song, back at its first or still at its last.
    /// Anywhere else someone has stopped it.
    private func isAtQueueEnd(length: Int) async throws -> Bool {
        let track = try await av("GetPositionInfo").number("Track")
        return track <= 1 || track >= length
    }

    private func addStationSong(_ song: ServiceResource, replacing snapshot: StationSnapshot?, queue: StationQueue) async throws -> Addition {
        let version = snapshot?.version ?? queue.version
        let source = snapshot?.source ?? queueURI
        var retried = false
        while true {
            let state = try await av("GetTransportInfo").value("CurrentTransportState")
            if let snapshot {
                // Looking for music takes a while, so the song may have ended by itself, and the queue with it. A station or
                // broadcast does not end, and says it has stopped when someone pauses it.
                if Self.makesSound(state) != snapshot.playing.isPlaying {
                    guard snapshot.playing.isPlaying, source == queueURI, state == "STOPPED",
                          try await isAtQueueEnd(length: version.length) else { throw CancellationError() }
                }
            } else {
                guard Self.makesSound(state) || state == "PAUSED_PLAYBACK" else { throw StationEnded() }
            }
            _ = try await checkStation(queue.target, source: source, version: version, normal: snapshot == nil)
            do {
                try Task.checkCancellation()
                let reply = try await enqueueSong(song, revision: version.revision)
                let length = try reply.number("NewQueueLength"), revision = try reply.number("NewUpdateID")
                guard try reply.number("NumTracksAdded") == 1, length == version.length + 1,
                      revision != 0, revision != version.revision else { throw CancellationError() }
                return .added(length: length, revision: revision)
            } catch let fault as SOAPFault {
                if fault.code == Self.staleRevision { return .replaced }
                if retried { return .refused(fault.code) }
                try await Task.sleep(for: .seconds(Self.songRetryDelay))
            } catch let error as URLError where !Task.isCancelled {
                // Never re-send an unguarded write. A lost reply can be recovered if exactly this addition
                // can be seen. An unchanged, non-zero revision permits one conditional retry.
                let page = try await browseQueue(from: version.length, count: 1)
                let length = try page.number("TotalMatches"), revision = try page.number("UpdateID")
                if length == version.length + 1, revision == version.revision + 1,
                   let uri = try Element.parse(page.value("Result")).children.first?.child("res")?.text,
                   song.matchesStationTrack(uri) {
                    return .added(length: length, revision: revision)
                }
                guard length == version.length, revision == version.revision else { return .replaced }
                if retried || revision == 0 { throw error }
                try await Task.sleep(for: Self.timeoutCheckInterval)
            }
            retried = true
        }
    }

    private func startStation(_ before: StationSnapshot, version: QueueVersion, first: ServiceResource) async throws -> Int {
        let target = before.target
        // Re-selecting a playing queue restarts its first song, which may be the very seed we came from.
        if before.source != queueURI {
            _ = try await checkStation(target, source: before.source, version: version, normal: false)
            _ = try await av("SetAVTransportURI", [("CurrentURI", queueURI), ("CurrentURIMetaData", "")])
        }
        let mode = try await av("GetTransportSettings").value("PlayMode")
        if mode != "NORMAL" {
            _ = try await checkStation(target, source: queueURI, version: version, normal: false)
            _ = try await av("SetPlayMode", [("NewPlayMode", "NORMAL")])
        }
        // Turning off shuffle may change the revision and makes the new song the last one.
        var selected = try await checkStation(target, source: queueURI, version: version, normal: true,
                                             last: first, afterShuffle: mode.hasPrefix("SHUFFLE"))
        if selected.length > 1 {
            let reply = try await av("RemoveTrackRangeFromQueue", [
                ("UpdateID", String(selected.revision)), ("StartingIndex", "1"), ("NumberOfTracks", String(selected.length - 1))
            ])
            // If Sonos omits NewUpdateID, accept only a single revision change. Check the result below.
            let revision = (try? reply.number("NewUpdateID")) ?? (selected.revision + 1)
            selected = QueueVersion(length: 1, revision: revision)
            guard selected.revision != 0 else { throw CancellationError() }
        }
        _ = try await checkStation(target, source: queueURI, version: selected, normal: true, last: first)
        _ = try await av("Seek", [("Unit", "TRACK_NR"), ("Target", "1")])
        _ = try await checkStation(target, source: queueURI, version: selected, normal: true, last: first)
        try Task.checkCancellation()
        do {
            try await control(.play)
        } catch let error as URLError where !Task.isCancelled {
            // A missing answer need not mean the request was lost. Never retry Play.
            guard let state = await transportState(), Self.makesSound(state) else { throw error }
            _ = try await checkStation(target, source: queueURI, version: selected, normal: true, last: first)
        }
        return selected.revision
    }
}
