import Foundation

/// The first verified range reports the playing track. Following ranges leave current transport controls to the listener.
public typealias PlaylistProgressHandler = @Sendable (_ added: Int, _ total: Int, _ initialPlayback: TransportState?) async -> Void

/// Sonos refused the playlist container, and no song in the supplied list could be added one at a time instead.
/// The previous queue has been restored. songCount is the length of the song list supplied, or 0 when there was none.
public struct PlaylistRejectedError: LocalizedError {
    /// Why the songs could not be added one at a time.
    public enum Reason: Sendable, Equatable {
        /// No song list was supplied.
        case noSongList
        /// Every supplied song lacks a unique catalog or library song ID.
        case noAddressableSongs
        /// The songs are addressable, but the playlist reference from Sonos lacks the account details
        /// needed to address them: its URI does not parse or its metadata has no account descriptor.
        case unusableReference
    }

    public let code: String
    public let songCount: Int
    public let reason: Reason

    public init(code: String, songCount: Int, reason: Reason) {
        self.code = code
        self.songCount = songCount
        self.reason = reason
    }

    public var errorDescription: String? {
        "Sonos could not add this Apple Music playlist (\(code)). Check that it plays with the linked account in the Sonos app."
    }
}

/// The songs a playlist load left out of the queue. Both lists are empty when every song was added.
public struct PlaylistLoadResult: Sendable, Equatable {
    /// Songs Apple Music could not identify, or that Sonos kept refusing after retries.
    public var skipped: [String]
    /// Songs never sent, because Sonos refused `stopLimit` songs in a row after playback had started.
    public var notAttempted: [String]
    /// The songs not yet sent from a long playlist added song by song, which the caller adds later with
    /// `Speaker.continuePlaylist`. Nil when nothing is left to add.
    public var continuation: PlaylistContinuation?

    /// How many refusals in a row stop a load.
    public static var stopLimit: Int { SongRefusal.limitInARow }

    public init(skipped: [String] = [], notAttempted: [String] = [], continuation: PlaylistContinuation? = nil) {
        self.skipped = skipped
        self.notAttempted = notAttempted
        self.continuation = continuation
    }

    public var isComplete: Bool { skipped.isEmpty && notAttempted.isEmpty }
}

/// The part of a long playlist not yet added to the queue. The app adds it a window at a time after playback starts. Each later window extends the recovery journal of the
/// load that started the playlist, so restoring that load removes every window and returns the previous queue.
public struct PlaylistContinuation: Sendable, Equatable {
    /// The snapshot file of the load that started the playlist.
    public let file: URL
    public let coordinatorID: String
    /// The queue length, including any songs queued before the playlist, after the songs added so far.
    public let queueLength: Int
    /// Songs handled so far, including those left out, out of the songs that could be asked for.
    public let added: Int
    public let total: Int
    let tracks: [AppleTrackResource]
    let serviceID: String
    fileprivate let methods: [PlaylistAppendMethod]

    public var remaining: Int { tracks.count }

}

/// How the controller treats a song Sonos refuses while it adds a playlist one song at a time.
enum SongRefusal {
    /// Seconds to wait before each resend. A provider can refuse a playable song temporarily.
    @TaskLocal static var retryDelays: [Int] = [2, 5, 10]
    /// A song still refused after its retries is left out. This many refusals in a row point to the
    /// account or service rather than individual songs, so the load stops. Before playback starts the
    /// queue is restored. After it starts, the songs already queued keep playing, and the songs not yet sent
    /// are reported apart from the songs that were refused.
    static let limitInARow = 5
}

/// When a playlist is added song by song instead of letting Sonos expand it and then reordering the queue.
enum DirectLoad {
    /// Playlists longer than this are not reordered one move at a time.
    static let minimumSongs = 100
    /// Songs added before a song-by-song load returns and leaves the rest for later. Each later window adds as many.
    static let window = 100

    /// Only for an order other than the playlist's own, and only when no song would be left out.
    static func applies(order: NativePlaylistOrder, preview: [ApplePlaylistTrack], tracks: AppleTrackList) -> Bool {
        if case .original = order { return false }
        return preview.count > minimumSongs && tracks.unidentified.isEmpty && tracks.resources.count == preview.count
    }
}

extension Speaker {
    /// The caller must present the target and get explicit confirmation before either operation.
    public func reverse(file: URL) async throws {
        try await TrialFile.exclusively(at: file) {
            let snapshot = try TrialFile.load(file)
            if let reason = snapshot.reverseUnavailable { throw ProbeError(reason) }
            let trial = try await QueueTrial.start(player: self, snapshot: snapshot, file: file)
            try await trial.reorder(to: Array(snapshot.listing.identities.reversed()))
            try await trial.playFrom(track: 1, uri: snapshot.listing.items.last!.uri)
        }
    }

    /// Uses the exact container URI and DIDL supplied by the household's Sonos favorite.
    public func playFavorite(_ favorite: DirectoryItem, reversed: Bool, file: URL) async throws {
        try await playFavorite(favorite, order: reversed ? .reverse : .original, file: file)
    }

    /// Returns the songs left out: those Apple Music could not identify or Sonos refused, and those never sent.
    @discardableResult
    public func playFavorite(_ favorite: DirectoryItem, order: NativePlaylistOrder, fallbackTracks: [ApplePlaylistTrack] = [],
                             file: URL, progress: PlaylistProgressHandler? = nil) async throws -> PlaylistLoadResult {
        try await playPlaylist(order: order, fallbackTracks: fallbackTracks, file: file, progress: progress) { _ in
            guard let current = try await applePlaylistFavorites().first(where: { $0.id == favorite.id && $0.identity == favorite.identity }),
                  let metadata = current.resourceMetadata, let sid = current.serviceID else {
                throw ProbeError("The Apple Music favorite changed. Refresh Music and try again.")
            }
            return PlaylistResource(uri: current.uri, metadata: metadata, serviceID: sid)
        }
    }

