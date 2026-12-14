import Foundation

/// An entry of a speaker directory, such as a Sonos favorite.
public struct DirectoryItem: Hashable, Sendable {
    public let id: String
    public let title: String
    public let uri: String
    public let kind: String
    public let resourceMetadata: String?

    public var serviceID: String? {
        URLComponents(string: uri)?.queryItems?.first(where: { $0.name == "sid" })?.value
    }

    /// The Apple Music playlist a Sonos favorite points to.
    public var applePlaylistID: String? {
        let parts = URLComponents(string: uri)
        guard parts?.scheme == "x-rincon-cpcontainer", let path = parts?.path else { return nil }
        for prefix in ["1006206clibraryplaylist:", "1006206cplaylist:"] where path.hasPrefix(prefix) {
            let id = String(path.dropFirst(prefix.count))
            if ApplePlaylistID(id) != nil { return id }
        }
        return nil
    }

    init(_ item: Element) {
        id = item.attributes["id"] ?? ""
        title = item.child("title")?.text ?? ""
        uri = item.child("res")?.text ?? ""
        kind = item.child("class")?.text ?? ""
        resourceMetadata = item.child("resMD")?.text
    }
}

/// What a group is playing, as its coordinator reports it.
public struct NowPlaying: Equatable, Sendable {
    public let state: String
    public let source: String
    public let title: String
    public let artist: String
    public let artwork: URL?
    /// The address of the song playing now, which names its Apple Music ID when it comes from Apple Music.
    public let track: String

    public init(state: String, source: String, title: String, artist: String, artwork: URL?, track: String = "") {
        self.state = state
        self.source = source
        self.title = title
        self.artist = artist
        self.artwork = artwork
        self.track = track
    }

    public var isPlaying: Bool { state == "PLAYING" || state == "TRANSITIONING" }
    /// A station has no previous track to return to.
    public var isStation: Bool { source.hasPrefix("x-sonosapi-radio:") || Self.broadcasts.contains(where: source.hasPrefix) }
    /// Sources that play one continuous stream, such as an internet radio station.
    static let broadcasts = ["x-sonosapi-stream:", "x-sonosapi-hls:", "x-rincon-mp3radio:"]
    public var isEmpty: Bool { title.isEmpty }
    /// The Apple Music song playing now, judged by the form of its address alone.
    /// `Speaker.appleSong(trackURI:)` also checks that the address is from Apple Music.
    public var appleSong: AppleSongReference? { AppleSongReference(trackURI: track) }
}

/// What a playlist load put in the queue.
public struct PlaylistResult: Equatable, Sendable {
    public let added: Int
    /// Titles of songs left out: Apple Music could not identify them, or Sonos refused them.
    public let skipped: [String]

    public init(added: Int, skipped: [String]) {
        self.added = added
        self.skipped = skipped
    }
}

extension Speaker {
    /// Reads a whole speaker directory, such as `FV:2` for Sonos favorites.
    public func directory(_ objectID: String) async throws -> [DirectoryItem] {
        var items: [DirectoryItem] = []
        while true {
            let response = try await soap("ContentDirectory", "Browse", [
                ("ObjectID", objectID), ("BrowseFlag", "BrowseDirectChildren"), ("Filter", "*"),
                ("StartingIndex", String(items.count)), ("RequestedCount", "100"), ("SortCriteria", "")
            ])
            let xml = try response.value("Result")
            let page = xml.isEmpty ? [] : try Element.parse(xml).children.map(DirectoryItem.init)
            let total = try response.number("TotalMatches")
            items += page
            if page.isEmpty || items.count >= total { return items }
        }
    }

    public func nowPlaying() async throws -> NowPlaying {
        async let transport = av("GetTransportInfo")
        async let media = av("GetMediaInfo")
        async let position = av("GetPositionInfo")
        let (t, m, p) = try await (transport, media, position)
        let source = try m.value("CurrentURI")
        let trackURI = (try? p.value("TrackURI")) ?? ""
        let track = try? Element.parse(p.value("TrackMetaData"))
        let station = try? Element.parse(m.value("CurrentURIMetaData"))
        var title = track?.descendants("title").first?.text ?? ""
        var artist = track?.descendants("creator").first?.text ?? ""
        if source.hasPrefix("x-sonos-htastream:") { title = "TV" }
        if source.hasPrefix("x-rincon-stream:") { title = "Line-In" }
        let stationName = station?.descendants("title").first?.text ?? ""
        if NowPlaying.broadcasts.contains(where: source.hasPrefix), !stationName.isEmpty {
            // A broadcast names its stream file as the track. The station and what it says is on air are more use.
            let onAir = track?.descendants("streamContent").first?.text ?? ""
            title = stationName
            artist = onAir.hasPrefix("ZPSTR_") ? "" : onAir
        } else if title.isEmpty {
            title = stationName
            artist = ""
        }
        let art = track?.descendants("albumArtURI").first?.text ?? ""
        let artwork = art.isEmpty ? nil : URL(string: art, relativeTo: location)?.absoluteURL
        return try NowPlaying(state: t.value("CurrentTransportState"), source: source, title: title, artist: artist,
                              artwork: artwork.flatMap { ["http", "https"].contains($0.scheme ?? "") ? $0 : nil }, track: trackURI)
    }
}

