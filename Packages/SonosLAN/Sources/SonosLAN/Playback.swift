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

    /// Whether this Sonos favorite points to `collection`.
    func isFavorite(of collection: AppleCollectionID) -> Bool {
        switch collection {
        case .playlist(let id): return applePlaylistID == id.value
        case .album(let id):
            let parts = URLComponents(string: uri)
            return parts?.scheme == "x-rincon-cpcontainer" && parts?.path == id.objectID.removingPercentEncoding
        }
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
    /// One-based position in the queue. Absent for streams and when no track is selected.
    public let queueIndex: Int?
    /// Seconds into this track, when Sonos reports a position.
    public let elapsed: TimeInterval?

    public init(state: String, source: String, title: String, artist: String, artwork: URL?, track: String = "",
                queueIndex: Int? = nil, elapsed: TimeInterval? = nil) {
        self.state = state
        self.source = source
        self.title = title
        self.artist = artist
        self.artwork = artwork
        self.track = track
        self.queueIndex = queueIndex
        self.elapsed = elapsed
    }

    public var isPlaying: Bool { Speaker.makesSound(state) }
    /// A station has no previous track to return to.
    public var isStation: Bool { source.hasPrefix("x-sonosapi-radio:") || Self.broadcasts.contains(where: source.hasPrefix) }
    /// Sources that play one continuous stream, such as an internet radio station.
    static let broadcasts = ["x-sonosapi-stream:", "x-sonosapi-hls:", "x-rincon-mp3radio:"]
    public var isEmpty: Bool { title.isEmpty }
    /// The Apple Music song playing now, judged by the form of its address alone.
    /// `Speaker.appleSong(trackURI:)` also checks that the address is from Apple Music.
    public var appleSong: AppleSongReference? { AppleSongReference(trackURI: track) }
}

/// The order a playlist or album plays in.
public enum PlaylistOrder: Sendable {
    /// As Apple Music lists it.
    case original
    /// From its last song to its first.
    case reversed
    case shuffled
}

/// What loading a playlist or album put in the queue.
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
        let index = source == queueURI ? try? p.number("Track") : nil
        let time = p.child("RelTime")?.text.components(separatedBy: ":") ?? []
        let elapsed: TimeInterval?
        if time.count == 3, let hours = Int(time[0]), hours >= 0, let minutes = Int(time[1]), (0..<60).contains(minutes),
           let seconds = Double(time[2]), (0..<60).contains(seconds) {
            elapsed = Double(hours) * 3600 + Double(minutes) * 60 + seconds
        } else {
            elapsed = nil
        }
        return try NowPlaying(state: t.value("CurrentTransportState"), source: source, title: title, artist: artist,
                              artwork: artwork.flatMap { ["http", "https"].contains($0.scheme ?? "") ? $0 : nil }, track: trackURI,
                              queueIndex: index.flatMap { $0 > 0 ? $0 : nil }, elapsed: elapsed)
    }
}

/// Sonos would not open or play a station, as it will not play one Apple Music lacks. Other failures of starting a
/// station, such as a group that changed, are not this.
public struct StationRefused: LocalizedError {
    public let errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}

/// What a group's transport is set to, kept so that a trial can put it back.
public struct TransportSource: Equatable, Sendable {
    public let uri: String
    public let metadata: String
    /// The number of the current song and the time it has played, when the source is the queue.
    var track: Int?
    var elapsed: String?
}

extension Speaker {
    public func transportSource() async throws -> TransportSource {
        let media = try await av("GetMediaInfo")
        var source = try TransportSource(uri: media.value("CurrentURI"), metadata: media.value("CurrentURIMetaData"))
        if source.uri.hasPrefix("x-rincon-queue:"), let position = try? await av("GetPositionInfo") {
            source.track = try? position.number("Track")
            source.elapsed = try? position.value("RelTime")
        }
        return source
    }

    /// Sets the group's transport back to `source` without playing it. A queue starts over when it is selected, so it is
    /// moved back to the song it was at. If Sonos will not, the queue is still there, at its beginning.
    public func restore(_ source: TransportSource) async throws {
        _ = try await av("SetAVTransportURI", [("CurrentURI", source.uri), ("CurrentURIMetaData", source.metadata)])
        guard let track = source.track, track > 0, (try? await seek(to: track)) != nil else { return }
        // Sonos says NOT_IMPLEMENTED when it does not know the time.
        guard let elapsed = source.elapsed, elapsed.first?.isNumber == true, elapsed != "0:00:00" else { return }
        _ = try? await av("Seek", [("Unit", "REL_TIME"), ("Target", elapsed)])
    }
}

extension Speaker {
    var queueURI: String { "x-rincon-queue:\(id)#0" }

    func finishQueueAdds() async { await QueueAdds.shared.finish(on: id) }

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

    /// Once the first song was asked to play, the listener may choose other rooms. The queue still plays only while this
    /// speaker leads its group. A household that is just regrouping may not say who does, and Sonos then decides.
    private func confirmLeading() async throws {
        let reading = try await household()
        try Task.checkCancellation()
        guard !reading.complete || reading.groups.contains(where: { $0.coordinator.id == id }) else {
            throw SonosError(Self.groupChanged)
        }
    }

    private static let groupChanged = "The Sonos group changed. Check the rooms and try again."