    /// Returns the songs left out: those Apple Music could not identify or Sonos refused, and those never sent.
    @discardableResult
    public func playApplePlaylist(_ id: ApplePlaylistID, title: String = "", order: NativePlaylistOrder,
                                  fallbackTracks: [ApplePlaylistTrack] = [], file: URL, progress: PlaylistProgressHandler? = nil) async throws -> PlaylistLoadResult {
        try await playPlaylist(order: order, fallbackTracks: fallbackTracks, file: file, progress: progress) {
            try await resource(for: id, title: title, appleIDs: $0.appleIDs)
        }
    }

    private func playPlaylist(order: NativePlaylistOrder, fallbackTracks: [ApplePlaylistTrack], file: URL, progress: PlaylistProgressHandler?,
                              resource: (QueueSnapshot) async throws -> PlaylistResource) async throws -> PlaylistLoadResult {
        try await TrialFile.exclusively(at: file) {
            let snapshot = try TrialFile.load(file)
            let reference = try await resource(snapshot)
            let queueActions = try await advertisedActions(for: "Queue")
            let avActions = try await advertisedActions(for: "AVTransport")
            var methods: [PlaylistAppendMethod] = []
            if queueActions.isSuperset(of: ["AddURI", "Browse"]) { methods.append(.queue) }
            if avActions.contains("AddMultipleURIsToQueue") { methods.append(.transport) }
            guard !methods.isEmpty, avActions.contains("RemoveTrackRangeFromQueue") else {
                throw ProbeError("This speaker cannot append and restore a playlist queue.")
            }
            let trial = try await QueueTrial.start(player: self, snapshot: snapshot, file: file)
            return try await trial.appendAndPlay(reference, order: order, methods: methods, preview: fallbackTracks, progress: progress)
        }
    }

    /// Adds the next window of a playlist this speaker started, after checking that the queue still ends
    /// where the previous window left it. Playback is left alone; a failure stops adding without removing what plays.
    public func continuePlaylist(_ next: PlaylistContinuation, progress: PlaylistProgressHandler? = nil) async throws -> PlaylistLoadResult {
        guard next.coordinatorID == id else { throw ProbeError("The playlist belongs to another room.") }
        return try await TrialFile.exclusively(at: next.file) {
            let snapshot = try TrialFile.load(next.file)
            let trial = try QueueTrial.resume(player: self, snapshot: snapshot, file: next.file)
            return try await trial.appendNext(next, progress: progress)
        }
    }

    /// Plays a favorite with Sonos shuffle. See `shuffle(_:snapshot:)`.
    public func shuffleFavorite(_ favorite: DirectoryItem, snapshot: QueueSnapshot) async throws -> TransportState? {
        guard let current = try await applePlaylistFavorites().first(where: { $0.id == favorite.id && $0.identity == favorite.identity }),
              let metadata = current.resourceMetadata, let sid = current.serviceID else {
            throw ProbeError("The Apple Music favorite changed. Refresh Music and try again.")
        }
        return try await shuffle(PlaylistResource(uri: current.uri, metadata: metadata, serviceID: sid), snapshot: snapshot)
    }

    /// Plays an Apple Music playlist with Sonos shuffle. See `shuffle(_:snapshot:)`.
    public func shuffleApplePlaylist(_ id: ApplePlaylistID, title: String = "", snapshot: QueueSnapshot) async throws -> TransportState? {
        try await shuffle(resource(for: id, title: title, appleIDs: snapshot.appleIDs), snapshot: snapshot)
    }

    /// Lets Sonos open the playlist in one request, removes everything queued before it, and plays it in
    /// Sonos's own shuffle from a random song. The previous queue is not saved and cannot be restored.
    /// Returns nil when Sonos refuses the playlist or adds no songs; the queue then still holds what it had,
    /// and the room is back on the station or input it was playing.
    private func shuffle(_ resource: PlaylistResource, snapshot: QueueSnapshot) async throws -> TransportState? {
        _ = try await currentGroup(snapshot.group)
        try await requireActions(["SetPlayMode", "Seek", "Play", "RemoveTrackRangeFromQueue", "SetAVTransportURI"], for: "AVTransport")
        let queueActions = try await advertisedActions(for: "Queue")
        let avActions = try await advertisedActions(for: "AVTransport")
        var methods: [PlaylistAppendMethod] = []
        if queueActions.contains("AddURI") { methods.append(.queue) }
        if avActions.contains("AddMultipleURIsToQueue") { methods.append(.transport) }
        guard !methods.isEmpty else { throw ProbeError("This speaker cannot add a playlist to its queue.") }
        let queueSource = "x-rincon-queue:\(id)#0"
        let original = try await transport()
        let switched = original.source != queueSource
        if switched {
            _ = try await av("SetAVTransportURI", [("CurrentURI", queueSource), ("CurrentURIMetaData", "")])
        }
        // Sonos refused the playlist or added nothing: return the room to its station or input, so the
        // caller's fallback snapshot, and any restore from it, keeps the room's original source.
        func refused() async throws -> TransportState? {
            if switched, !original.source.isEmpty {
                _ = try await av("SetAVTransportURI", [("CurrentURI", original.source), ("CurrentURIMetaData", original.sourceMetadata)])
                if original.state == "PLAYING" { _ = try await av("Play", [("Speed", "1")]) }
            }
            return nil
        }
        let before = try await directoryPage("Q:0", offset: 0, count: 1)
        var response: Element?
        for method in methods {
            do {
                switch method {
                case .queue:
                    response = try await soap("Queue", "AddURI", [
                        ("QueueID", "0"), ("UpdateID", String(before.revision)),
                        ("EnqueuedURI", resource.uri), ("EnqueuedURIMetaData", resource.metadata),
                        ("DesiredFirstTrackNumberEnqueued", "0"), ("EnqueueAsNext", "0")
                    ])
                case .transport:
                    response = try await av("AddMultipleURIsToQueue", [
                        ("UpdateID", String(before.revision)), ("NumberOfURIs", "1"),
                        ("EnqueuedURIs", resource.uri), ("EnqueuedURIsMetaData", resource.metadata),
                        ("ContainerURI", ""), ("ContainerMetaData", ""),
                        ("DesiredFirstTrackNumberEnqueued", "0"), ("EnqueueAsNext", "0")
                    ])
                }
                break
            } catch let fault as SOAPFault where fault.code == "800" { continue }
        }
        guard let response else { return try await refused() }
        let first = try response.number("FirstTrackNumberEnqueued")
        let count = try response.number("NumTracksAdded")
        let length = try response.number("NewQueueLength")
        guard count > 0 else { return try await refused() }
        guard first == before.total + 1, length == before.total + count else {
            throw ProbeError("Sonos added the playlist somewhere unexpected. Check the queue in the Sonos app.")
        }
        if before.total > 0 {
            _ = try await av("RemoveTrackRangeFromQueue", [("UpdateID", try response.value("NewUpdateID")),
                ("StartingIndex", "1"), ("NumberOfTracks", String(before.total))])
        }
        _ = try await av("SetPlayMode", [("NewPlayMode", "SHUFFLE_NOREPEAT")])
        _ = try await av("Seek", [("Unit", "TRACK_NR"), ("Target", String(Int.random(in: 1...count)))])
        _ = try await av("Play", [("Speed", "1")])
        return try await transport()
    }