/// What a group's transport is set to, kept so that a trial can put it back.
public struct TransportSource: Equatable, Sendable {
    public let uri: String
    public let metadata: String
}

extension Speaker {
    public func transportSource() async throws -> TransportSource {
        let media = try await av("GetMediaInfo")
        return try TransportSource(uri: media.value("CurrentURI"), metadata: media.value("CurrentURIMetaData"))
    }

    /// Sets the group's transport back to `source` without playing it.
    public func restore(_ source: TransportSource) async throws {
        _ = try await av("SetAVTransportURI", [("CurrentURI", source.uri), ("CurrentURIMetaData", source.metadata)])
    }
}

extension Speaker {
    private var queueURI: String { "x-rincon-queue:\(id)#0" }

    // Account lookup, fetching a personal playlist and enqueuing it can each take seconds.
    // Another controller can regroup the speakers during any of those waits.
    private func confirmPlaybackRooms(_ expected: Set<String>?) async throws {
        try Task.checkCancellation()
        guard let expected else { return }
        let household = try await groups()
        try Task.checkCancellation()
        guard let group = household.first(where: { $0.coordinator.id == id }),
              Set(group.rooms.map(\.id)) == expected else {
            throw SonosError(Self.groupChanged)
        }
    }

    private static let groupChanged = "The Sonos group changed. Check the rooms and try again."


    /// Replaces what the group plays with an Apple Music station. Ask the group's coordinator.
    ///
    /// Sonos accepts any station address and only refuses one that Apple Music lacks when asked to play it.
    /// The group's previous source is then put back, and played again if it was playing, so the group is not
    /// left on a station that cannot play. Nothing is put back after other failures: the group may have
    /// changed by then, and setting a source on a speaker that joined another group would pull it out.
    public func playAppleStation(_ station: AppleStationID, title: String, expectedRooms: Set<String>? = nil) async throws {
        let (context, playing) = try await appleContext()
        let resource = try context.station(station, title: title, playingSerial: playing)
        try await confirmPlaybackRooms(expectedRooms)
        let previous = try? await transportSource()
        let wasPlaying = await isPlaying()
        do {
            _ = try await av("SetAVTransportURI", [("CurrentURI", resource.uri), ("CurrentURIMetaData", resource.metadata)])
        } catch let fault as SOAPFault {
            throw SonosError("Sonos could not open “\(title)” (error \(fault.code)). Check that the station plays in the Sonos app.")
        }
        try await confirmPlaybackRooms(expectedRooms)
        do {
            _ = try await av("Play", [("Speed", "1")])
        } catch let fault as SOAPFault {
            if let previous, !previous.uri.isEmpty, (try? await restore(previous)) != nil, wasPlaying {
                _ = try? await av("Play", [("Speed", "1")])
            }
            throw SonosError("Sonos could not play “\(title)” (error \(fault.code)). Apple Music may not offer this station in your country, or the Apple Music account linked to Sonos cannot play it.")
        }
    }

    /// The Apple Music song a track address from this household names, checked against its Apple Music service.
    /// Nil when the address is from another service.
    public func appleSong(trackURI: String) async throws -> AppleSongReference? {
        let services = try await appleServiceIDs()
        guard services.count == 1, let sid = services.first else { return nil }
        return AppleSongReference(trackURI: trackURI, serviceID: sid)
    }