    /// Replaces what the group plays with an Apple Music station. Ask the group's coordinator.
    ///
    /// Sonos accepts any station address and only refuses one that Apple Music lacks when asked to play it. A refusal
    /// throws `StationRefused`.
    /// The group's previous source is then put back where it was, and played again if it was playing, so the group is
    /// not left on a station that cannot play. Nothing is put back after other failures: the group may have
    /// changed by then, and setting a source on a speaker that joined another group would pull it out.
    public func playAppleStation(_ station: AppleStationID, title: String, expectedRooms: Set<String>? = nil) async throws {
        let (context, playing) = try await appleContext()
        let resource = try context.station(station, title: title, playingSerial: playing)
        try await confirmPlaybackRooms(expectedRooms)
        let previous = try? await transportSource()
        let wasPlaying = await transportState().map(Self.makesSound) == true
        do {
            _ = try await av("SetAVTransportURI", [("CurrentURI", resource.uri), ("CurrentURIMetaData", resource.metadata)])
        } catch let fault as SOAPFault {
            throw StationRefused("Sonos could not open “\(title)” (error \(fault.code)). Check that the station plays in the Sonos app.")
        }
        try await confirmPlaybackRooms(expectedRooms)
        do {
            _ = try await av("Play", [("Speed", "1")])
        } catch let fault as SOAPFault {
            if let previous, !previous.uri.isEmpty, (try? await restore(previous)) != nil, wasPlaying {
                _ = try? await av("Play", [("Speed", "1")])
            }
            throw StationRefused("Sonos could not play “\(title)” (error \(fault.code)). Apple Music may not offer this station in your country, or the Apple Music account linked to Sonos cannot play it.")
        }
    }

    /// The Apple Music song a track address from this household names, checked against its Apple Music service.
    /// Nil when the address is from another service.
    public func appleSong(trackURI: String) async throws -> AppleSongReference? {
        let services = try await appleServiceIDs()
        guard services.count == 1, let sid = services.first else { return nil }
        return AppleSongReference(trackURI: trackURI, serviceID: sid)
    }

    /// Sonos adds playlists of up to this many songs in one request, which takes it three seconds at most.
    public static let wholePlaylistLimit = 200

    public typealias PlaylistProgress = @Sendable (_ ready: Int, _ total: Int) async -> Void

    /// Replaces the group's queue with an Apple Music playlist and plays it. Ask the group's coordinator.
    ///
    /// `ids` are the identifiers one playlist is known by, tried in order. Sonos adds a playlist in one request, at
    /// 10 to 16 ms a song, and the speaker answers nothing else until that is done: it cannot start the music, pause
    /// or change its volume. For a playlist of two thousand songs that is half a minute of silence.
    ///
    /// So when `songs` lists more than `wholePlaylistLimit` songs, they are added one at a time instead. Each takes a
    /// quarter to half a second, the music starts with the first, and the speaker answers other requests in between.
    /// Songs are added that way too when Sonos refuses every ID, as it does for some personal playlists. A long playlist
    /// goes to Sonos whole when Apple Music could not identify more than a tenth of its songs, as Sonos may know them.
    /// `expectedLength`, the number of songs the playlist had last time, leaves the songs of a short one unread unless
    /// they are needed.
    ///
    /// Once music plays, `progress` reports how many songs are in their place, until all of them are. If someone else
    /// replaces the queue before then, this throws CancellationError and leaves their queue alone. The previous queue
    /// is left as it was unless at least one song of the playlist was added.
    ///
    /// A speaker goes on adding a whole playlist after the start that asked for it is cancelled. The next start on the
    /// same speaker waits for that, as the speaker would not answer, and the late songs go with the rest of the old
    /// queue. Only starts this app made on the same coordinator are known: a start after the group's coordinator
    /// changed, or one from another controller, is not waited for.
    @discardableResult
    public func playApplePlaylist(_ ids: [ApplePlaylistID], title: String, order: PlaylistOrder = .original,
                                  expectedRooms: Set<String>? = nil, expectedLength: Int? = nil,
                                  songs: (@Sendable () async throws -> [ApplePlaylistTrack])? = nil,
                                  progress: PlaylistProgress? = nil) async throws -> PlaylistResult {
        guard !ids.isEmpty else { throw SonosError("“\(title)” has no Apple Music playlist ID.") }
        return try await playCollection(ids.map(AppleCollectionID.playlist), noun: "playlist", title: title, order: order,
                                        expectedRooms: expectedRooms, expectedLength: expectedLength, songs: songs, progress: progress)
    }

    /// Replaces the group's queue with an Apple Music album and plays it, as `playApplePlaylist` does. Ask the group's
    /// coordinator.
    ///
    /// `ids` can be empty, as for an album in the listener's library that Apple Music names no ID for. Its `songs` are
    /// then added one at a time. Otherwise they are read only if Sonos refuses every ID, as hardly any album is long
    /// enough to keep the speaker busy.
    @discardableResult
    public func playAppleAlbum(_ ids: [AppleAlbumID], title: String, order: PlaylistOrder = .original, expectedRooms: Set<String>? = nil,
                               songs: (@Sendable () async throws -> [ApplePlaylistTrack])? = nil,
                               progress: PlaylistProgress? = nil) async throws -> PlaylistResult {
        guard !ids.isEmpty || songs != nil else { throw SonosError("“\(title)” has no Apple Music album ID.") }
        return try await playCollection(ids.map(AppleCollectionID.album), noun: "album", title: title, order: order,
                                        expectedRooms: expectedRooms, expectedLength: 0, songs: songs, progress: progress)
    }