    public func rearrange(file: URL, positions: [Int]) async throws {
        try await TrialFile.exclusively(at: file) {
            let snapshot = try TrialFile.load(file)
            if let reason = snapshot.queueEditUnavailable { throw ProbeError(reason) }
            guard positions.sorted() == Array(snapshot.listing.items.indices) else { throw ProbeError("Invalid queue order.") }
            let trial = try await QueueTrial.start(player: self, snapshot: snapshot, file: file)
            try await trial.reorder(to: positions.map { snapshot.listing.items[$0].identity })
        }
    }

    /// Arrange already-owned resources at the end so only the selected playlist plays through.
    public func playObservedPlaylist(identifiers: [Set<String>], positions: [Int], file: URL) async throws {
        try await TrialFile.exclusively(at: file) {
            let snapshot = try TrialFile.load(file)
            guard let matched = snapshot.observedSlots(for: identifiers), positions.sorted() == Array(matched.indices) else {
                throw ProbeError("The speaker queue does not contain every playlist entry.")
            }
            let selected = Set(matched)
            let prefix = snapshot.listing.items.indices.filter { !selected.contains($0) }
            let ordered = positions.map { matched[$0] }
            let trial = try await QueueTrial.start(player: self, snapshot: snapshot, file: file)
            try await trial.reorder(to: (prefix + ordered).map { snapshot.listing.items[$0].identity })
            try await trial.playFrom(track: prefix.count + 1, uri: snapshot.listing.items[ordered[0]].uri)
        }
    }

    public func restore(file: URL) async throws {
        try await TrialFile.exclusively(at: file) {
            let snapshot = try TrialFile.load(file)
            let trial = try QueueTrial.resume(player: self, snapshot: snapshot, file: file)
            try await trial.restore()
        }
    }
}

struct AppendReceipt: Codable {
    let first: Int
    let count: Int
    let total: Int
    let revision: Int
}

private enum PlaylistAppendMethod: String, Sendable {
    case queue = "AddURI"
    case transport = "AddMultipleURIsToQueue"
}

struct Recovery: Codable {
    let captured: Date
    let coordinator: String
    let originalTransport: TransportState
    var order: [String]
    var revision: Int
    var originalSourceCanSeek: Bool?
    // Written before dispatch. A lost SOAP response can mean the move actually happened.
    var pendingOrder: [String]?
    var pendingRevision: Int?
    var awaitingAppend: Bool?
    var receipt: AppendReceipt?
    // receipt describes all accepted appends. The in-flight batch has its own receipt
    // so a restart cannot confuse the previous batch with one whose response was lost.
    var batchInFlight: Bool?
    var batchReceipt: AppendReceipt?
    // Record a source switch before sending it, so an interrupted idle-room trial can restore either outcome.
    var temporarySourceIntent: Bool?
    var playbackIntent: Bool?
    var restored = false
}

private final class QueueTrial {
    let player: Speaker
    let snapshot: QueueSnapshot
    let journal: URL
    private var recovery: Recovery
    private var isRestoring = false

    private init(_ player: Speaker, _ snapshot: QueueSnapshot, _ journal: URL, _ recovery: Recovery) {
        self.player = player
        self.snapshot = snapshot
        self.journal = journal
        self.recovery = recovery
    }

    static func start(player: Speaker, snapshot: QueueSnapshot, file: URL) async throws -> QueueTrial {
        let journal = file.appendingPathExtension("recovery")
        guard !FileManager.default.fileExists(atPath: journal.path) else {
            throw ProbeError("This snapshot already has a trial. Use Restore or save a fresh inspection.")
        }
        try await player.requireActions(["ReorderTracksInQueue", "Seek", "Play", "Stop", "Pause", "SetPlayMode"], for: "AVTransport")
        if !snapshot.hasSelectedQueue {
            try await player.requireActions(["SetAVTransportURI"], for: "AVTransport")
        }
        let fresh = try await player.snapshot(snapshot.group)
        if let reason = fresh.playlistTrialUnavailable { throw ProbeError(reason) }
        guard fresh.listing.updateID == snapshot.listing.updateID, fresh.listing.identities == snapshot.listing.identities,
              fresh.transport.source == snapshot.transport.source, fresh.transport.state == snapshot.transport.state,
              fresh.transport.playMode == snapshot.transport.playMode, fresh.transport.track == snapshot.transport.track,
              snapshot.sourceCanSeek == nil || fresh.sourceCanSeek == snapshot.sourceCanSeek,
              fresh.sourceCanSeek != true || fresh.transport.trackURI == snapshot.transport.trackURI,
              (!snapshot.hasSelectedQueue && fresh.sourceCanSeek != true) || fresh.transport.state == "PLAYING" ||
                fresh.transport.elapsed == snapshot.transport.elapsed else {
            throw ProbeError("The queue or playback state changed since inspection. Save a fresh inspection.")
        }
        let record = Recovery(captured: snapshot.captured, coordinator: player.id, originalTransport: fresh.transport,
                              order: fresh.listing.identities, revision: fresh.listing.updateID, originalSourceCanSeek: fresh.sourceCanSeek)
        try TrialFile.write(record, at: journal, replace: false)
        return QueueTrial(player, snapshot, journal, record)
    }