    /// Replaces the group's queue with an Apple Music playlist and plays it. Ask the group's coordinator.
    ///
    /// `ids` are the identifiers one playlist is known by, tried in order. Sonos fetches every song of a
    /// playlist from Apple Music before it answers, which takes about 16 ms a song: over half a minute for a
    /// playlist of two thousand. While Sonos does that, a long playlist that `songs` has listed starts with its
    /// first song played on its own, outside the queue, and `opening` reports it with the number of songs to
    /// come. Once the playlist is in the queue, playback moves to that song's place in it, at the same point in
    /// the song. `expectedLength`, the number of songs the playlist had when last played, leaves the songs of a
    /// short playlist unread unless they are needed.
    ///
    /// When Sonos refuses every ID, `songs` supplies the playlist's songs and they are added a few at a time
    /// instead, at about half a second a song. Playback then starts after the first few songs, and `progress`
    /// reports the rest as they are added. The previous queue is left as it was unless at least one song of
    /// the playlist was added.
    ///
    /// A speaker goes on adding a playlist after the start that asked for it is cancelled. The next start on the
    /// same speaker waits for that before it adds anything, so the late songs go with the rest of the old queue.
    /// Only starts this app made on the same coordinator are known: a start after the group's coordinator
    /// changed, or one from another controller, is not waited for.
    @discardableResult
    public func playApplePlaylist(_ ids: [ApplePlaylistID], title: String, shuffle: Bool = false,
                                  expectedRooms: Set<String>? = nil, expectedLength: Int? = nil,
                                  songs: (@Sendable () async throws -> [ApplePlaylistTrack])? = nil,
                                  opening: (@Sendable (_ total: Int) async -> Void)? = nil,
                                  progress: (@Sendable (_ added: Int, _ total: Int) async -> Void)? = nil) async throws -> PlaylistResult {
        guard !ids.isEmpty else { throw SonosError("“\(title)” has no Apple Music playlist ID.") }
        // The songs of a playlist that may be long are read at once, so its first song can play while Sonos adds it.
        // So are those of any playlist that must wait for an add an earlier start left running.
        // A song from an earlier start that waits to lead into its queue gives way to this one.
        // If it is already moving playback, that finishes first.
        if let waiting = await QueueAdds.shared.handingOff(nil, on: id) { await waiting.value }
        let behind = await QueueAdds.shared.isRunning(on: id)
        let minimum = behind ? 1 : Self.quickStartMinimum
        let mayBeLong = behind || expectedLength.map { $0 >= minimum } ?? true
        var listing = mayBeLong ? songs.map { read in Task { try await read() } } : nil
        defer { listing?.cancel() }
        let (context, _) = try await appleContext()

        var alone: Opening?
        // Whether playback has left the song playing on its own for the queue.
        var handedOff = false
        do {
            var listed = listing == nil
            var refusal: String?
            var failure: Error?
            for id in ids {
                let resource = try context.playlist(id, title: title)
                try await confirmPlaybackRooms(expectedRooms)
                try Task.checkCancellation()
                // The request waits for any earlier one at this speaker, then notes the queue's length and adds the playlist.
                let request = await QueueAdds.shared.add(on: self.id) { await self.attempt(resource, expectedRooms: expectedRooms) }

                // Whichever comes first: the playlist in the queue, or its songs from Apple Music.
                if !listed, let early = listing, try await Self.finishes(early, before: request) {
                    listed = true
                    if let entries = try? await early.value, let found = try? context.songs(entries),
                       found.resources.count >= minimum {
                        var tracks = found.resources
                        if shuffle { tracks.shuffle() }
                        if let before = try await playAlone(tracks[0], expectedRooms: expectedRooms) {
                            alone = Opening(tracks: tracks, skipped: found.unidentified, started: .now, before: before)
                            await opening?(tracks.count)
                        }
                    }
                }

                let landed: Added
                let attempt = try await Self.outcome(of: request).get()
                switch attempt.result {
                case .success(let added):
                    guard added.count > 0 else { continue }
                    landed = added
                case .failure(let error) where (error as? SonosError)?.errorDescription == Self.groupChanged:
                throw error
            case .failure(let fault as SOAPFault):
                    refusal = fault.code
                    continue
                case .failure(let error):
                    // Sonos may have added the playlist anyway, and the queue tells. A request that ran out of time or
                    // lost its answer may still be adding a long playlist, so it was waited for, and it is never sent
                    // again: a late copy would land behind the first. A request that failed quickly is over, and the
                    // next way is tried.
                    if let landedLate = attempt.landed {
                        landed = landedLate
                    } else if Self.unfinished(error) || attempt.unknown {
                        try Task.checkCancellation()
                        // The first song goes on playing: the playlist may still arrive behind the earlier queue.
                        handedOff = alone != nil
                        throw SonosError(alone == nil
                            ? "Sonos did not answer while adding “\(title)”. It may still appear in the queue."
                            : "“\(title)” started, but Sonos did not confirm that the rest of the playlist was added. It may still appear in the queue.")
                    } else {
                        failure = error
                        continue
                    }
                }
                if let alone {
                    handedOff = true
                    // The playlist is in the queue: the songs are no longer being added in one go.
                    await progress?(landed.count, landed.count)
                    _ = try await moveToQueue(alone, first: landed.first, count: landed.count, copyAt: nil, shuffle: shuffle,
                                              title: title, expectedRooms: expectedRooms)
                } else {
                    try await startQueue(first: landed.first, count: landed.count, shuffle: shuffle, title: title, expectedRooms: expectedRooms)
                }
                return PlaylistResult(added: landed.count, skipped: [])
            }

            let rejected = refusal.map { "Sonos could not open “\(title)” (error \($0))." }
                ?? failure.map { "Sonos could not add “\(title)”: \($0.localizedDescription)" }
                ?? "Sonos found no songs in “\(title)”."
            var tracks: [ServiceResource]
            var skipped: [String]
            if let alone {
                (tracks, skipped) = (alone.tracks, alone.skipped)
                // Sonos would not add the playlist in one go, so the songs are added and counted a few at a time.
                await progress?(0, tracks.count)
            } else {
                if listing == nil { listing = songs.map { read in Task { try await read() } } }
                guard let listing else { throw SonosError("\(rejected) Check that the playlist plays in the Sonos app.") }
                let entries: [ApplePlaylistTrack]
                do {
                    do {
                        entries = try await withTaskCancellationHandler { try await listing.value } onCancel: { listing.cancel() }
                    } catch let early where !(early is CancellationError) && mayBeLong {
                        // The songs were read as the start began; read them again now they are needed.
                        let again = songs.map { read in Task { try await read() } }!
                        entries = try await withTaskCancellationHandler { try await again.value } onCancel: { again.cancel() }
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw SonosError("\(rejected) The app then tried to add its songs one at a time, which also failed: \(error.localizedDescription)")
                }
                (tracks, skipped) = try context.songs(entries)
                guard !tracks.isEmpty else {
                    throw SonosError("\(rejected) The app then tried to add its songs one at a time, but Apple Music could not identify any of them.")
                }
                if shuffle { tracks.shuffle() }
            }

            var index = 0
            var started = false
            // The song played on its own ended with no song after it yet, so the next batch starts playing.
            var playNext = false
            var size = 16
            var added = 0
            var refusedInARow = 0
            var retried = false
            adding: while index < tracks.count {
                try Task.checkCancellation()
                if !started { try await confirmPlaybackRooms(expectedRooms) }
                let batch = tracks[index..<min(index + size, tracks.count)]
                let receipt: Element
                do {
                    receipt = try await addSongs(batch)
                } catch let fault as SOAPFault {
                    // Sonos refuses a whole batch for one song. Narrow down to the song, then leave it out.
                    if batch.count > 1 {
                        size = max(1, batch.count / 2)
                        continue
                    }
                    if !retried {
                        // Apple Music can refuse a playable song for a moment.
                        retried = true
                        try await Task.sleep(for: .seconds(Self.songRetryDelay))
                        continue
                    }
                    retried = false
                    // The song playing on its own did play, so it is not reported as left out.
                    if alone == nil || index > 0 { skipped.append(tracks[index].title) }
                    index += 1
                    refusedInARow += 1
                    // This many refusals in a row point to the account or the service, not to the songs.
                    guard refusedInARow >= 5 else { continue }
                    if !started {
                        throw SonosError("\(rejected) The app then tried to add its songs one at a time, and Sonos refused those too (error \(fault.code)). Check that Apple Music plays in the Sonos app.")
                    }
                    skipped += tracks[index...].map(\.title)
                    break adding
                } catch where started && !Task.isCancelled {
                    // The speaker stopped answering, but music is already playing. Keep it, and report the rest as left out.
                    skipped += tracks[index...].map(\.title)
                    break adding
                }
                if !started {
                    // The songs were shuffled before they were sent, so the queue plays in order.
                    let first = try receipt.number("FirstTrackNumberEnqueued")
                    if let alone, index == 0 {
                        // The song playing on its own leads the batch.
                        handedOff = true
                        playNext = try await moveToQueue(alone, first: first, count: batch.count, copyAt: first, shuffle: false,
                                                         title: title, expectedRooms: expectedRooms)
                    } else if let alone {
                        // Sonos would not take the song playing on its own, so the queue starts once it ends.
                        handedOff = true
                        await handOffAtEnd(alone, first: first, count: batch.count, shuffle: false, absent: true,
                                     title: title, expectedRooms: expectedRooms)
                    } else {
                        handedOff = true
                        try await startQueue(first: first, count: batch.count, shuffle: false, title: title, expectedRooms: expectedRooms)
                    }
                    started = true
                } else if playNext {
                    playNext = false
                    if (try? await confirmPlaybackRooms(expectedRooms)) != nil,
                       (try? await av("Seek", [("Unit", "TRACK_NR"), ("Target", String(receipt.number("FirstTrackNumberEnqueued")))])) != nil {
                        _ = try? await av("Play", [("Speed", "1")])
                    }
                }
                index += batch.count
                added += batch.count
                refusedInARow = 0
                retried = false
                size = min(16, size * 2)
                await progress?(index, tracks.count)
            }
            guard started else {
                throw SonosError("\(rejected) The app then tried to add its songs one at a time, and Sonos refused them all.")
            }
            return PlaylistResult(added: added, skipped: skipped)
        } catch {
            // A start that fails while its first song plays on its own puts back what played before. Not after a
            // group change, as for a station, nor when another start has taken over. The group is checked again,
            // since it may have changed while the playlist was added.
            if let alone, !handedOff, !Task.isCancelled, (try? await confirmPlaybackRooms(expectedRooms)) != nil {
                await putBack(alone.before)
            }
            throw error
        }
    }

    /// Playlists with at least this many songs start with their first song on its own.
    @TaskLocal static var quickStartMinimum = 50

    private func addSongs(_ batch: ArraySlice<ServiceResource>) async throws -> Element {
        try await av("AddMultipleURIsToQueue", [
            ("UpdateID", "0"), ("NumberOfURIs", String(batch.count)),
            ("EnqueuedURIs", batch.map(\.uri).joined(separator: " ")),
            ("EnqueuedURIsMetaData", batch.map(\.metadata).joined(separator: " ")),
            ("ContainerURI", ""), ("ContainerMetaData", ""),
            ("DesiredFirstTrackNumberEnqueued", "0"), ("EnqueueAsNext", "0")
        ])
    }

    /// Notes the queue's length, then adds `playlist`. When the answer does not say where it went, the queue is
    /// watched for it: for a while if the request ran out of time or lost its answer, as Sonos may still be adding.
    private func attempt(_ playlist: ServiceResource, expectedRooms: Set<String>?) async -> Attempt {
        // An earlier request may have kept this one waiting, so the group is checked again right before the add.
        do {
            try await confirmPlaybackRooms(expectedRooms)
        } catch {
            return Attempt(result: .failure(error), landed: nil, unknown: false)
        }
        let before = try? await queueLength()
        do {
            return Attempt(result: .success(try await addToQueue(playlist)), landed: nil, unknown: false)
        } catch {
            // Without the queue's length before, a failure that is not a refusal cannot show whether it was added.
            guard !(error is SOAPFault), let before else {
                return Attempt(result: .failure(error), landed: nil, unknown: !(error is SOAPFault))
            }
            guard let length = await settledQueueLength(beyond: before, patient: Self.unfinished(error)) else {
                return Attempt(result: .failure(error), landed: nil, unknown: false)
            }
            return Attempt(result: .failure(error), landed: Added(first: before + 1, count: length - before), unknown: false)
        }
    }

    private static func unfinished(_ error: Error) -> Bool {
        [.timedOut, .networkConnectionLost].contains((error as? URLError)?.code)
    }

    private func addToQueue(_ playlist: ServiceResource) async throws -> Added {
        let reply = try await av("AddURIToQueue", [
            ("EnqueuedURI", playlist.uri), ("EnqueuedURIMetaData", playlist.metadata),
            ("DesiredFirstTrackNumberEnqueued", "0"), ("EnqueueAsNext", "0")
        ])
        return Added(first: try reply.number("FirstTrackNumberEnqueued"), count: try reply.number("NumTracksAdded"))
    }

    private func queueLength() async throws -> Int {
        try await soap("ContentDirectory", "Browse", [
            ("ObjectID", "Q:0"), ("BrowseFlag", "BrowseDirectChildren"), ("Filter", ""),
            ("StartingIndex", "0"), ("RequestedCount", "1"), ("SortCriteria", "")
        ]).number("TotalMatches")
    }

    /// The queue's length once three readings agree, after a request to add a playlist went unanswered.
    /// Nil if the queue does not grow past `before`: in time when `patient`, and within a few checks otherwise,
    /// since a request that failed quickly should be over.
    private func settledQueueLength(beyond before: Int, patient: Bool) async -> Int? {
        var readings: [Int] = []
        for check in 0..<Self.timeoutChecks {
            guard !Task.isCancelled else { return nil }
            if let length = try? await queueLength() {
                readings.append(length)
                if length > before, readings.suffix(3) == [length, length, length] || !patient { return length }
            }
            if !patient, check == Self.quickFailureChecks - 1 { return nil }
            try? await Task.sleep(for: Self.timeoutCheckInterval)
        }
        return nil
    }

    /// How often, and how far apart, the queue is checked after adding a playlist went unanswered.
    @TaskLocal static var timeoutChecks = 20
    static let quickFailureChecks = 3
    @TaskLocal static var timeoutCheckInterval = Duration.seconds(3)

    /// Plays `song` on its own, outside the queue, which is left as it is. When Sonos refuses it, what played
    /// before is put back. Reports what played before, if the song plays.
    private func playAlone(_ song: ServiceResource, expectedRooms: Set<String>?) async throws -> Before? {
        let position = try? await av("GetPositionInfo")
        let before = Before(source: try? await transportSource(), track: try? position?.number("Track"),
                            time: try? position?.value("RelTime"), wasPlaying: await isPlayingOrChanging())
        // A changed group fails the start at once, as for a station.
        try await confirmPlaybackRooms(expectedRooms)
        do {
            _ = try await av("SetAVTransportURI", [("CurrentURI", song.uri), ("CurrentURIMetaData", song.metadata)])
        } catch {
            try Task.checkCancellation()
            return nil
        }
        // After a group change nothing is put back, since the group may now hold other speakers.
        try await confirmPlaybackRooms(expectedRooms)
        do {
            _ = try await av("Play", [("Speed", "1")])
            return before
        } catch {
            try Task.checkCancellation()
            await putBack(before)
            // The playlist is added the usual way, which checks the rooms again.
            return nil
        }
    }

    private func isPlayingOrChanging() async -> Bool {
        ["PLAYING", "TRANSITIONING"].contains(try? await av("GetTransportInfo").value("CurrentTransportState"))
    }

    /// Sets the transport back to what played before, at the same place, and plays it if it was playing.
    private func putBack(_ before: Before) async {
        guard let source = before.source, !source.uri.isEmpty, (try? await restore(source)) != nil else { return }
        if source.uri == queueURI, let track = before.track {
            _ = try? await av("Seek", [("Unit", "TRACK_NR"), ("Target", String(track))])
            if let time = before.time, Self.seconds(time) ?? 0 > 0 { _ = try? await av("Seek", [("Unit", "REL_TIME"), ("Target", time)]) }
        }
        if before.wasPlaying { _ = try? await av("Play", [("Speed", "1")]) }
    }

    /// Moves playback from the song playing on its own to its place among the new songs at the end of the queue,
    /// `first..<first + count`, at the same point in the song, and removes everything before them. If the song
    /// came to its end, the next one plays. If someone paused or stopped it, it stays paused or stopped.
    /// Reports whether the song ended with no song after it among the new ones, so nothing plays yet.
    private func moveToQueue(_ opening: Opening, first: Int, count: Int, copyAt known: Int?, shuffle: Bool,
                             title: String, expectedRooms: Set<String>?, waited: Bool = false, absent: Bool = false,
                             reachedEnd: Bool? = nil) async throws -> Bool {
        // Shuffled, the song can be anywhere among the new songs. In order, it is near the first of them. Finding
        // it can take a while, so the song is looked at afterwards.
        // Another start or controller may have taken over while Sonos added the playlist.
        guard await plays(opening.tracks[0]) != false else { return false }
        let found: (position: Int, byKey: Bool)?
        if let known {
            found = (known, true)
        } else if waited {
            found = nil
        } else {
            found = await place(of: opening.tracks[0], from: first, count: count, expectedAt: shuffle ? nil : first)
        }
        // The song was just started, so a state that cannot be read is taken as playing.
        let state = (try? await av("GetTransportInfo").value("CurrentTransportState")) ?? "PLAYING"
        let position = try? await av("GetPositionInfo")
        let read = ContinuousClock.now
        let elapsed = Self.seconds(try? position?.value("RelTime")) ?? 0
        let length = Self.seconds(try? position?.value("TrackDuration")) ?? 0
        // A stop counts as the song's end unless its length shows it had time left: Sonos apps pause rather than
        // stop. A song in its last seconds is treated as ended too, since it would end while the queue is set up.
        let ended = reachedEnd ?? (length > 0 ? ContinuousClock.now - opening.started >= .seconds(length - 3) : true)
        let wasPlaying = state == "PLAYING" || state == "TRANSITIONING"
        let ranOut = (state == "STOPPED" && ended) || (wasPlaying && length > 0 && elapsed >= length - 2)
        if found == nil, !waited, !ranOut, wasPlaying {
            // Without its place in the queue, the song is not cut off: playback moves on once it ends.
            await handOffAtEnd(opening, first: first, count: count, shuffle: shuffle, absent: false, title: title, expectedRooms: expectedRooms)
            return false
        }
        var resume = ranOut || wasPlaying
        var nothingNext = false
        let last = first + count - 1
        // Not found, the song is taken to be the first of them in order, so after its end the next one plays,
        // unless it is not among them at all.
        var track = shuffle ? Int.random(in: first...last) : ranOut && !absent && first < last ? first + 1 : first
        var resumeAt = false
        if let copy = found?.position {
            if !ranOut {
                track = copy
                // A title alone could name another song, which is then played from its start.
                resumeAt = elapsed > 0 && found?.byKey == true
            } else if copy < last {
                track = copy + 1
            } else if shuffle && count > 1 {
                track = (first..<last).randomElement() ?? first
            } else {
                track = copy
                resume = false
                nothingNext = true
            }
        }
        try await confirmPlaybackRooms(expectedRooms)
        do {
            if first > 1 {
                _ = try await av("RemoveTrackRangeFromQueue", [("UpdateID", "0"), ("StartingIndex", "1"), ("NumberOfTracks", String(first - 1))])
            }
            _ = try await av("SetAVTransportURI", [("CurrentURI", queueURI), ("CurrentURIMetaData", "")])
            _ = try await av("SetPlayMode", [("NewPlayMode", shuffle ? "SHUFFLE_NOREPEAT" : "NORMAL")])
            _ = try await av("Seek", [("Unit", "TRACK_NR"), ("Target", String(track - first + 1))])
            if resumeAt {
                // A playing song went on while the queue was set up.
                var now = elapsed + (wasPlaying ? Int((ContinuousClock.now - read).components.seconds) : 0)
                if length > 0 { now = min(now, length - 1) }
                _ = try? await av("Seek", [("Unit", "REL_TIME"), ("Target", Self.time(now))])
            }
            if resume {
                try await confirmPlaybackRooms(expectedRooms)
                _ = try await av("Play", [("Speed", "1")])
            }
        } catch let fault as SOAPFault {
            throw SonosError("Sonos added “\(title)” to the queue but could not start it (error \(fault.code)). Try playing it again.")
        }
        return nothingNext
    }

    /// Whether the transport is on `song` alone. Nil if it cannot be read. Sonos may spell the escape in capitals
    /// and add its own flags, so the song's keys are compared.
    private func plays(_ song: ServiceResource) async -> Bool? {
        guard let uri = (try? await transportSource())?.uri.replacingOccurrences(of: "%3A", with: "%3a") else { return nil }
        return song.keys.contains { uri.hasPrefix("x-sonos-http:\($0).mp4") } || uri == song.uri
    }

    /// Leaves the song playing on its own until it ends, then moves playback to the queue as `moveToQueue` does.
    /// The start that asked for it has returned by then, so this goes on by itself, and gives up as soon as the
    /// speaker plays anything else, since another start or controller has taken over.
    private func handOffAtEnd(_ opening: Opening, first: Int, count: Int, shuffle: Bool, absent: Bool,
                              title: String, expectedRooms: Set<String>?) async {
        let speaker = self
        let task = Task {
            // A queue that changes meanwhile was changed by someone else, and its positions no longer hold. While
            // songs are still being added one batch at a time, the queue grows by design and is not watched.
            let length = absent ? nil : try? await speaker.queueLength()
            // Where the song last was while it played, so a stop can be told from its end despite pauses and seeks.
            var last: (elapsed: Int, length: Int)?
            for _ in 0..<Self.endChecks {
                try? await Task.sleep(for: Self.endCheckInterval)
                guard !Task.isCancelled else { return }
                guard let playing = await speaker.plays(opening.tracks[0]) else { continue }
                guard playing else { return }
                if let length, let now = try? await speaker.queueLength(), now != length { return }
                let state = try? await speaker.av("GetTransportInfo").value("CurrentTransportState")
                if state == "STOPPED" {
                    let reachedEnd = last.map { $0.length <= 0 || $0.elapsed >= $0.length - Int(Self.endCheckInterval.components.seconds) - 3 }
                    _ = try? await speaker.moveToQueue(opening, first: first, count: count, copyAt: nil, shuffle: shuffle,
                                                       title: title, expectedRooms: expectedRooms, waited: true, absent: absent,
                                                       reachedEnd: reachedEnd)
                    return
                }
                if state == "PLAYING", let position = try? await speaker.av("GetPositionInfo"),
                   let elapsed = Self.seconds(try? position.value("RelTime")),
                   let length = Self.seconds(try? position.value("TrackDuration")) {
                    last = (elapsed, length)
                }
            }
        }
        await QueueAdds.shared.handingOff(task, on: speaker.id)
    }

    /// How often, and for how long, a song playing on its own is watched for its end.
    @TaskLocal static var endCheckInterval = Duration.seconds(2)
    static let endChecks = 3600

    /// Seconds in an H:MM:SS time. Nil if it is not one.
    static func seconds(_ time: String?) -> Int? {
        guard let parts = time?.split(separator: ":").map({ Int($0) }), parts.count == 3, !parts.contains(nil) else { return nil }
        return parts[0]! * 3600 + parts[1]! * 60 + parts[2]!
    }

    /// An H:MM:SS time.
    static func time(_ seconds: Int) -> String {
        String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    /// The task's result. Cancelling this task does not cancel `task`, and throws CancellationError at once.
    private static func outcome<T: Sendable, F: Error>(of task: Task<T, F>) async throws -> Result<T, Error> {
        let answer = FirstAnswer<Result<T, Error>>()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                answer.wait(continuation)
                let fetch = Task {
                    do { answer.give(.success(try await task.value)) } catch { answer.give(.failure(error)) }
                }
                answer.onAnswer { fetch.cancel() }
            }
        } onCancel: {
            answer.give(nil)
        }
        guard let result else { throw CancellationError() }
        return result
    }