    /// Replaces the group's queue with one Apple Music song and plays it. Ask the group's coordinator. The previous queue is
    /// left as it was if Sonos refuses the song. It may know the song by its library ID when the catalog no longer has it.
    public func playAppleSong(_ song: ApplePlaylistTrack, expectedRooms: Set<String>? = nil) async throws {
        await finishQueueAdds()
        let inLibrary = ApplePlaylistTrack(identifiers: song.identifiers.filter { $0.hasPrefix("i.") }, title: song.title)
        var ways: [ServiceResource] = []
        for way in try await appleContext().context.songs([song, inLibrary]).resources where !ways.contains(where: { $0.uri == way.uri }) { ways.append(way) }
        guard !ways.isEmpty else { throw SonosError("“\(song.title)” has no Apple Music song ID.") }
        var refusal = ""
        for way in ways {
            do {
                _ = try await playSongs([way], leftOut: [], order: .original, title: song.title, expectedRooms: expectedRooms, progress: nil)
                return
            } catch let refused as SongsRefused {
                refusal = refused.code
            }
        }
        throw SonosError("Sonos could not open “\(song.title)” (error \(refusal)). Check that the song plays in the Sonos app.")
    }

    /// Plays a playlist or an album, which messages call `noun`.
    private func playCollection(_ ids: [AppleCollectionID], noun: String, title: String, order: PlaylistOrder,
                                expectedRooms: Set<String>?, expectedLength: Int?,
                                songs: (@Sendable () async throws -> [ApplePlaylistTrack])?,
                                progress: PlaylistProgress?) async throws -> PlaylistResult {
        let mayBeLong = expectedLength.map { $0 > Self.wholePlaylistLimit } ?? true
        var listing = mayBeLong ? songs.map { read in Task { try await read() } } : nil
        defer { listing?.cancel() }
        await finishQueueAdds()
        let context = try await appleContext().context.choosingAccount(for: ids)

        var refusedSongs: String?
        let early = try await listing?.result(within: Self.listingPatience)
        // A reading that failed is made again if the songs are needed after all.
        if case .failure = early { listing = nil }
        if let list = try? early?.get(), list.count > Self.wholePlaylistLimit,
           let found = try? context.songs(list), found.unidentified.count * 10 <= list.count {
            do {
                return try await playSongs(found.resources, leftOut: found.unidentified, order: order, title: title,
                                           expectedRooms: expectedRooms, progress: progress)
            } catch let refusal as SongsRefused {
                // Sonos may still take the playlist itself.
                refusedSongs = refusal.code
            }
        }

        let (whole, rejected) = try await addWhole(ids, context: context, title: title, expectedRooms: expectedRooms)
        if let whole {
            var refusal: PlayRefused?
            try await starting(title) {
                do {
                    try await startQueue(whole, order: order, expectedRooms: expectedRooms)
                } catch let refused as PlayRefused where order == .reversed && whole.count > 1 {
                    // Only the last song was asked for. The others may play once they come behind it.
                    refusal = refused
                }
            }
            if order == .reversed {
                do {
                    try await reverseQueue(count: whole.count, title: title, progress: refusal == nil ? progress : nil)
                } catch {
                    guard let refusal, !Task.isCancelled else { throw error }
                    // The playlist does not play, whatever became of the queue.
                    throw Self.notStarted(title, refusal.fault)
                }
                try await goOnFromLastSong(count: whole.count, after: refusal, title: title, expectedRooms: expectedRooms)
            }
            return PlaylistResult(added: whole.count, skipped: [])
        }

        if let refusedSongs {
            throw SonosError("\(rejected) It also refused the \(noun)'s songs one at a time (error \(refusedSongs)). Check that Apple Music plays in the Sonos app.")
        }
        if listing == nil { listing = songs.map { read in Task { try await read() } } }
        guard let listing else { throw SonosError("\(rejected) Check that the \(noun) plays in the Sonos app.") }
        let entries: [ApplePlaylistTrack]
        do {
            entries = try await listing.result()?.get() ?? []
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SonosError("\(rejected) The app then tried to add its songs one at a time, which also failed: \(error.localizedDescription)")
        }
        let found = try context.songs(entries)
        guard !found.resources.isEmpty else {
            throw SonosError("\(rejected) The app then tried to add its songs one at a time, but Apple Music could not identify any of them.")
        }
        do {
            return try await playSongs(found.resources, leftOut: found.unidentified, order: order, title: title,
                                       expectedRooms: expectedRooms, progress: progress)
        } catch let refusal as SongsRefused {
            throw SonosError("\(rejected) The app then tried to add its songs one at a time, and Sonos refused those too (error \(refusal.code)). Check that Apple Music plays in the Sonos app.")
        }
    }

    /// How long a start waits for a playlist's songs before it asks Sonos to add the playlist whole. A long playlist
    /// would then take Sonos longer still, so it is worth some patience.
    @TaskLocal static var listingPatience = Duration.seconds(20)

    // MARK: Adding songs one at a time