    static func resume(player: Speaker, snapshot: QueueSnapshot, file: URL) throws -> QueueTrial {
        let journal = file.appendingPathExtension("recovery")
        guard FileManager.default.fileExists(atPath: journal.path) else {
            throw ProbeError("No changes were started with this snapshot.")
        }
        let record = try JSONDecoder().decode(Recovery.self, from: Data(contentsOf: journal))
        guard record.coordinator == player.id, record.captured == snapshot.captured else {
            throw ProbeError("The recovery record belongs to another speaker or snapshot.")
        }
        guard !record.restored else { throw ProbeError("This trial was already restored.") }
        return QueueTrial(player, snapshot, journal, record)
    }

    private func save() throws { try TrialFile.write(recovery, at: journal, replace: true) }

    private func checkSource() async throws {
        _ = try await player.currentGroup(snapshot.group)
        let source = try await player.av("GetMediaInfo").value("CurrentURI")
        let switched = recovery.temporarySourceIntent == true
        let expected = switched ? queueSource : snapshot.transport.source
        guard source == expected || (isRestoring && switched && source == snapshot.transport.source) else {
            throw ProbeError("The group switched playback source. Inspect the room before continuing.")
        }
    }

    /// A queue revision is opaque. Re-read order after the move because AVTransport returns no new revision.
    @discardableResult
    private func reconcile(forRestore: Bool = false) async throws -> DirectoryListing {
        try await checkSource()
        let live = try await player.directory("Q:0")
        if recovery.awaitingAppend == true {
            let batch = recovery.batchInFlight == true
            if let receipt = batch ? recovery.batchReceipt : recovery.receipt {
                let base = recovery.order.count
                // An empty expansion has no first slot and may leave the revision unchanged.
                let validRange = receipt.count == 0 || (receipt.first == base + 1 && receipt.revision != recovery.revision)
                guard validRange, receipt.total == base + receipt.count,
                      live.updateID == receipt.revision, receipt.revision != 0 || receipt.revision == recovery.revision,
                      live.items.count == receipt.total, live.identities.starts(with: recovery.order) else {
                    throw ProbeError("The appended range could not be verified. Inspect the queue before editing it.")
                }
                recovery.order = live.identities
                recovery.revision = live.updateID
                if batch, receipt.count > 0 { recordAcceptedBatches(total: receipt.total) }
                if !batch, receipt.count == 0 { recovery.receipt = nil }
            } else if live.identities != recovery.order || live.updateID != recovery.revision {
                throw ProbeError("The append response was lost. Its ownership is uncertain. Inspect the original snapshot and current queue.")
            }
            recovery.awaitingAppend = false
            recovery.batchInFlight = nil
            recovery.batchReceipt = nil
            try save()
            return live
        }
        if live.identities == recovery.order, live.updateID == recovery.revision {
            if recovery.pendingOrder != nil {
                recovery.pendingOrder = nil
                recovery.pendingRevision = nil
                try save()
            }
            return live
        }
        if let pending = recovery.pendingOrder, live.identities == pending,
           live.updateID != 0, live.updateID != recovery.revision, recovery.pendingRevision.map({ $0 == live.updateID }) ?? true {
            recovery.order = pending
            recovery.revision = live.updateID
            recovery.pendingOrder = nil
            recovery.pendingRevision = nil
            try save()
            return live
        }
        if forRestore, recovery.pendingOrder == nil, live.identities == recovery.order,
           try restoredTrialsConnect(to: live.updateID) {
            recovery.revision = live.updateID
            try save()
            return live
        }
        throw ProbeError("The queue changed outside this trial. The snapshot is available for inspection.")
    }

    /// A later, verified restore can return the same queue at a new revision. Each link must
    /// account for the exact starting revision, group and order. An external edit leaves a gap.
    private func restoredTrialsConnect(to liveRevision: Int) throws -> Bool {
        let transitions = try TrialFile.restoreLinks(in: journal.deletingLastPathComponent(),
                                                    for: snapshot.group, order: recovery.order, since: recovery.captured)
        var verified: Set<Int> = [recovery.revision]
        for transition in transitions.sorted(by: { $0.captured < $1.captured }) where verified.contains(transition.from) {
            if transition.to == liveRevision { return true }
            verified.insert(transition.to)
        }
        return false
    }

    func reorder(to desired: [String]) async throws {
        try await reconcile()
        guard desired.count == recovery.order.count else { throw ProbeError("The queue length changed.") }
        guard recovery.order != desired else { return }
        // The Queue service returns the new revision atomically with the move.
        // Older AVTransport-only players require a full comparison after each move.
        let supportsReceipts = (try? await player.requireActions(["ReorderTracks", "Browse"], for: "Queue")) != nil
        if supportsReceipts {
            let current = try await player.soap("Queue", "Browse", [("QueueID", "0"), ("StartingIndex", "0"), ("RequestedCount", "1")])
            guard try current.number("UpdateID") == recovery.revision, try current.number("TotalMatches") == desired.count else {
                throw ProbeError("The speaker's queue services disagree about the current revision.")
            }
        }
        for destination in desired.indices where recovery.order[destination] != desired[destination] {
            try Task.checkCancellation()
            guard let source = recovery.order[(destination + 1)...].firstIndex(of: desired[destination]) else {
                throw ProbeError("A saved track could not be matched.")
            }
            var count = 1
            while source + count < desired.count, recovery.order[source + count] == desired[destination + count] {
                count += 1
            }
            var expected = recovery.order
            let block = Array(expected[source..<(source + count)])
            expected.removeSubrange(source..<(source + count))
            expected.insert(contentsOf: block, at: destination)
            recovery.pendingOrder = expected
            try save()
            try await checkSource()
            let move = [("StartingIndex", String(source + 1)), ("NumberOfTracks", String(count)),
                        ("InsertBefore", String(destination + 1)), ("UpdateID", String(recovery.revision))]
            if supportsReceipts {
                let receipt = try await player.soap("Queue", "ReorderTracks", [("QueueID", "0")] + move)
                let revision = try receipt.number("NewUpdateID")
                guard revision != 0, revision != recovery.revision else { throw ProbeError("The speaker returned an invalid move revision.") }
                recovery.pendingRevision = revision
                try save()
                let head = try await player.directoryPage("Q:0", offset: destination, count: 1)
                guard head.revision == revision, head.total == desired.count, head.items.first?.identity == expected[destination] else {
                    throw ProbeError("The moved tracks could not be verified. Inspect the queue before continuing.")
                }
                recovery.revision = revision
                recovery.order = expected
                recovery.pendingOrder = nil
                recovery.pendingRevision = nil
                try save()
            } else {
                _ = try await player.av("ReorderTracksInQueue", move)
                try await reconcile()
                guard recovery.order == expected else { throw ProbeError("The speaker did not apply the move.") }
            }
        }
        if supportsReceipts { try await reconcile() }
    }