    /// Whether `task` finishes before `other`. Neither is cancelled. Cancelling this task throws CancellationError at once.
    private static func finishes<A: Sendable, B: Sendable, F: Error>(_ task: Task<A, Error>, before other: Task<B, F>) async throws -> Bool {
        let answer = FirstAnswer<Bool>()
        let first = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                answer.wait(continuation)
                let one = Task { _ = try? await task.value; answer.give(true) }
                let two = Task { _ = try? await other.value; answer.give(false) }
                answer.onAnswer { one.cancel(); two.cancel() }
            }
        } onCancel: {
            answer.give(nil)
        }
        guard let first else { throw CancellationError() }
        return first
    }

    /// Where Sonos put `song` among the queue entries `first..<first + count`. Sonos may name the song by
    /// another of its IDs, so its title is the fallback, used only when no other entry read has that title and,
    /// if given, at `expectedAt`.
    private func place(of song: ServiceResource, from first: Int, count: Int, expectedAt: Int?) async -> (position: Int, byKey: Bool)? {
        // In order, only the first few entries are read: Sonos may list a song the app could not identify, or
        // leave out one it cannot play, so the song can be a little after where it is expected.
        let (first, count) = expectedAt.map { ($0, min(count, Self.inOrderWindow)) } ?? (first, count)
        var byTitle: [Int] = []
        var complete = true
        var offset = 0
        scan: while offset < count {
            guard !Task.isCancelled, let response = try? await soap("ContentDirectory", "Browse", [
                ("ObjectID", "Q:0"), ("BrowseFlag", "BrowseDirectChildren"), ("Filter", "*"),
                ("StartingIndex", String(first - 1 + offset)), ("RequestedCount", String(min(100, count - offset))), ("SortCriteria", "")
            ]), let xml = try? response.value("Result"), let page = try? Element.parse(xml).children, !page.isEmpty else {
                complete = false
                break scan
            }
            for (index, item) in page.enumerated() {
                let position = first + offset + index
                guard position < first + count else { break scan }
                // Sonos may spell the escape in capitals. IDs keep their case.
                let uri = (item.child("res")?.text ?? "").replacingOccurrences(of: "%3A", with: "%3a")
                if song.keys.contains(where: { uri.hasPrefix("x-sonos-http:\($0).mp4") }) { return (position, true) }
                if !song.title.isEmpty, item.child("title")?.text == song.title { byTitle.append(position) }
            }
            offset += page.count
        }
        // Another song can share the title, so a title counts only if the whole range was read and it is unique.
        guard complete, byTitle.count == 1, let match = byTitle.first, expectedAt == nil || match == expectedAt else { return nil }
        return (match, false)
    }

    /// How many entries are read for a playlist's first song when it is played in order.
    static let inOrderWindow = 10

    /// Seconds to wait before asking again for a song Sonos refused.
    @TaskLocal static var songRetryDelay = 2.0

    /// The new songs are at the end of the queue. Removes everything before them and plays.
    private func startQueue(first: Int, count: Int, shuffle: Bool, title: String, expectedRooms: Set<String>?) async throws {
        try await confirmPlaybackRooms(expectedRooms)
        do {
            try await startQueue(first: first, count: count, shuffle: shuffle, expectedRooms: expectedRooms)
        } catch let fault as SOAPFault {
            // The songs are in the queue already. This is not Sonos refusing them, so do not try them again.
            throw SonosError("Sonos added “\(title)” to the queue but could not start it (error \(fault.code)). Try playing it again.")
        }
    }

    private func startQueue(first: Int, count: Int, shuffle: Bool, expectedRooms: Set<String>?) async throws {
        if first > 1 {
            _ = try await av("RemoveTrackRangeFromQueue", [("UpdateID", "0"), ("StartingIndex", "1"), ("NumberOfTracks", String(first - 1))])
        }
        _ = try await av("SetAVTransportURI", [("CurrentURI", queueURI), ("CurrentURIMetaData", "")])
        _ = try await av("SetPlayMode", [("NewPlayMode", shuffle ? "SHUFFLE_NOREPEAT" : "NORMAL")])
        _ = try await av("Seek", [("Unit", "TRACK_NR"), ("Target", String(shuffle ? Int.random(in: 1...max(1, count)) : 1))])
        try await confirmPlaybackRooms(expectedRooms)
        _ = try await av("Play", [("Speed", "1")])
    }
}