    /// Adds songs to the end of the queue one at a time, in `order`, and plays from the first of them.
    /// Throws `SongsRefused`, with the queue as it was, when Sonos takes none.
    private func playSongs(_ songs: [ServiceResource], leftOut: [String], order: PlaylistOrder, title: String,
                           expectedRooms: Set<String>?, progress: PlaylistProgress?) async throws -> PlaylistResult {
        var songs = songs
        switch order {
        case .original: break
        case .reversed: songs.reverse()
        case .shuffled: songs.shuffle()
        }
        var last: LastAdded?
        var copies: [String: Int] = [:]
        var opening = Opening()
        let result = try await addSongs(songs, leftOut: leftOut, title: title) { song, index, added in
            // Until the music starts, another controller may still regroup the rooms.
            if last == nil { try await confirmPlaybackRooms(expectedRooms) }
            do {
                return try await add(song, after: last, copies: copies[song.uri, default: 0], upcoming: songs[index...].prefix(20))
            } catch where last != nil && !Task.isCancelled {
                guard opening.hasAsked else { throw SonosError("Sonos stopped answering before “\(title)” could start. Try playing it again.") }
                throw SonosError("“\(title)” is playing, but Sonos stopped answering after \(added) of its \(songs.count) songs were added.")
            } catch is URLError where !Task.isCancelled {
                throw SonosError("Sonos did not answer when asked to add the first song of “\(title)”. Try playing it again.")
            }
        } accepted: { song, added, length, revision in
            if last == nil {
                try await confirmPlaybackRooms(expectedRooms)
                try await starting(title) { try await selectQueue(from: length) }
            }
            last = LastAdded(song: song, length: last == nil ? 1 : length, revision: revision)
            copies[song.uri, default: 0] += 1
            if added <= Self.openingSongs {
                try await starting(title) { try await keepPlaying(&opening, added: added, title: title, expectedRooms: expectedRooms) }
            }
        } attempted: { count in
            // The listener may choose other rooms from the first report on.
            if opening.hasAsked { await progress?(count, songs.count) }
        }
        if result.added <= Self.openingSongs {
            try await starting(title) { try await settle(&opening, added: result.added, title: title, expectedRooms: expectedRooms) }
        }
        // The music may have started later than the first songs were added, or by the listener's own hand.
        if let failure = opening.failure, await transportState() != "PLAYING" { try await starting(title) { throw failure } }
        return result
    }

    /// The progressive path for playlists, albums, songs and custom stations. An accepted song can start the
    /// music immediately. Only the ordinary playlist path reports attempted songs and can recover a stopped queue.
    func addSongs(_ songs: [ServiceResource], leftOut: [String], title: String,
                  allowEmptyBatch: Bool = false, alreadyPlaying: Bool = false,
                  send: (ServiceResource, Int, Int) async throws -> Addition,
                  accepted: (ServiceResource, Int, Int, Int) async throws -> Void,
                  attempted: (Int) async -> Void = { _ in }) async throws -> PlaylistResult {
        var skipped = leftOut
        var added = 0
        var refusedInARow = 0
        for (index, song) in songs.enumerated() {
            try Task.checkCancellation()
            switch try await send(song, index, added) {
            case .added(let length, let revision):
                added += 1
                refusedInARow = 0
                try await accepted(song, added, length, revision)
            case .refused(let code):
                skipped.append(song.title)
                refusedInARow += 1
                // This many refusals in a row point to the account or the service, not to the songs.
                let hasMusic = alreadyPlaying || added > 0
                let givenUp = refusedInARow == (hasMusic ? 20 : 5)
                if givenUp && !hasMusic { throw SongsRefused(code: code) }
                if !allowEmptyBatch, added == 0, index == songs.count - 1 { throw SongsRefused(code: code) }
                if givenUp {
                    throw SonosError("“\(title)” is playing, but Sonos stopped taking its songs after \(added) of \(songs.count) (error \(code)).")
                }
            case .replaced:
                throw CancellationError()
            }
            await attempted(index + 1)
        }
        return PlaylistResult(added: added, skipped: skipped)
    }

    /// Plays the queue from its first song, and sees to it that the music goes on while the first few are added.
    ///
    /// Sonos passes over a song it cannot play, but not over the last one in the queue: there the music stops. While
    /// songs are added one at a time, each of the first is the last for a moment. So when the music has stopped, it
    /// goes on from the next song.
    private func keepPlaying(_ opening: inout Opening, added: Int, title: String, expectedRooms: Set<String>?) async throws {
        if opening.track > 0 {
            let state = await transportState(after: opening.failure)
            opening.note(state)
            opening.stops = state == "STOPPED" ? opening.stops + 1 : 0
            // Seen twice, as the speaker may not have got to the song yet. A listener pauses the music and does not stop it.
            guard opening.stops >= 2 else { return }
        }
        _ = try await playNext(&opening, added: added, title: title, expectedRooms: expectedRooms)
    }

    /// Sees to it that the music plays once all songs of a short playlist are added, which can be before it is seen to
    /// have stopped.
    private func settle(_ opening: inout Opening, added: Int, title: String, expectedRooms: Set<String>?) async throws {
        while true {
            let state = try await settledState(after: opening.failure)
            opening.note(state)
            guard state == "STOPPED" else { return }
            guard try await playNext(&opening, added: added, title: title, expectedRooms: expectedRooms) else {
                throw opening.failure ?? Self.unplayable(title, added: added)
            }
        }
    }

    /// Asks for the song after the one asked for last, or for the same one again if that request got no answer.
    /// Returns false when no song is left to ask for.
    private func playNext(_ opening: inout Opening, added: Int, title: String, expectedRooms: Set<String>?) async throws -> Bool {
        let isUnanswered = opening.failure is URLError
        guard isUnanswered || opening.track < added else { return false }
        guard opening.attempts < 5 else { throw Self.unplayable(title, added: added) }
        opening.attempts += 1
        if !isUnanswered { opening.track += 1 }
        opening.stops = 0
        do {
            try await seek(to: opening.track)
            if opening.hasAsked { try await confirmLeading() } else { try await confirmPlaybackRooms(expectedRooms) }
            opening.hasAsked = true
            try await play()
            opening.failure = nil
        } catch let failure as PlayRefused {
            opening.failure = failure.fault
        } catch let error as URLError where !Task.isCancelled {
            opening.failure = error
            // If the speaker is getting the song after all, the listener may pause it before the next look.
            if opening.hasAsked { opening.note(await transportState(after: error)) }
        }
        return true
    }