    /// Returns the songs left out. A playlist Sonos expands itself leaves none out.
    func appendAndPlay(_ resource: PlaylistResource, order: NativePlaylistOrder, methods: [PlaylistAppendMethod],
                       preview: [ApplePlaylistTrack], progress: PlaylistProgressHandler?) async throws -> PlaylistLoadResult {
        let tracks = resource.tracks(preview)
        try await reconcile()
        if methods.contains(.queue) {
            // Confirm the two services agree about the target before switching inputs.
            let queue = try await player.soap("Queue", "Browse", [("QueueID", "0"), ("StartingIndex", "0"), ("RequestedCount", "1")])
            guard try queue.number("UpdateID") == recovery.revision, try queue.number("TotalMatches") == recovery.order.count else {
                throw ProbeError("The speaker's two queue services disagree about the default queue.")
            }
        }
        if !snapshot.hasSelectedQueue {
            recovery.temporarySourceIntent = true
            try save()
            _ = try await player.av("SetAVTransportURI", [("CurrentURI", queueSource), ("CurrentURIMetaData", "")])
            try await verify { $0.source == self.queueSource }
            try await reconcile()
        }
        // Putting an expanded playlist in another order takes about one speaker request per song, and
        // playback waits for all of them: minutes for a playlist of thousands. When every song can be
        // added on its own, add them in the chosen order instead, so playback starts after the first batch.
        if let tracks, DirectLoad.applies(order: order, preview: preview, tracks: tracks) {
            return try await appendTracksAndPlay(tracks, serviceID: resource.serviceID, methods: methods, progress: progress)
        }
        for method in methods {
            do {
                try await append(resource, using: method)
                break
            } catch let fault as SOAPFault where fault.action == method.rawValue {
                // A lost reply can mean the container was already expanded. Retry only after
                // a definite rejection and positive verification of the original order and revision.
                try await reconcile()
                if fault.code == "800", method != methods.last { continue }
                if fault.code == "800", let tracks {
                    return try await appendTracksAndPlay(tracks, serviceID: resource.serviceID, methods: methods, progress: progress)
                }
                try await finishRejectedAppend()
                if fault.code == "800" {
                    let reason: PlaylistRejectedError.Reason = preview.isEmpty ? .noSongList
                        : preview.contains(where: \.isAddressable) ? .unusableReference : .noAddressableSongs
                    throw PlaylistRejectedError(code: fault.code, songCount: preview.count, reason: reason)
                }
                throw ProbeError("Sonos could not add this Apple Music playlist (\(fault.code)). Check that it plays with the linked account in the Sonos app.")
            }
        }
        let current = try await reconcile()
        let suffix = current.items.dropFirst(snapshot.listing.items.count)
        let ordered: [DirectoryItem]
        do {
            guard !suffix.isEmpty else { throw ProbeError("Sonos returned an empty Apple Music playlist.") }
            guard suffix.allSatisfy({ $0.kind.hasPrefix("object.item.audioItem.musicTrack") && $0.serviceID == resource.serviceID }) else {
                throw ProbeError("Sonos did not return the expected Apple Music tracks.")
            }
            if case .shuffle = order, !preview.isEmpty {
                // A loaded preview already chose the shuffle. Match its actual occurrences
                // rather than generating another permutation when the speaker expands it.
                ordered = try NativePlaylistOrder.matchedEntries(identifiers: preview.map(\.identifiers),
                                                                  positions: Array(preview.indices)).apply(to: Array(suffix))
            } else {
                ordered = try order.apply(to: Array(suffix))
            }
            if !preview.isEmpty {
                guard ordered.count == preview.count, zip(ordered, preview).allSatisfy({ item, entry in
                    entry.identifiers.isEmpty || item.appleSongID.map(entry.identifiers.contains) == true
                }) else {
                    throw ProbeError("The playlist expanded by Sonos differs from the Apple Music track list.")
                }
            }
        } catch {
            let reason = error.localizedDescription
            // Playback has not started. Roll back only our receipted suffix without seeking the original track.
            try await reconcile()
            // Replace what Sonos expanded only when the song list loses nothing: every entry is
            // addressable, or Sonos added no tracks at all. Otherwise the replacement would drop
            // songs Sonos had supplied.
            if let tracks, tracks.unidentified.isEmpty || suffix.isEmpty {
                try await removeVerifiedAppend()
                recovery.receipt = nil
                try save()
                return try await appendTracksAndPlay(tracks, serviceID: resource.serviceID, methods: methods, progress: progress)
            }
            try await finishRejectedAppend()
            throw ProbeError("\(reason) Your previous queue was restored.")
        }
        try await reorder(to: snapshot.listing.identities + ordered.map(\.identity))
        try await playFrom(track: snapshot.listing.items.count + 1, uri: ordered[0].uri)
        return PlaylistLoadResult()
    }

    private var queueSource: String { "x-rincon-queue:\(player.id)#0" }

    private func recordAcceptedBatches(total: Int) {
        let base = snapshot.listing.items.count
        recovery.receipt = AppendReceipt(first: base + 1, count: total - base, total: total, revision: recovery.revision)
    }

