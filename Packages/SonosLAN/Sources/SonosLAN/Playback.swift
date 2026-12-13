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
            throw SonosError("The Sonos group changed. Check the rooms and try again.")
        }
    }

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
    /// playlist of two thousand. So when `songs` lists a long playlist soon enough, its first song is added
    /// and played on its own first, and the whole playlist is then added behind it while it plays, without
    /// that song's second copy. `expectedLength`, the number of songs the playlist had when last played,
    /// skips that for a short playlist, whose songs are then read only if needed.
    ///
    /// When Sonos refuses every ID, `songs` supplies the playlist's songs and they are added a few at a time
    /// instead, at about half a second a song. Playback then starts after the first few songs, and `progress`
    /// reports the rest as they are added. The previous queue is left as it was unless at least one song of
    /// the playlist was added.
    @discardableResult
    public func playApplePlaylist(_ ids: [ApplePlaylistID], title: String, shuffle: Bool = false,
                                  expectedRooms: Set<String>? = nil, expectedLength: Int? = nil,
                                  songs: (@Sendable () async throws -> [ApplePlaylistTrack])? = nil,
                                  progress: (@Sendable (_ added: Int, _ total: Int) async -> Void)? = nil) async throws -> PlaylistResult {
        guard !ids.isEmpty else { throw SonosError("“\(title)” has no Apple Music playlist ID.") }
        // A playlist that may be long has its songs read while the speaker is asked about the account.
        let mayBeLong = expectedLength.map { $0 >= Self.quickStartMinimum } ?? true
        var listing = mayBeLong ? songs.map { read in Task { try await read() } } : nil
        defer { listing?.cancel() }
        let (context, _) = try await appleContext()

        // A long playlist starts with its first song alone.
        var opening: Opening?
        if let early = listing, let entries = await Self.value(of: early, within: Self.quickStartWait),
           let found = try? context.songs(entries), found.resources.count >= Self.quickStartMinimum {
            var tracks = found.resources
            if shuffle { tracks.shuffle() }
            try await confirmPlaybackRooms(expectedRooms)
            if let position = try await playOpening(tracks[0..<1], expectedRooms: expectedRooms) {
                opening = Opening(tracks: tracks, skipped: found.unidentified, position: position, started: .now)
                await progress?(1, tracks.count)
            }
        }

        var refusal: String?
        for id in ids {
            let resource: ServiceResource
            do {
                resource = try context.playlist(id, title: title)
            } catch where opening != nil {
                continue
            }
            try await confirmPlaybackRooms(expectedRooms)
            var reply: Element?
            var timedOut = false
            do {
                reply = try await av("AddURIToQueue", [
                    ("EnqueuedURI", resource.uri), ("EnqueuedURIMetaData", resource.metadata),
                    ("DesiredFirstTrackNumberEnqueued", "0"), ("EnqueueAsNext", "0")
                ])
            } catch let fault as SOAPFault {
                refusal = fault.code
                continue
            } catch {
                guard opening != nil, !Task.isCancelled else { throw error }
                timedOut = [.timedOut, .networkConnectionLost].contains((error as? URLError)?.code)
            }
            guard let opening else {
                guard let reply else { continue }
                let count = try reply.number("NumTracksAdded")
                guard count > 0 else { continue }
                try await startQueue(first: try reply.number("FirstTrackNumberEnqueued"), count: count, shuffle: shuffle,
                                     title: title, expectedRooms: expectedRooms)
                return PlaylistResult(added: count, skipped: [])
            }
            // Music is playing. Without a readable answer Sonos may have added the playlist anyway, or, when the
            // request ran out of time or lost its answer, may still be adding a long one. The queue tells, and the
            // playlist is never sent a second time, since a late copy would land behind the first.
            let landed: (first: Int, count: Int)
            if let reply, let count = try? reply.number("NumTracksAdded"), let first = try? reply.number("FirstTrackNumberEnqueued") {
                guard count > 0 else { continue }
                landed = (first, count)
            } else if let length = await settledQueueLength(beyond: opening.position, patient: timedOut) {
                landed = (opening.position + 1, length - opening.position)
            } else {
                try Task.checkCancellation()
                throw SonosError("“\(title)” started, but Sonos did not confirm that the rest of the playlist was added. It may still appear in the queue.")
            }
            let removed = try await finishQuickStart(opening, first: landed.first, count: landed.count, shuffle: shuffle,
                                                     expectedRooms: expectedRooms, progress: progress)
            return PlaylistResult(added: landed.count + (removed ? 0 : 1), skipped: [])
        }

        let rejected = refusal.map { "Sonos could not open “\(title)” (error \($0))." } ?? "Sonos found no songs in “\(title)”."
        var tracks: [ServiceResource]
        var skipped: [String]
        var index = 0
        var started = false
        if let opening {
            (tracks, skipped) = (opening.tracks, opening.skipped)
            index = 1
            started = true
        } else {
            if listing == nil { listing = songs.map { read in Task { try await read() } } }
            guard let listing else { throw SonosError("\(rejected) Check that the playlist plays in the Sonos app.") }
            let entries: [ApplePlaylistTrack]
            do {
                entries = try await withTaskCancellationHandler { try await listing.value } onCancel: { listing.cancel() }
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

        var size = 16
        var added = index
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
                skipped.append(tracks[index].title)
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
                try await startQueue(first: receipt.number("FirstTrackNumberEnqueued"), count: batch.count,
                                     shuffle: false, title: title, expectedRooms: expectedRooms)
                started = true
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
    }

    /// Playlists with at least this many songs start with their first song alone.
    @TaskLocal static var quickStartMinimum = 50
    /// How long to wait for the songs of a playlist before adding it the slow way.
    @TaskLocal static var quickStartWait = Duration.seconds(5)

    private func addSongs(_ batch: ArraySlice<ServiceResource>) async throws -> Element {
        try await av("AddMultipleURIsToQueue", [
            ("UpdateID", "0"), ("NumberOfURIs", String(batch.count)),
            ("EnqueuedURIs", batch.map(\.uri).joined(separator: " ")),
            ("EnqueuedURIsMetaData", batch.map(\.metadata).joined(separator: " ")),
            ("ContainerURI", ""), ("ContainerMetaData", ""),
            ("DesiredFirstTrackNumberEnqueued", "0"), ("EnqueueAsNext", "0")
        ])
    }

    /// Tidies the queue once Sonos has added the whole playlist behind its opening song.
    /// Music is playing, so a failure to tidy is not worth reporting. Reports whether the second copy was removed.
    @discardableResult
    private func finishQuickStart(_ opening: Opening, first: Int, count: Int, shuffle: Bool, expectedRooms: Set<String>?,
                                  progress: (@Sendable (_ added: Int, _ total: Int) async -> Void)?) async throws -> Bool {
        // A cancelled start means another one has begun, and tidying would change its queue. A changed group is
        // not ours to tidy, but the playlist is in the queue and playing.
        do {
            try await confirmPlaybackRooms(expectedRooms)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return false
        }
        // Shuffled, the opening song can be anywhere in what Sonos added. In order, it is the first song.
        let copy = await removeCopy(of: opening.tracks[0], from: first, count: count, expectedAt: shuffle ? nil : first)
        if shuffle { _ = try? await av("SetPlayMode", [("NewPlayMode", "SHUFFLE_NOREPEAT")]) }
        // A short opening song can end before the rest arrives, and Sonos stops at the end of a queue.
        if await openingRanOut(opening) {
            // Skip the opening song's second copy if it stayed right behind it.
            let next = copy.position == opening.position + 1 && !copy.removed ? opening.position + 2 : opening.position + 1
            if (try? await av("Seek", [("Unit", "TRACK_NR"), ("Target", String(next))])) != nil {
                _ = try? await av("Play", [("Speed", "1")])
            }
        }
        await progress?(opening.tracks.count, opening.tracks.count)
        return copy.removed
    }

    /// Whether the queue stopped because the opening song came to its end, rather than because someone stopped it.
    private func openingRanOut(_ opening: Opening) async -> Bool {
        guard (try? await av("GetTransportInfo").value("CurrentTransportState")) == "STOPPED" else { return false }
        // Without a known length, a stop is taken as the end: Sonos apps pause a queue rather than stop it.
        guard let info = try? await av("GetPositionInfo"), let length = Self.seconds(try? info.value("TrackDuration")), length > 0 else {
            return true
        }
        return ContinuousClock.now - opening.started >= .seconds(length - 3)
    }

    /// Seconds in an H:MM:SS time. Nil if it is not one.
    static func seconds(_ time: String?) -> Int? {
        guard let parts = time?.split(separator: ":").map({ Int($0) }), parts.count == 3, !parts.contains(nil) else { return nil }
        return parts[0]! * 3600 + parts[1]! * 60 + parts[2]!
    }

    /// The queue's length once three readings agree, after a request to add a playlist went unanswered.
    /// Nil if the queue does not grow past `opening`, the length it had with the opening song: in time when
    /// `patient`, and at once otherwise, since a request that failed quickly is done.
    private func settledQueueLength(beyond opening: Int, patient: Bool) async -> Int? {
        var readings: [Int] = []
        for check in 0..<Self.timeoutChecks {
            guard !Task.isCancelled else { return nil }
            if let length = try? await soap("ContentDirectory", "Browse", [
                ("ObjectID", "Q:0"), ("BrowseFlag", "BrowseDirectChildren"), ("Filter", ""),
                ("StartingIndex", "0"), ("RequestedCount", "1"), ("SortCriteria", "")
            ]).number("TotalMatches") {
                readings.append(length)
                if length > opening, readings.suffix(3) == [length, length, length] { return length }
            }
            if !patient, check == 0, let last = readings.last, last <= opening { return nil }
            try? await Task.sleep(for: Self.timeoutCheckInterval)
        }
        return nil
    }

    /// Adds `song` behind the queue and plays it, then removes the songs before it. The previous queue stays as
    /// it was unless the song plays, and when Sonos refuses to play it the previous source is put back.
    /// Reports where the song plays in the queue: 1, unless the songs before it could not be removed. Nil if it does not play.
    private func playOpening(_ song: ArraySlice<ServiceResource>, expectedRooms: Set<String>?) async throws -> Int? {
        guard let position = try? await addSongs(song).number("FirstTrackNumberEnqueued") else {
            try Task.checkCancellation()
            return nil
        }
        let previous = try? await transportSource()
        let previousPosition = try? await av("GetPositionInfo")
        let previousTrack = try? previousPosition?.number("Track")
        let previousTime = try? previousPosition?.value("RelTime")
        let wasPlaying = await isPlaying()
        var switched = false
        do {
            try await confirmPlaybackRooms(expectedRooms)
            _ = try await av("SetAVTransportURI", [("CurrentURI", queueURI), ("CurrentURIMetaData", "")])
            switched = true
            _ = try await av("Seek", [("Unit", "TRACK_NR"), ("Target", String(position))])
            try await confirmPlaybackRooms(expectedRooms)
            _ = try await av("Play", [("Speed", "1")])
        } catch {
            _ = try? await av("RemoveTrackRangeFromQueue", [("UpdateID", "0"), ("StartingIndex", String(position)), ("NumberOfTracks", "1")])
            // As for a station: only a refusal puts the source back, since after other failures the group may have changed.
            if error is SOAPFault, switched, let previous, !previous.uri.isEmpty {
                let back: Bool
                if previous.uri == queueURI {
                    back = (try? await av("Seek", [("Unit", "TRACK_NR"), ("Target", String(previousTrack ?? 1))])) != nil
                    if back, let previousTime, Self.seconds(previousTime) ?? 0 > 0 {
                        _ = try? await av("Seek", [("Unit", "REL_TIME"), ("Target", previousTime)])
                    }
                } else {
                    back = (try? await restore(previous)) != nil
                }
                if back, wasPlaying { _ = try? await av("Play", [("Speed", "1")]) }
            }
            try Task.checkCancellation()
            // The usual way checks the rooms again, and replaces the queue only once the playlist is in it.
            return nil
        }
        _ = try? await av("SetPlayMode", [("NewPlayMode", "NORMAL")])
        guard position > 1 else { return 1 }
        // Songs before it that cannot be removed stay there, behind what plays.
        let removed = (try? await av("RemoveTrackRangeFromQueue", [("UpdateID", "0"), ("StartingIndex", "1"), ("NumberOfTracks", String(position - 1))])) != nil
        return removed ? 1 : position
    }

    /// How often, and how far apart, the queue is checked after adding a playlist ran out of time.
    @TaskLocal static var timeoutChecks = 20
    @TaskLocal static var timeoutCheckInterval = Duration.seconds(3)

    /// The task's value if it arrives in time. The task goes on either way. Nil at once when cancelled.
    private static func value<T: Sendable>(of task: Task<T, Error>, within limit: Duration) async -> T? {
        // Waiting for a task's value cannot be cancelled, so the first answer is taken without waiting for the other.
        let answer = FirstAnswer<T>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                answer.wait(continuation)
                let fetch = Task { answer.give(try? await task.value) }
                let timer = Task {
                    try? await Task.sleep(for: limit)
                    answer.give(nil)
                }
                answer.onAnswer { fetch.cancel(); timer.cancel() }
            }
        } onCancel: {
            answer.give(nil)
        }
    }

    /// Removes the copy of `song` that Sonos added among the queue entries `first..<first + count`.
    /// Sonos may name the song by another of its IDs, so its title is the fallback, used only when no other
    /// entry has that title and, if given, at `expectedAt`. The song playing now is never removed. Reports where
    /// the copy is, and whether it went.
    private func removeCopy(of song: ServiceResource, from first: Int, count: Int, expectedAt: Int?) async -> (position: Int?, removed: Bool) {
        var byTitle: [Int] = []
        var found: Int?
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
                // Sonos may spell the escape in capitals.
                let uri = (item.child("res")?.text ?? "").lowercased()
                if song.keys.contains(where: { uri.hasPrefix("x-sonos-http:\($0.lowercased()).mp4") }) {
                    found = position
                    break scan
                }
                if !song.title.isEmpty, item.child("title")?.text == song.title { byTitle.append(position) }
            }
            offset += page.count
        }
        // Another song can share the title, so a title counts only if the whole range was read and it is unique.
        let titled = complete && byTitle.count == 1 && (expectedAt == nil || byTitle.first == expectedAt) ? byTitle.first : nil
        guard let position = found ?? titled else { return (nil, false) }
        guard let playing = try? await av("GetPositionInfo").number("Track"), playing != position else { return (position, false) }
        let removed = (try? await av("RemoveTrackRangeFromQueue", [("UpdateID", "0"), ("StartingIndex", String(position)), ("NumberOfTracks", "1")])) != nil
        return (position, removed)
    }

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
private struct Opening {
    /// The playlist's songs in the order they play, the opening song first.
    let tracks: [ServiceResource]
    /// Songs Apple Music could not identify.
    let skipped: [String]
    /// Where the opening song is in the queue.
    let position: Int
    let started: ContinuousClock.Instant
}