    private func seek(to track: Int) async throws {
        _ = try await av("Seek", [("Unit", "TRACK_NR"), ("Target", String(track))])
    }

    /// Plays the current song. Throws `PlayRefused` when Sonos has the song but will not play it.
    private func play() async throws {
        do {
            _ = try await av("Play", [("Speed", "1")])
        } catch let fault as SOAPFault {
            throw PlayRefused(fault: fault)
        }
    }

    private static func unplayable(_ title: String, added: Int) -> SonosError {
        SonosError("Sonos added “\(title)” to the queue but could not play \(added == 1 ? "it" : "its first songs"). Check that Apple Music plays in the Sonos app.")
    }

    /// How the music has started while the first songs are added one at a time.
    private struct Opening {
        /// The number of the song last asked to play. Zero before the first.
        var track = 0
        /// How many times it was tried to play a song.
        var attempts = 0
        /// Whether Sonos was asked to play one. Until then the music can only start in the rooms chosen.
        var hasAsked = false
        /// How many times in a row the music was found to have stopped since.
        var stops = 0
        /// Why that song may not play: the fault Sonos answered with, or a URLError when no answer came.
        var failure: Error?

        /// Takes in what the transport does, which tells more than an answer that was lost.
        mutating func note(_ state: String?) {
            if state == "PLAYING" { hasAsked = true }
            // It got the request if it is getting the song, or if the listener has paused it. A pause from here on is the
            // listener's too.
            if hasAsked, ["PLAYING", "TRANSITIONING", "PAUSED_PLAYBACK"].contains(state) { failure = nil }
        }
    }

    /// What the group's transport does. Nil when the speaker does not say.
    ///
    /// A speaker that was paused before still says so after a `failure` to start the music. No listener paused that
    /// music, so this is `STOPPED` then. The song is still at its beginning, unless it has played after all and the
    /// listener has paused it.
    func transportState(after failure: Error? = nil) async -> String? {
        let state = try? await av("GetTransportInfo").value("CurrentTransportState")
        guard state == "PAUSED_PLAYBACK", failure != nil else { return state }
        // Without the position it cannot be told whose pause this is, and the next look decides.
        guard let position = try? await av("GetPositionInfo").value("RelTime") else { return nil }
        return position == "0:00:00" ? "STOPPED" : state
    }

    /// What the group's transport does once it has made up its mind: `STOPPED` only when seen twice in a row, as the
    /// speaker may not have got to the song yet. Nil if it takes too long to tell.
    private func settledState(after failure: Error? = nil) async throws -> String? {
        var stops = 0
        var failure = failure
        for check in 0..<Self.playChecks {
            if check > 0 { try await Task.sleep(for: Self.playCheckInterval) }
            let state = await transportState(after: failure)
            // It is getting a song, so a pause from here on is the listener's.
            if state == "TRANSITIONING" { failure = nil }
            stops = state == "STOPPED" ? stops + 1 : 0
            if state == "PLAYING" || state == "PAUSED_PLAYBACK" || stops == 2 { return state }
        }
        return nil
    }

    /// How many times to look at whether the music has started.
    private static let playChecks = 10

    /// How long to wait between looks at whether the music has started.
    @TaskLocal static var playCheckInterval = Duration.milliseconds(500)

    /// How many songs are added before the music is left to itself.
    private static let openingSongs = 20

    /// Adds one song to the end of the queue, behind `last`, the song added before it.
    ///
    /// The request names the queue's revision after `last`, and Sonos refuses it if the queue has changed since. So a
    /// song never joins a queue someone else has made, and a song whose answer was lost, as when iOS puts the app to
    /// sleep, can be sent again without being added twice. The first song names no revision, and is looked for at the
    /// end of the queue instead, if the queue has grown. With shuffle on it may be missed there and added twice. The
    /// earlier copy then goes with the songs that were in the queue before.
    ///
    /// `copies` is how many times the playlist has had `song` added before. `upcoming` are the next songs to add, `song`
    /// first.
    private func add(_ song: ServiceResource, after last: LastAdded?, copies: Int, upcoming: ArraySlice<ServiceResource>) async throws -> Addition {
        var revision = last?.revision ?? 0
        var queueChanged = false
        var answerLost = false
        var refused = false
        var unanswered = 0
        let before = last == nil ? try? await queueLength() : nil
        while true {
            try Task.checkCancellation()
            let reply: Element
            do {
                if answerLost, last == nil, let end = try await firstAdded(song, beyond: before) {
                    return .added(length: end.length, revision: end.revision)
                }
                if queueChanged, let last {
                    let end = try await queueEnd()
                    let isNext = end.length == last.length + 1 && song.isListed(as: end.address)
                    if answerLost, isNext { return .added(length: end.length, revision: end.revision) }
                    guard try await isStillOurs(end, after: last, upcoming: upcoming) else { return .replaced }
                    if answerLost {
                        // Right behind `last` at the end it is the copy just sent, as an earlier one is ahead of `last`.
                        // Counting copies finds it elsewhere, as with shuffle on, but not if someone has taken an earlier
                        // one out.
                        var isAdded = false
                        if end.length > 1, song.isListed(as: end.address), !last.song.isListed(as: end.address),
                           let place = try await queuedAddresses(from: end.length - 2, count: 1).addresses.first {
                            isAdded = last.song.isListed(as: place)
                        }
                        if !isAdded { isAdded = try await queueCount(of: song) > copies }
                        if isAdded { return .added(length: end.length, revision: end.revision) }
                    }
                    revision = end.revision
                    queueChanged = false
                }
                reply = try await enqueueSong(song, revision: revision)
            } catch let fault as SOAPFault where fault.code == Self.staleRevision && last != nil {
                queueChanged = true
                continue
            } catch let fault as SOAPFault {
                // Apple Music can refuse a playable song for a moment.
                guard !refused else { return .refused(fault.code) }
                refused = true
                try await Task.sleep(for: .seconds(Self.songRetryDelay))
                continue
            } catch {
                answerLost = true
                unanswered += 1
                // The listener is waiting for the first song, and a request that timed out has taken long enough.
                let isOver = last == nil ? unanswered == Self.firstSongLimit || (error as? URLError)?.code == .timedOut
                    : unanswered == Self.unansweredLimit
                guard !isOver, !Task.isCancelled else {
                    // Sonos may have added the first song late.
                    if last == nil, !Task.isCancelled, let end = try? await firstAdded(song, beyond: before) {
                        return .added(length: end.length, revision: end.revision)
                    }
                    throw error
                }
                try await Task.sleep(for: Self.timeoutCheckInterval)
                continue
            }
            return .added(length: try reply.number("NewQueueLength"), revision: (try? reply.number("NewUpdateID")) ?? 0)
        }
    }