    func appendNext(_ next: PlaylistContinuation, progress: PlaylistProgressHandler?) async throws -> PlaylistLoadResult {
        let live = try await reconcile()
        guard live.items.count == next.queueLength, recovery.playbackIntent == true else {
            throw ProbeError("The queue changed after the playlist started.")
        }
        return try await appendTracksAndPlay(AppleTrackList(resources: next.tracks, unidentified: []), serviceID: next.serviceID,
                                             methods: next.methods, progress: progress, continuing: next)
    }

    /// Adds up to `DirectLoad.window` songs once playback has started and returns the rest as a continuation.
    /// When `continuing` is set, playback is already under way: a failure stops adding but leaves the queue alone.
    private func appendTracksAndPlay(_ list: AppleTrackList, serviceID: String, methods: [PlaylistAppendMethod],
                                     progress: PlaylistProgressHandler?, continuing: PlaylistContinuation? = nil) async throws -> PlaylistLoadResult {
        let tracks = list.resources
        let extending = continuing != nil
        let offset = continuing?.added ?? 0
        let overall = continuing?.total ?? tracks.count
        // An extension never restores: the listener is already hearing the songs queued before it.
        func abandon() async throws { if !extending { try await finishRejectedAppend() } }
        func failure(_ reason: String) -> ProbeError {
            ProbeError(extending ? "\(reason) The songs already queued keep playing." : "\(reason) Your previous queue was restored.")
        }
        var useQueue = !methods.contains(.transport)
        var batchSize = useQueue ? 1 : 16
        var successfulBatches = 0
        var singletonRetries = 0
        let retryDelays = SongRefusal.retryDelays
        var skipped = list.unidentified
        var notAttempted: [String] = []
        var refusedInARow = 0
        var started = extending
        var start = 0
        while start < tracks.count {
            // Once playback has started, leave the rest for a later window.
            if started, start >= DirectLoad.window { break }
            if Task.isCancelled {
                // No request is in flight between batches. Restore only after the journal matches.
                try await Task.detached {
                    try await self.reconcile()
                    if !extending { try await self.finishRejectedAppend() }
                }.value
                throw CancellationError()
            }
            // End the first window on its last song rather than a whole batch past it.
            let windowEnd = start < DirectLoad.window ? DirectLoad.window : tracks.count
            let batch = tracks[start..<min(start + batchSize, tracks.count, windowEnd)]
            try await checkSource()
            let base = recovery.order.count
            recovery.batchInFlight = true
            recovery.awaitingAppend = true
            try save()
            let response: Element
            do {
                if useQueue {
                    response = try await addURI(tracks[start].uri, metadata: tracks[start].metadata)
                } else {
                    response = try await addMultipleURIs(batch.map(\.uri), metadata: batch.map(\.metadata))
                }
            } catch let fault as SOAPFault {
                try await reconcile()
                successfulBatches = 0
                if fault.code == "800", batch.count > 1 {
                    batchSize = max(1, batch.count / 2)
                    continue
                }
                if fault.code == "800", !useQueue, methods.contains(.queue) {
                    batchSize = 1
                    useQueue = true
                    continue
                }
                // Once a song has been left out, later refusals are more likely to be unavailable
                // songs than a temporary provider fault, so retry them once instead of three times.
                let retryLimit = skipped.count > list.unidentified.count ? min(1, retryDelays.count) : retryDelays.count
                if fault.code == "800", batch.count == 1, singletonRetries < retryLimit {
                    let delay = retryDelays[singletonRetries]
                    singletonRetries += 1
                    // A provider can reject a previously playable song temporarily.
                    // Check the entire queue again after the delay, before resending.
                    do { try await Task.sleep(for: .seconds(delay)) }
                    catch is CancellationError { continue }
                    try await reconcile()
                    continue
                }
                if fault.code == "800", batch.count == 1, refusedInARow + 1 < SongRefusal.limitInARow {
                    // Apple Music can keep a song in a playlist after it leaves the catalog. The refused
                    // request added nothing, as reconcile verified, so continue without that song.
                    skipped.append(tracks[start].title)
                    refusedInARow += 1
                    singletonRetries = 0
                    start += 1
                    continue
                }
                if fault.code == "800", batch.count == 1, started {
                    // The playlist is already playing. Stop loading rather than tearing down what
                    // the listener hears. Report this refused song apart from the songs never sent.
                    skipped.append(tracks[start].title)
                    notAttempted = tracks[(start + 1)...].map(\.title)
                    break
                }
                try await abandon()
                if fault.code == "800", batch.count == 1 {
                    throw ProbeError("Sonos refused \(SongRefusal.limitInARow) songs in a row, most recently “\(tracks[start].title)” (track \(start + 1) of \(tracks.count), error \(fault.code)). Your previous queue was restored. Check that Apple Music plays in the Sonos app, then try again.")
                }
                throw failure("Sonos could not add “\(tracks[start].title)” (track \(offset + start + 1) of \(overall), error \(fault.code)).")
            }
            let receipt = try AppendReceipt(first: response.number("FirstTrackNumberEnqueued"), count: response.number("NumTracksAdded"),
                                            total: response.number("NewQueueLength"), revision: response.number("NewUpdateID"))
            recovery.batchReceipt = receipt
            try save()
            if receipt.count == 0 {
                try await reconcile()
                try await abandon()
                throw failure("Sonos added no tracks from this batch.")
            }
            guard receipt.first == base + 1, receipt.total == base + receipt.count,
                  receipt.revision != 0, receipt.revision != recovery.revision else {
                throw ProbeError("Sonos returned an unverified playlist range. Inspect the room before continuing.")
            }
            // Read only this receipt's suffix at its exact revision. The final reconcile
            // compares the entire queue once, including the untouched original prefix.
            var added: [DirectoryItem] = []
            while added.count < receipt.count {
                let page = try await player.directoryPage("Q:0", offset: base + added.count, count: min(100, receipt.count - added.count))
                guard page.revision == receipt.revision, page.total == receipt.total else {
                    throw ProbeError("The queue changed while checking the new playlist tracks.")
                }
                added.append(contentsOf: page.items)
            }
            recovery.order += added.map(\.identity)
            recovery.revision = receipt.revision
            recordAcceptedBatches(total: receipt.total)
            recovery.batchInFlight = nil
            recovery.batchReceipt = nil
            recovery.awaitingAppend = false
            try save()
            guard added.count == batch.count, zip(added, batch).allSatisfy({ $1.matches($0, serviceID: serviceID) }) else {
                try await reconcile()
                try await abandon()
                throw ProbeError(extending ? "Sonos returned different tracks from the Apple Music playlist."
                                 : "Sonos returned different tracks from the Apple Music playlist. The appended tracks were removed.")
            }
            // Start promptly on the first verified range. Later appends only extend
            // the queue, so playback can advance naturally or the listener can pause.
            // Skipped songs were never added, so the first accepted song is always right after the original queue.
            let initial: TransportState?
            if !started, let first = added.first {
                initial = try await playFrom(track: snapshot.listing.items.count + 1, uri: first.uri)
                started = true
            } else { initial = nil }
            start += batch.count
            await progress?(offset + start, overall, initial)
            singletonRetries = 0
            refusedInARow = 0
            successfulBatches += 1
            if methods.contains(.transport), batchSize < 16, successfulBatches >= 4 {
                // An isolated slow track should not force the rest of a long playlist
                // through one-at-a-time requests. Grow gradually after verified successes.
                batchSize = min(16, batchSize * 2)
                useQueue = false
                successfulBatches = 0
            }
        }
        try await reconcile()
        guard started else {
            // Every song was left out, so nothing plays. Return the room to its previous state.
            try await finishRejectedAppend()
            throw ProbeError("Sonos could not add any of this playlist’s songs. Your previous queue was restored.")
        }
        let rest = start < tracks.count && notAttempted.isEmpty
            ? PlaylistContinuation(file: journal.deletingPathExtension(), coordinatorID: player.id, queueLength: recovery.order.count,
                                   added: offset + start, total: overall, tracks: Array(tracks[start...]), serviceID: serviceID, methods: methods)
            : nil
        return PlaylistLoadResult(skipped: skipped, notAttempted: notAttempted, continuation: rest)
    }