/// Resumes a continuation with the first value given and ignores the rest.
private final class FirstAnswer<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?
    private var answered = false
    private var cleanup: (() -> Void)?

    func wait(_ continuation: CheckedContinuation<T?, Never>) {
        lock.lock()
        if answered {
            lock.unlock()
            continuation.resume(returning: nil)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    /// Runs `work` once the answer is given, or now if it was.
    func onAnswer(_ work: @escaping () -> Void) {
        lock.lock()
        if answered {
            lock.unlock()
            work()
            return
        }
        cleanup = work
        lock.unlock()
    }

    func give(_ value: T?) {
        lock.lock()
        guard !answered else { lock.unlock(); return }
        answered = true
        let waiting = continuation
        let work = cleanup
        continuation = nil
        cleanup = nil
        lock.unlock()
        waiting?.resume(returning: value)
        work?()
    }
}

/// A long playlist's first song, playing on its own while Sonos adds the playlist.
private struct Opening: @unchecked Sendable {
    /// The playlist's songs in the order they play, the opening song first.
    let tracks: [ServiceResource]
    /// Songs Apple Music could not identify.
    let skipped: [String]
    let started: ContinuousClock.Instant
    /// What played before.
    let before: Before
}

/// What a group played before a start, and where.
private struct Before {
    let source: TransportSource?
    let track: Int?
    let time: String?
    let wasPlaying: Bool
}

/// Where a request put a playlist in the queue.
private struct Added: Sendable {
    let first: Int
    let count: Int
}

/// What a request to add a playlist got, and where the playlist went when the answer did not say.
private struct Attempt: @unchecked Sendable {
    let result: Result<Added, Error>
    let landed: Added?
    /// Whether the playlist may have been added without the queue showing it.
    let unknown: Bool
}

/// The latest request to add a playlist at each speaker, which may still be running after its start was cancelled.
/// Each request waits for the one before it at the same speaker, so playlists land in the order they were asked for.
private actor QueueAdds {
    static let shared = QueueAdds()
    private var requests: [String: (id: UUID, task: Task<Attempt, Never>)] = [:]
    private var handOffs: [String: Task<Void, Never>] = [:]

    /// Notes the hand-off waiting for a song's end at `speaker`, cancelling any earlier one, which it returns.
    @discardableResult
    func handingOff(_ task: Task<Void, Never>?, on speaker: String) -> Task<Void, Never>? {
        let earlier = handOffs[speaker]
        earlier?.cancel()
        handOffs[speaker] = task
        return earlier
    }

    func isRunning(on speaker: String) -> Bool { requests[speaker] != nil }

    /// Runs `attempt` once the request before it at `speaker` is over. A request that went unanswered stays
    /// running until the queue shows where the playlist went, or that it did not come.
    func add(on speaker: String, _ attempt: @escaping @Sendable () async -> Attempt) -> Task<Attempt, Never> {
        let earlier = requests[speaker]?.task
        let id = UUID()
        let task = Task {
            _ = await earlier?.value
            let result = await attempt()
            self.finished(id, on: speaker)
            return result
        }
        requests[speaker] = (id, task)
        return task
    }

    private func finished(_ id: UUID, on speaker: String) {
        if requests[speaker]?.id == id { requests[speaker] = nil }
    }
}