    func enqueueSong(_ song: ServiceResource, revision: Int) async throws -> Element {
        try await av("AddMultipleURIsToQueue", [
            ("UpdateID", String(revision)), ("NumberOfURIs", "1"),
            ("EnqueuedURIs", song.uri), ("EnqueuedURIsMetaData", song.metadata),
            ("ContainerURI", ""), ("ContainerMetaData", ""),
            ("DesiredFirstTrackNumberEnqueued", "0"), ("EnqueueAsNext", "0")
        ])
    }

    /// The end of the queue if it is `song`, the first one, added although its answer was lost. A queue no longer than
    /// the `length` it had before ends with the same song by chance: the earlier queue may have it too.
    private func firstAdded(_ song: ServiceResource, beyond length: Int?) async throws -> QueueEnd? {
        guard let length else { return nil }
        let end = try await queueEnd()
        return end.length > length && song.isListed(as: end.address) ? end : nil
    }

    /// Whether a queue that has changed is still the one `last` was added to. Removing the earlier queue changes it,
    /// and so does someone who takes a song out, puts some behind, or turns shuffle on, which lists the songs in another
    /// order. The song added last is still there then, and the queue is about as long as it was.
    ///
    /// A queue that is much longer is ours when the song added last is still in its place, with other music behind it.
    /// If most of the `upcoming` songs follow it there, someone has played the same playlist elsewhere. A few may be
    /// among any songs put behind.
    private func isStillOurs(_ end: QueueEnd, after last: LastAdded, upcoming: ArraySlice<ServiceResource>) async throws -> Bool {
        if last.song.isListed(as: end.address) { return true }
        if abs(end.length - last.length) <= 50 { return try await queueCount(of: last.song) > 0 }
        guard end.length > last.length else { return false }
        let places = try await queuedAddresses(from: last.length - 1, count: 1 + 2 * upcoming.count).addresses
        guard let place = places.first, last.song.isListed(as: place) else { return false }
        let following = upcoming.filter { song in places.dropFirst().contains { song.isListed(as: $0) } }
        return following.count * 2 <= upcoming.count
    }

    /// The song added to the queue last, and the queue's length and revision with it.
    private struct LastAdded {
        let song: ServiceResource
        let length: Int
        let revision: Int
    }

    /// What became of a song sent to the queue.
    enum Addition {
        case added(length: Int, revision: Int)
        case refused(String)
        /// Someone else has put other music in the queue, so the song was not added.
        case replaced
    }

    /// The fault Sonos answers a change with when the queue is no longer at the revision the request names.
    static let staleRevision = "1028"

    /// How many times a song is sent before a speaker that does not answer is given up on.
    private static let unansweredLimit = 10

    /// The same for the first song, while the listener waits for the music.
    private static let firstSongLimit = 3

    /// Seconds to wait before asking again for a song Sonos refused.
    @TaskLocal static var songRetryDelay = 2.0

    // MARK: Adding a playlist or album whole

    /// Has Sonos add the playlist or album to the end of the queue by the first of its IDs that works. When none does,
    /// `rejected` says why.
    private func addWhole(_ ids: [AppleCollectionID], context: AppleContext, title: String,
                          expectedRooms: Set<String>?) async throws -> (added: Added?, rejected: String) {
        var rejected = ids.isEmpty ? "Apple Music names no ID for “\(title)”." : "Sonos found no songs in “\(title)”."
        for id in ids {
            let resource = try context.collection(id, title: title)
            do {
                try await confirmPlaybackRooms(expectedRooms)
            } catch let error as URLError where !Task.isCancelled {
                throw Self.notAdded(title, error)
            }
            // The request waits for any earlier one at this speaker, then notes the queue's length and adds the playlist.
            let request = await QueueAdds.shared.add(on: self.id) { await self.attempt(resource, expectedRooms: expectedRooms) }
            guard let attempt = try await request.result()?.get() else { continue }
            switch attempt {
            case .added(let added):
                if added.count > 0 { return (added, "") }
            case .notSent(let error):
                throw Self.notAdded(title, error)
            case .failed(let fault as SOAPFault, _, _):
                rejected = "Sonos could not open “\(title)” (error \(fault.code))."
            case .failed(let error, let landed, let unknown):
                // Sonos may have added the playlist anyway, and the queue tells. A request that ran out of time or
                // lost its answer may still be adding a long playlist, so it was waited for, and it is never sent
                // again: a late copy would land behind the first. A request that failed quickly is over, and the
                // next way is tried.
                if let landed { return (landed, "") }
                if Self.unfinished(error) || unknown {
                    throw SonosError("Sonos did not answer while adding “\(title)”. It may still appear in the queue.")
                }
                rejected = "Sonos could not add “\(title)”: \(error.localizedDescription)"
            }
        }
        return (nil, rejected)
    }