    private func addURI(_ uri: String, metadata: String) async throws -> Element {
        try await player.soap("Queue", "AddURI", [
            ("QueueID", "0"), ("UpdateID", String(recovery.revision)),
            ("EnqueuedURI", uri), ("EnqueuedURIMetaData", metadata),
            ("DesiredFirstTrackNumberEnqueued", "0"), ("EnqueueAsNext", "0")
        ])
    }

    private func addMultipleURIs(_ uris: [String], metadata: [String]) async throws -> Element {
        try await player.av("AddMultipleURIsToQueue", [
            ("UpdateID", String(recovery.revision)), ("NumberOfURIs", String(uris.count)),
            ("EnqueuedURIs", uris.joined(separator: " ")), ("EnqueuedURIsMetaData", metadata.joined(separator: " ")),
            ("ContainerURI", ""), ("ContainerMetaData", ""),
            ("DesiredFirstTrackNumberEnqueued", "0"), ("EnqueueAsNext", "0")
        ])
    }

    private func append(_ resource: PlaylistResource, using method: PlaylistAppendMethod) async throws {
        try await checkSource()
        recovery.awaitingAppend = true
        try save()
        let response: Element
        switch method {
        case .queue:
            response = try await addURI(resource.uri, metadata: resource.metadata)
        case .transport:
            // AVTransport's batch action accepts one native container and, unlike
            // AddURIToQueue, returns the new revision needed for ownership and restore.
            response = try await addMultipleURIs([resource.uri], metadata: [resource.metadata])
        }
        recovery.receipt = try AppendReceipt(first: response.number("FirstTrackNumberEnqueued"), count: response.number("NumTracksAdded"),
                                             total: response.number("NewQueueLength"), revision: response.number("NewUpdateID"))
        try save()
    }

    private func finishRejectedAppend() async throws {
        if recovery.temporarySourceIntent == true || recovery.playbackIntent == true {
            try await restore()
        } else {
            try await removeVerifiedAppend()
            recovery.restored = true
            try save()
        }
    }

    @discardableResult
    func playFrom(track: Int, uri: String) async throws -> TransportState {
        try await reconcile()
        let current = try await player.transport()
        guard current.source == queueSource else { throw ProbeError("The room switched playback source before playback started.") }
        recovery.playbackIntent = true
        try save()
        if current.playMode != "NORMAL" { _ = try await player.av("SetPlayMode", [("NewPlayMode", "NORMAL")]) }
        _ = try await player.av("Seek", [("Unit", "TRACK_NR"), ("Target", String(track))])
        _ = try await player.av("Play", [("Speed", "1")])
        return try await verify { $0.source == self.queueSource && $0.state == "PLAYING" &&
            $0.track == track && $0.trackURI == uri && $0.playMode == "NORMAL" }
    }

    private func removeVerifiedAppend() async throws {
        if let receipt = recovery.receipt, recovery.order != snapshot.listing.identities {
            let base = snapshot.listing.items.count
            guard recovery.order.starts(with: snapshot.listing.identities), recovery.order.count == base + receipt.count else {
                throw ProbeError("The original queue and the appended tracks can no longer be separated safely.")
            }
            recovery.pendingOrder = snapshot.listing.identities
            try save()
            _ = try await player.av("RemoveTrackRangeFromQueue", [("UpdateID", String(recovery.revision)),
                ("StartingIndex", String(base + 1)), ("NumberOfTracks", String(receipt.count))])
            try await reconcile()
            guard recovery.order == snapshot.listing.identities else { throw ProbeError("Sonos did not remove the appended range.") }
        }
    }

    private var reconciledEmptyAppend: Bool {
        recovery.awaitingAppend == false && recovery.receipt == nil && recovery.batchReceipt == nil &&
            recovery.batchInFlight != true && recovery.pendingOrder == nil && recovery.order == snapshot.listing.identities &&
            recovery.temporarySourceIntent != true && recovery.playbackIntent != true
    }

