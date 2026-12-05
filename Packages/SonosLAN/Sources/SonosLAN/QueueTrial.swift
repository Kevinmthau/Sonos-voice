import Foundation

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

    public func playFavorite(_ favorite: DirectoryItem, order: NativePlaylistOrder, file: URL) async throws {
        try await playPlaylist(order: order, file: file) { _ in
            guard let current = try await applePlaylistFavorites().first(where: { $0.id == favorite.id && $0.identity == favorite.identity }),
                  let metadata = current.resourceMetadata, let sid = current.serviceID else {
                throw ProbeError("The Apple Music favorite changed. Refresh Music and try again.")
            }
            return PlaylistResource(uri: current.uri, metadata: metadata, serviceID: sid)
        }
    }

    public func playApplePlaylist(_ id: ApplePlaylistID, title: String = "", order: NativePlaylistOrder, file: URL) async throws {
        try await playPlaylist(order: order, file: file) { try await resource(for: id, title: title, appleIDs: $0.appleIDs) }
    }

    private func playPlaylist(order: NativePlaylistOrder, file: URL,
                              resource: (QueueSnapshot) async throws -> PlaylistResource) async throws {
        try await TrialFile.exclusively(at: file) {
            let snapshot = try TrialFile.load(file)
            if let reason = snapshot.playlistTrialUnavailable { throw ProbeError(reason) }
            let reference = try await resource(snapshot)
            try await requireActions(["AddURI", "Browse"], for: "Queue")
            try await requireActions(["RemoveTrackRangeFromQueue"], for: "AVTransport")
            let trial = try await QueueTrial.start(player: self, snapshot: snapshot, file: file)
            try await trial.appendAndPlay(reference, order: order)
        }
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

struct Recovery: Codable {
    let captured: Date
    let coordinator: String
    let originalTransport: TransportState
    var order: [String]
    var revision: Int
    // Written before dispatch. A lost SOAP response can mean the move actually happened.
    var pendingOrder: [String]?
    var pendingRevision: Int?
    var awaitingAppend: Bool?
    var receipt: AppendReceipt?
    // Record a source switch before sending it, so an interrupted idle-room trial can restore either outcome.
    var temporarySourceIntent: Bool?
    var restored = false
}

private final class QueueTrial {
    let player: Speaker
    let snapshot: QueueSnapshot
    let journal: URL
    private var recovery: Recovery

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
              !snapshot.hasSelectedQueue || fresh.transport.state == "PLAYING" || fresh.transport.elapsed == snapshot.transport.elapsed else {
            throw ProbeError("The queue or playback state changed since inspection. Save a fresh inspection.")
        }
        let record = Recovery(captured: snapshot.captured, coordinator: player.id, originalTransport: fresh.transport,
                              order: fresh.listing.identities, revision: fresh.listing.updateID)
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
        let temporaryQueue = "x-rincon-queue:\(player.id)#0"
        guard source == snapshot.transport.source || (recovery.temporarySourceIntent == true && source == temporaryQueue) else {
            throw ProbeError("The group switched playback source. Inspect the room before continuing.")
        }
    }

    /// A queue revision is opaque. Re-read order after the move because AVTransport returns no new revision.
    private func reconcile(allowRestoredTrials: Bool = false) async throws {
        try await checkSource()
        let live = try await player.directory("Q:0")
        if recovery.awaitingAppend == true {
            if let receipt = recovery.receipt {
                let base = snapshot.listing.items.count
                guard receipt.count > 0, receipt.first == base + 1, receipt.total == base + receipt.count,
                      live.updateID == receipt.revision, live.updateID != recovery.revision, live.updateID != 0,
                      live.items.count == receipt.total, live.identities.starts(with: recovery.order) else {
                    throw ProbeError("The appended range could not be verified. Inspect the queue before editing it.")
                }
                recovery.order = live.identities
                recovery.revision = live.updateID
            } else if live.identities != recovery.order || live.updateID != recovery.revision {
                throw ProbeError("The append response was lost. Its ownership is uncertain. Inspect the original snapshot and current queue.")
            }
            recovery.awaitingAppend = false
            try save()
            return
        }
        if live.identities == recovery.order, live.updateID == recovery.revision {
            if recovery.pendingOrder != nil {
                recovery.pendingOrder = nil
                recovery.pendingRevision = nil
                try save()
            }
            return
        }
        if let pending = recovery.pendingOrder, live.identities == pending,
           live.updateID != 0, live.updateID != recovery.revision, recovery.pendingRevision.map({ $0 == live.updateID }) ?? true {
            recovery.order = pending
            recovery.revision = live.updateID
            recovery.pendingOrder = nil
            recovery.pendingRevision = nil
            try save()
            return
        }
        if allowRestoredTrials, recovery.pendingOrder == nil, live.identities == recovery.order,
           try restoredTrialsConnect(to: live.updateID) {
            recovery.revision = live.updateID
            try save()
            return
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

    func appendAndPlay(_ resource: PlaylistResource, order: NativePlaylistOrder) async throws {
        try await reconcile()
        // Check that Queue:0 and ContentDirectory Q:0 refer to the same version on this firmware.
        let queue = try await player.soap("Queue", "Browse", [("QueueID", "0"), ("StartingIndex", "0"), ("RequestedCount", "1")])
        guard try queue.number("UpdateID") == recovery.revision, try queue.number("TotalMatches") == recovery.order.count else {
            throw ProbeError("The speaker's two queue services disagree about the default queue.")
        }
        recovery.awaitingAppend = true
        try save()
        let response = try await player.soap("Queue", "AddURI", [
            ("QueueID", "0"), ("UpdateID", String(recovery.revision)),
            ("EnqueuedURI", resource.uri), ("EnqueuedURIMetaData", resource.metadata),
            ("DesiredFirstTrackNumberEnqueued", "0"), ("EnqueueAsNext", "0")
        ])
        recovery.receipt = try AppendReceipt(first: response.number("FirstTrackNumberEnqueued"), count: response.number("NumTracksAdded"),
                                             total: response.number("NewQueueLength"), revision: response.number("NewUpdateID"))
        try save()
        try await reconcile()
        let current = try await player.directory("Q:0")
        let suffix = current.items.dropFirst(snapshot.listing.items.count)
        guard current.updateID == recovery.revision, current.identities == recovery.order else {
            throw ProbeError("The queue changed while checking the appended playlist. Inspect it before continuing.")
        }
        let ordered: [DirectoryItem]
        do {
            guard !suffix.isEmpty, suffix.allSatisfy({ $0.kind.hasPrefix("object.item.audioItem.musicTrack") && $0.serviceID == resource.serviceID }) else {
                throw ProbeError("Sonos did not return the expected Apple Music tracks.")
            }
            ordered = try order.apply(to: Array(suffix))
        } catch {
            let reason = error.localizedDescription
            // Playback has not started. Roll back only our receipted suffix without seeking the original track.
            try await reconcile()
            try await removeVerifiedAppend()
            recovery.restored = true
            try save()
            throw ProbeError("\(reason) The appended tracks were removed.")
        }
        try await reorder(to: snapshot.listing.identities + ordered.map(\.identity))
        try await playFrom(track: snapshot.listing.items.count + 1, uri: ordered[0].uri)
    }

    func playFrom(track: Int, uri: String) async throws {
        try await reconcile()
        let current = try await player.transport()
        let queueSource = "x-rincon-queue:\(player.id)#0"
        if current.source != queueSource {
            guard !snapshot.hasSelectedQueue, current.source == snapshot.transport.source else {
                throw ProbeError("The original source changed.")
            }
            recovery.temporarySourceIntent = true
            try save()
            _ = try await player.av("SetAVTransportURI", [("CurrentURI", queueSource), ("CurrentURIMetaData", "")])
        }
        if current.playMode != "NORMAL" { _ = try await player.av("SetPlayMode", [("NewPlayMode", "NORMAL")]) }
        _ = try await player.av("Seek", [("Unit", "TRACK_NR"), ("Target", String(track))])
        _ = try await player.av("Play", [("Speed", "1")])
        try await verify { $0.source == queueSource && $0.state == "PLAYING" &&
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

    func restore() async throws {
        try await reconcile(allowRestoredTrials: true)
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
        if afterMoves.playMode != original.playMode {
            _ = try await player.av("SetPlayMode", [("NewPlayMode", original.playMode)])
        }
        if !snapshot.hasSelectedQueue || snapshot.unpositionedQueue {
            if afterMoves.source != original.source {
                _ = try await player.av("SetAVTransportURI", [("CurrentURI", original.source), ("CurrentURIMetaData", original.sourceMetadata)])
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
            try await verify { state in
                state.source == original.source && (state.state == original.state || (quiet.contains(original.state) && quiet.contains(state.state)))
            }
            try await reconcile()
            recovery.restored = true
            try save()
            return
        }
        _ = try await player.av("Seek", [("Unit", "TRACK_NR"), ("Target", String(original.track))])
        if TransportState.seconds(original.elapsed) != 0 {
            _ = try await player.av("Seek", [("Unit", "REL_TIME"), ("Target", original.elapsed)])
        }
        let state = try await player.av("GetTransportInfo").value("CurrentTransportState")
        if state != original.state {
            switch original.state {
            case "PLAYING": _ = try await player.av("Play", [("Speed", "1")])
            case "PAUSED_PLAYBACK": _ = try await player.av("Pause")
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

    private func verify(_ matches: (TransportState) -> Bool) async throws {
        for attempt in 0..<16 {
            if matches(try await player.transport()) { return }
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