    /// Notes the queue's length, then adds `playlist`. When the answer does not say where it went, the queue is
    /// watched for it: for a while if the request ran out of time or lost its answer, as Sonos may still be adding.
    private func attempt(_ playlist: ServiceResource, expectedRooms: Set<String>?) async -> Attempt {
        // An earlier request may have kept this one waiting, so the group is checked again right before the add.
        do {
            try await confirmPlaybackRooms(expectedRooms)
        } catch {
            return .notSent(error)
        }
        let before = try? await queueLength()
        do {
            return .added(try await addToQueue(playlist))
        } catch {
            // Without the queue's length before, a failure that is not a refusal cannot show whether it was added.
            guard !(error is SOAPFault), let before else {
                return .failed(error, landed: nil, unknown: !(error is SOAPFault))
            }
            guard let length = await settledQueueLength(beyond: before, patient: Self.unfinished(error)) else {
                return .failed(error, landed: nil, unknown: false)
            }
            return .failed(error, landed: Added(first: before + 1, count: length - before), unknown: false)
        }
    }

    /// What to tell when the rooms could not be confirmed. A request that got no answer says nothing about the playlist.
    private static func notAdded(_ title: String, _ error: Error) -> Error {
        error is URLError ? SonosError("Sonos did not answer, so “\(title)” was not added. Try playing it again.") : error
    }

    private static func unfinished(_ error: Error) -> Bool {
        [.timedOut, .networkConnectionLost].contains((error as? URLError)?.code)
    }