    func restore() async throws {
        isRestoring = true
        // A verified empty append with no transport commands needs only a journal update.
        // The listener may already have changed sources since the append was reconciled.
        if !reconciledEmptyAppend { try await reconcile(forRestore: true) }
        if reconciledEmptyAppend {
            recovery.restored = true
            try save()
            return
        }
        let original = recovery.originalTransport
        let current = try await player.transport()
        // Stop/pause before seeking if the original room was quiet.
        if ["STOPPED", "NO_MEDIA_PRESENT"].contains(original.state), ["PLAYING", "PAUSED_PLAYBACK"].contains(current.state) {
            _ = try await player.av("Stop")
        }
        if original.state == "PAUSED_PLAYBACK" && current.state == "PLAYING" { _ = try await player.av("Pause") }
        try await removeVerifiedAppend()
        try await reorder(to: snapshot.listing.identities)
        let afterMoves = try await player.transport()
        if !snapshot.hasSelectedQueue || snapshot.unpositionedQueue {
            // An idle room may have no URI to reselect. Restore its saved mode while
            // the temporary queue can still accept transport commands.
            if original.source.isEmpty, afterMoves.playMode != original.playMode {
                _ = try await player.av("SetPlayMode", [("NewPlayMode", original.playMode)])
            }
            if afterMoves.source != original.source {
                _ = try await player.av("SetAVTransportURI", [("CurrentURI", original.source), ("CurrentURIMetaData", original.sourceMetadata)])
            }
            // A source change can select a different play mode. Read it on the original
            // station or input before deciding whether the speaker needs to change it.
            if !original.source.isEmpty {
                let mode = try await player.av("GetTransportSettings").value("PlayMode")
                if mode != original.playMode {
                    _ = try await player.av("SetPlayMode", [("NewPlayMode", original.playMode)])
                }
            }
            let quiet = ["STOPPED", "NO_MEDIA_PRESENT"]
            let state = try await player.av("GetTransportInfo").value("CurrentTransportState")
            if original.state == "PLAYING" && state != "PLAYING" {
                _ = try await player.av("Play", [("Speed", "1")])
            } else if original.state == "PAUSED_PLAYBACK" && state != "PAUSED_PLAYBACK" {
                if state != "PLAYING" { _ = try await player.av("Play", [("Speed", "1")]) }
                _ = try await player.av("Pause")
            } else if quiet.contains(original.state) && !quiet.contains(state) {
                _ = try await player.av("Stop")
            }
            // Legacy snapshots have no capability field. A live source can advertise an
            // elapsed time for the current song even though its stream cannot seek.
            var canSeek = recovery.originalSourceCanSeek ?? snapshot.sourceCanSeek
            if canSeek == nil, !snapshot.hasSelectedQueue, original.hasTimedSource {
                // Older trials promised to restore the input and state even on players
                // without this action. A transport failure still leaves the journal pending.
                canSeek = try await player.currentSourceCanSeek()
            }
            let seekPosition = canSeek == true
            if seekPosition {
                let selected = try await player.transport()
                if original.track > 0, selected.track != original.track || selected.trackURI != original.trackURI {
                    _ = try await player.av("Seek", [("Unit", "TRACK_NR"), ("Target", String(original.track))])
                }
                _ = try await player.av("Seek", [("Unit", "REL_TIME"), ("Target", original.elapsed)])
            }
            try await verify { state in
                if seekPosition {
                    guard original.track == 0 || state.track == original.track,
                          state.trackURI == original.trackURI, let elapsed = TransportState.seconds(state.elapsed),
                          let saved = TransportState.seconds(original.elapsed), abs(elapsed - saved) <= 2 else { return false }
                }
                return state.source == original.source && (original.source.isEmpty || state.playMode == original.playMode)
                    && (state.state == original.state || (quiet.contains(original.state) && quiet.contains(state.state)))
            }
            try await reconcile()
            recovery.restored = true
            try save()
            return
        }
        if afterMoves.playMode != original.playMode {
            _ = try await player.av("SetPlayMode", [("NewPlayMode", original.playMode)])
        }
        _ = try await player.av("Seek", [("Unit", "TRACK_NR"), ("Target", String(original.track))])
        if TransportState.seconds(original.elapsed) != 0 {
            _ = try await player.av("Seek", [("Unit", "REL_TIME"), ("Target", original.elapsed)])
        }
        let state = try await player.av("GetTransportInfo").value("CurrentTransportState")
        if state != original.state {
            switch original.state {
            case "PLAYING": _ = try await player.av("Play", [("Speed", "1")])
            case "PAUSED_PLAYBACK":
                if state != "PLAYING" {
                    try await reconcile()
                    _ = try await player.av("Play", [("Speed", "1")])
                }
                _ = try await player.av("Pause")
            case "STOPPED": _ = try await player.av("Stop")
            default: throw ProbeError("Unsupported original transport state.")
            }
        }
        try await verify { live in
            guard let elapsed = TransportState.seconds(live.elapsed), let saved = TransportState.seconds(original.elapsed) else { return false }
            return live.source == original.source && live.state == original.state && live.playMode == original.playMode &&
                live.track == original.track && live.trackURI == original.trackURI && abs(elapsed - saved) <= 2
        }
        try await reconcile()
        recovery.restored = true
        try save()
    }

    @discardableResult
    private func verify(_ matches: (TransportState) -> Bool) async throws -> TransportState {
        for attempt in 0..<16 {
            let state = try await player.transport()
            if matches(state) { return state }
            if attempt < 15 { try await Task.sleep(for: .milliseconds(350)) }
        }
        throw ProbeError("The speaker did not confirm the requested track and transport state. The recovery file is available.")
    }
}


extension TrialFile {
    public static func needsRestore(_ file: URL) -> Bool {
        let journal = file.appendingPathExtension("recovery")
        guard FileManager.default.fileExists(atPath: journal.path) else { return false }
        let record = try? JSONDecoder().decode(Recovery.self, from: Data(contentsOf: journal))
        return record?.restored != true
    }
}