    private func addToQueue(_ playlist: ServiceResource) async throws -> Added {
        let reply = try await av("AddURIToQueue", [
            ("EnqueuedURI", playlist.uri), ("EnqueuedURIMetaData", playlist.metadata),
            ("DesiredFirstTrackNumberEnqueued", "0"), ("EnqueueAsNext", "0")
        ])
        let count = try reply.number("NumTracksAdded")
        return Added(first: try reply.number("NewQueueLength") - count + 1, count: count)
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

    /// How often the queue is checked after adding a playlist went unanswered, and how long to wait between attempts
    /// to reach a speaker that does not answer.
    @TaskLocal static var timeoutChecks = 20
    static let quickFailureChecks = 3
    @TaskLocal static var timeoutCheckInterval = Duration.seconds(3)

    // MARK: The queue

    func browseQueue(from index: Int, count: Int) async throws -> Element {
        try await soap("ContentDirectory", "Browse", [
            ("ObjectID", "Q:0"), ("BrowseFlag", "BrowseDirectChildren"), ("Filter", "*"),
            ("StartingIndex", String(index)), ("RequestedCount", String(count)), ("SortCriteria", "")
        ])
    }

    private func queueLength() async throws -> Int {
        try await browseQueue(from: 0, count: 1).number("TotalMatches")
    }

    /// The queue's length, its revision, which goes up with every change to its songs or their order, and the address
    /// of its last song.
    private typealias QueueEnd = (length: Int, revision: Int, address: String)

    private func queueEnd() async throws -> QueueEnd {
        let length = try await queueLength()
        let last = try await queuedAddresses(from: max(0, length - 1), count: 1)
        return (length, last.revision, last.addresses.first ?? "")
    }

    /// The addresses of songs in the queue, and the queue's revision.
    private func queuedAddresses(from index: Int, count: Int) async throws -> (addresses: [String], revision: Int) {
        let page = try await browseQueue(from: index, count: count)
        let xml = try page.value("Result")
        let entries = xml.isEmpty ? [] : try Element.parse(xml).children
        return (entries.map { $0.child("res")?.text ?? "" }, try page.number("UpdateID"))
    }

    /// How many times `song` is in the queue.
    private func queueCount(of song: ServiceResource) async throws -> Int {
        try await allQueuedAddresses().filter { song.isListed(as: $0) }.count
    }

    private func allQueuedAddresses() async throws -> [String] {
        var all: [String] = []
        while true {
            let page = try await queuedAddresses(from: all.count, count: 500).addresses
            if page.isEmpty { return all }
            all += page
        }
    }

    /// Plays the songs `added` at the end of the queue, and removes everything before them: from the first of them, the
    /// last, or any one of them with Sonos's own shuffle on.
    /// Throws `PlayRefused` when Sonos will not play that song.
    private func startQueue(_ added: Added, order: PlaylistOrder, expectedRooms: Set<String>?) async throws {
        try await confirmPlaybackRooms(expectedRooms)
        let track = switch order {
        case .original: 1
        case .reversed: max(1, added.count)
        case .shuffled: Int.random(in: 1...max(1, added.count))
        }
        try await selectQueue(from: added.first)
        try await seek(to: track)
        // Sonos puts the current song first and shuffles the others behind it. Choosing the song with shuffle
        // already on would leave out those that come before it in the shuffled order.
        if order == .shuffled { _ = try await av("SetPlayMode", [("NewPlayMode", "SHUFFLE_NOREPEAT")]) }
        try await confirmPlaybackRooms(expectedRooms)
        try await play()
    }

    /// Selects the queue and removes the songs before number `first`, where the new ones begin.
    ///
    /// With shuffle on, Sonos lists and numbers the songs in another order, so it goes off before any are removed. It
    /// can go off only while the queue is selected, and the songs added meanwhile are then at the end.
    private func selectQueue(from first: Int) async throws {
        _ = try await av("SetAVTransportURI", [("CurrentURI", queueURI), ("CurrentURIMetaData", "")])
        _ = try await av("SetPlayMode", [("NewPlayMode", "NORMAL")])
        if first > 1 {
            _ = try await av("RemoveTrackRangeFromQueue", [("UpdateID", "0"), ("StartingIndex", "1"), ("NumberOfTracks", String(first - 1))])
        }
    }

    /// Runs steps that start songs already in the queue. A fault there is not Sonos refusing the songs, so they are
    /// not tried again.
    private func starting(_ title: String, _ steps: () async throws -> Void) async throws {
        do {
            try await steps()
        } catch let refusal as PlayRefused {
            throw Self.notStarted(title, refusal.fault)
        } catch let fault as SOAPFault {
            throw Self.notStarted(title, fault)
        } catch is URLError where !Task.isCancelled {
            throw SonosError("Sonos added “\(title)” to the queue but did not answer when asked to play it. Try playing it again.")
        }
    }

    private static func notStarted(_ title: String, _ fault: SOAPFault) -> SonosError {
        SonosError("Sonos added “\(title)” to the queue but could not start it (error \(fault.code)). Try playing it again.")
    }

    /// Puts the queue in reverse order while its last song plays. Sonos has no such play mode, so each song before it
    /// moves to the end, the nearest first, at about 14 ms a song. The song that plays is never moved itself, and the
    /// one to follow it is in place after the first move.
    ///
    /// Throws CancellationError when someone else has replaced the queue.
    private func reverseQueue(count: Int, title: String, progress: PlaylistProgress?) async throws {
        do {
            await progress?(1, count)
            let end = try await queueEnd()
            guard end.length == count else { throw CancellationError() }
            var revision = end.revision
            for moved in 1..<max(1, count) {
                try Task.checkCancellation()
                do {
                    revision = try await soap("Queue", "ReorderTracks", [
                        ("QueueID", "0"), ("StartingIndex", String(count - moved)), ("NumberOfTracks", "1"),
                        ("InsertBefore", String(count + 1)), ("UpdateID", String(revision))
                    ]).number("NewUpdateID")
                } catch let fault as SOAPFault where fault.code == Self.staleRevision {
                    guard try await allQueuedAddresses().contains(end.address) else { throw CancellationError() }
                    throw fault
                }
                if moved.isMultiple(of: 10) { await progress?(moved + 1, count) }
            }
            await progress?(count, count)
        } catch where !Task.isCancelled && !(error is CancellationError) {
            throw SonosError("“\(title)” is playing from its last song, but Sonos did not put all the others in reverse order. Try playing it again.")
        }
    }

    /// Goes on from the second song of a reversed queue when no music plays: after the `refusal` of the first, or because
    /// it has stopped. The first was the last in the queue when it was asked for, and Sonos does not pass over that one if
    /// it cannot play it. Someone may have started another song while the queue was turned around, which is left alone.
    private func goOnFromLastSong(count: Int, after refusal: PlayRefused?, title: String, expectedRooms: Set<String>?) async throws {
        guard count > 1 else { return }
        let state = try await settledState(after: refusal)
        guard state == "STOPPED" || (refusal != nil && state == nil) else { return }
        try await starting(title) {
            try await seek(to: 2)
            // Without music, the listener was not told that the rooms can change.
            if refusal == nil { try await confirmLeading() } else { try await confirmPlaybackRooms(expectedRooms) }
            try await play()
        }
    }
}

/// Sonos refused every song it was sent, with this error.
struct SongsRefused: Error {
    let code: String
}

/// Sonos would not play a song that is in the queue.
private struct PlayRefused: Error {
    let fault: SOAPFault
}

/// Where a request put a playlist in the queue.
private struct Added: Sendable {
    let first: Int
    let count: Int
}

/// What became of a request to add a playlist.
private enum Attempt: Sendable {
    case added(Added)
    /// The rooms could not be confirmed right before the request, so Sonos was never asked.
    case notSent(Error)
    /// `landed` is where the playlist went after all, when the queue shows it. `unknown` is whether it may have been added
    /// without the queue showing it.
    case failed(Error, landed: Added?, unknown: Bool)
}

/// The latest request to add a whole playlist at each speaker, which may still be running after its start was
/// cancelled. Each request waits for the one before it at the same speaker, so playlists land in the order they were
/// asked for.
private actor QueueAdds {
    static let shared = QueueAdds()
    private var requests: [String: (id: UUID, task: Task<Attempt, Never>)] = [:]

    /// Returns once `speaker` is not adding a playlist. Until then it answers nothing.
    func finish(on speaker: String) async { _ = await requests[speaker]?.task.value }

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

extension Task {
    /// The task's result, or nil if it takes longer than `limit`. Waiting never cancels the task, and cancelling the
    /// one who waits throws CancellationError at once.
    public func result(within limit: Duration? = nil) async throws -> Result<Success, Failure>? {
        let (answers, give) = AsyncStream<Result<Success, Failure>?>.makeStream()
        let waiting = Task<Void, Never> { give.yield(await self.result) }
        let timing = limit.map { limit in
            Task<Void, Never> {
                if (try? await Task<Never, Never>.sleep(for: limit)) != nil { give.yield(nil) }
            }
        }
        defer {
            waiting.cancel()
            timing?.cancel()
        }
        var iterator = answers.makeAsyncIterator()
        guard let answer = await iterator.next() else { throw _Concurrency.CancellationError() }
        return answer
    }
}
