import Foundation
import Observation
import SonosLAN

/// One phone owns at most one custom queue. Keep its receipt apart from both the saved stations and
/// the listening history. A receipt allows verification after launch, never an unconditional write.
@MainActor @Observable
final class StationPlayback {
    enum Action { case start, refill, resumeEnded }

    private struct Session: Codable {
        let id: UUID
        var station: CustomStation
        var queue: StationQueue
        var tracks: [StationTrack]
        /// Earlier segments of a station explicitly continued after its previous queue ended.
        var previous: [StationTrack]
        var filling = true
        var exhaustedAt: Int?
    }

    private enum Key {
        static let stations = "remote.customStations"
        static let session = "remote.stationSession"
        static let ratings = "remote.stationRatings"
    }

    private let defaults: UserDefaults
    let history: StationHistory
    private(set) var saved: [CustomStation]
    private var ratings: [UUID: [StationRating]]
    private var session: Session?
    private var currentIndex: Int?
    private var undo: (track: StationTrack, previous: StationFeedback?, change: StationFeedback?)?
    private(set) var ended: CustomStation?
    private(set) var progress: String?
    private(set) var busy = false
    private var operation = UUID()
    private var awaitingFirstSong = false
    @ObservationIgnored private var retryAfter = Date.distantPast
    @ObservationIgnored private var pendingSkip: Int?
    @ObservationIgnored private var skip: Task<Void, Never>?
    @ObservationIgnored private var advancing: Task<Void, Never>?
    @ObservationIgnored var now: () -> Date = { Date() }
    @ObservationIgnored var draw: @Sendable () -> Double = { Double.random(in: 0..<1) }
    @ObservationIgnored var resolve: @Sendable (AppleSongReference) async throws -> StationTrack = { try await StationCatalog.track(for: $0) }
    @ObservationIgnored var catalog: (CustomStation, [SavedItem], SongLists) -> any StationCatalogReading = {
        StationCatalog(seeds: $0.seeds, variety: $0.variety, saved: $1, lists: $2)
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        history = StationHistory(defaults)
        func read<T: Decodable>(_ key: String) -> T? {
            defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
        }
        let stations: [Readable<CustomStation>] = read(Key.stations) ?? []
        saved = stations.compactMap(\.value)
        ratings = read(Key.ratings) ?? [:]
        let restored: Session? = read(Key.session)
        if let restored, restored.tracks.map(\.id) == restored.queue.catalogIDs {
            session = restored
        }
    }

    private func store(_ value: some Encodable, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    func save(_ station: CustomStation) {
        guard !station.seeds.isEmpty, !station.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let i = saved.firstIndex(where: { $0.id == station.id }) { saved[i] = station } else { saved.append(station) }
        store(saved, Key.stations)
        if session?.station.id == station.id {
            session?.station = station
            session?.exhaustedAt = nil
            store(session, Key.session)
            if ended != nil { ended = station }
        }
    }

    func delete(_ station: CustomStation) {
        saved.removeAll { $0.id == station.id }
        store(saved, Key.stations)
        ratings[station.id] = nil
        store(ratings, Key.ratings)
    }

    /// A changed room choice or a different play request invalidates even an in-flight verification.
    func cancel(forgetQueue: Bool) {
        operation = UUID()
        skip?.cancel()
        advancing?.cancel()
        pendingSkip = nil
        finish()
        currentIndex = nil
        ended = nil
        undo = nil
        if forgetQueue {
            session = nil
            defaults.removeObject(forKey: Key.session)
        }
    }

    /// Ends a start or refill that found the rooms, source or queue changed. Until its first song is in, a start has not
    /// replaced the station before it, and the next reading tells whether that one still plays.
    func loseQueue() { cancel(forgetQueue: !awaitingFirstSong) }

    func begin(_ action: Action) {
        if action != .refill { cancel(forgetQueue: false) }
        operation = UUID()
        awaitingFirstSong = action != .refill
        busy = true
        progress = action == .refill ? "Finding more songs…" : "Finding songs…"
    }

    func finish() {
        awaitingFirstSong = false
        busy = false
        progress = nil
    }

    func owns(_ station: CustomStation) -> Bool { session?.station.id == station.id }

    var activeName: String? { currentIndex == nil ? nil : session?.station.name }
    private var current: StationTrack? {
        guard let session, let index = currentIndex, session.tracks.indices.contains(index) else { return nil }
        return session.tracks[index]
    }

    /// Feedback must refer to the track currently rendered by Remote, not a previous poll.
    func feedbackMatches(_ reading: NowPlaying?) -> Bool {
        guard let reading, let session, let index = currentIndex, current != nil,
              reading.state == "PLAYING" || reading.state == "PAUSED_PLAYBACK" else { return false }
        return reading.queueIndex == index + 1 && session.queue.matches(reading)
    }
    var feedback: StationFeedback? {
        guard let current, let session else { return nil }
        return feedback(for: current, in: session.station)
    }

    func feedback(for track: StationTrack, in station: CustomStation) -> StationFeedback? {
        ratings[station.id]?.first { $0.track.sameRecording(as: track) }?.feedback
    }

    private func set(_ feedback: StationFeedback?, for track: StationTrack) {
        guard let id = session?.station.id else { return }
        ratings[id]?.removeAll { $0.track.sameRecording(as: track) }
        if let feedback { ratings[id, default: []].append(StationRating(track: track, feedback: feedback)) }
        store(ratings, Key.ratings)
    }

    var undoTitle: String? {
        guard let undo else { return nil }
        let action = undo.change.map { $0 == .down ? "Thumbs Down" : "Thumbs Up" } ?? "Change"
        return "Undo \(action) for \(undo.track.title)"
    }

    func undoFeedback() {
        guard let undo else { return }
        skip?.cancel()
        advancing?.cancel()
        pendingSkip = nil
        set(undo.previous, for: undo.track)
        self.undo = nil
    }

    /// A down vote while the initial queue is growing waits for the next receipt. This serializes
    /// the position check and Next with the writes that change the queue revision.
    func rate(_ requested: StationFeedback, for reading: NowPlaying, on speaker: Speaker, refreshed: @escaping @MainActor () async -> Void) {
        guard feedbackMatches(reading), let current, let index = currentIndex, session?.queue.coordinator == speaker.id else { return }
        let change = feedback == requested ? nil : requested
        undo = (current, feedback, change)
        set(change, for: current)
        skip?.cancel()
        advancing?.cancel()
        pendingSkip = change == .down ? index : nil
        guard !busy, pendingSkip != nil else { return }
        skip = Task {
            await skipIfNeeded(on: speaker)
            if !Task.isCancelled { await refreshed() }
        }
    }

    private func skipIfNeeded(on speaker: Speaker) async {
        guard let index = pendingSkip, let session, !Task.isCancelled else { return }
        pendingSkip = nil
        let command = Task<Void, Never> {
            try? await speaker.skipStationTrack(in: session.queue, at: index + 1)
        }
        advancing = command
        await withTaskCancellationHandler {
            await command.value
        } onCancel: {
            command.cancel()
        }
    }

    func finishFeedback() async { await skip?.value }

    /// Record only an actual, service-checked speaker reading. A failed metadata lookup still leaves
    /// a catalog ID (or, for a library song, a conservative artist and title pair).
    private func observe(_ reading: NowPlaying, on speaker: Speaker, known: StationTrack? = nil, household: String? = nil, sessionID: UUID? = nil) async {
        guard reading.state == "PLAYING", let reference = reading.appleSong else { return }
        let home: String
        if let household { home = household } else {
            guard let found = try? await speaker.householdID() else { return }
            home = found
        }
        if known == nil {
            guard (try? await speaker.appleSong(trackURI: reading.track)) == reference else { return }
        }
        let date = now()
        guard !Task.isCancelled, history.isNew(reading, in: home, at: date, sessionID: sessionID) else { return }
        if let known {
            history.record(known, in: home, at: date)
        } else {
            let id: String
            switch reference {
            case .catalog(let value): id = value
            case .library: id = ""
            }
            let basic = StationTrack(id: id, title: reading.title, artist: reading.artist)
            history.record(basic, in: home, at: date)
            Task { [history, resolve] in
                if let track = try? await resolve(reference) {
                    history.enrich(basic, with: track, in: home, at: date)
                }
            }
        }
    }

    /// Return a station to refill only after re-reading the queue, including after relaunch.
    /// Network failures retain the receipt. A conclusive mismatch retires it.
    func reconcile(_ reading: NowPlaying, on speaker: Speaker, rooms: Set<String>, allowRefill: Bool) async -> CustomStation? {
        // The start itself observes the previous source. Wait for the new receipt before recording
        // the first station play, so a poll during the Play reply cannot count that song twice.
        guard !awaitingFirstSong else { return nil }
        guard let active = session else {
            await observe(reading, on: speaker)
            return nil
        }
        guard active.queue.coordinator == speaker.id, active.queue.rooms == rooms else {
            if !busy { cancel(forgetQueue: true) }
            return nil
        }
        // The track shown by the caller may have advanced while full queue verification is pending.
        if !feedbackMatches(reading) { currentIndex = nil }
        let token = operation
        let checked: NowPlaying
        if busy {
            // The revision changes with every addition. Use this observation only to identify the
            // playing song. A down vote still checks the full receipt before sending Next.
            checked = reading
        } else {
            do {
                checked = try await speaker.verifyStationQueue(active.queue)
            } catch {
                guard !Task.isCancelled, operation == token else { return nil }
                currentIndex = nil
                ended = nil
                if error is CancellationError {
                    cancel(forgetQueue: true)
                    await observe(reading, on: speaker)
                }
                return nil
            }
        }
        guard !Task.isCancelled, operation == token, session?.id == active.id else { return nil }
        currentIndex = nil
        ended = checked.state == "STOPPED" && !busy ? active.station : nil
        guard checked.state == "PLAYING" || checked.state == "PAUSED_PLAYBACK",
              let number = checked.queueIndex, active.tracks.indices.contains(number - 1),
              active.queue.matches(checked) else { return nil }
        let index = number - 1
        if reading.appleSong == checked.appleSong && reading.queueIndex == number { currentIndex = index }
        await observe(checked, on: speaker, known: active.tracks[index], household: active.queue.householdID, sessionID: active.id)
        guard allowRefill, !busy, operation == token, checked.state == "PLAYING", !Task.isCancelled,
              now() >= retryAfter, active.exhaustedAt != index,
              active.filling || active.tracks.count - number < 10 else { return nil }
        return session?.station
    }
}

extension StationPlayback {
    /// A fresh queue is conditional even while the catalog is being read. An extension must match
    /// the previously accepted queue. Never use a fresh snapshot to retry an extension.
    func load(_ station: CustomStation, on speaker: Speaker, rooms: Set<String>, action: Action,
              savedMusic: [SavedItem], lists: SongLists, firstReady: @escaping @MainActor @Sendable () -> Void) async throws -> String? {
        let snapshot: StationSnapshot?
        let home: String
        let id: UUID
        var position = StationPosition()
        let previous: [StationTrack]
        var omitted: [StationTrack] = []
        var avoidOpening: StationTrack?
        if action == .refill {
            guard let session, session.queue.rooms == rooms, session.station.id == station.id else { throw CancellationError() }
            let playing = try await speaker.verifyStationQueue(session.queue)
            guard playing.state == "PLAYING", let number = playing.queueIndex else { return nil }
            previous = session.previous
            snapshot = nil
            home = session.queue.householdID
            id = session.id
            position = StationPosition(tracks: session.tracks, index: number - 1, elapsed: playing.elapsed ?? 0)
        } else {
            let original = try await speaker.stationSnapshot(expectedRooms: rooms)
            if action == .resumeEnded {
                guard let session, session.station.id == station.id, original.playing.state == "STOPPED",
                      try await speaker.verifyStationQueue(session.queue).state == "STOPPED" else { throw CancellationError() }
                previous = session.previous + session.tracks
            } else {
                previous = []
            }
            snapshot = original
            home = original.householdID
            id = UUID()
        }
        /// The station neither opens with the song heard before it nor repeats one that still plays.
        func leaveOut(_ playing: NowPlaying) async {
            await observe(playing, on: speaker, household: home)
            guard let song = playing.appleSong else { return }
            let track: StationTrack
            switch song {
            case .catalog(let value): track = StationTrack(id: value, title: playing.title, artist: playing.artist)
            case .library: track = (try? await resolve(song)) ?? StationTrack(id: "", title: playing.title, artist: playing.artist)
            }
            avoidOpening = track
            if playing.isPlaying { omitted.append(track) }
        }
        var before = snapshot?.playing
        if let before { await leaveOut(before) }
        try Task.checkCancellation()
        retryAfter = now().addingTimeInterval(60)
        history.prune(at: now())
        let source = catalog(station, savedMusic, lists)
        let initial = position.tracks.count
        let goal = position.index + 50
        let token = operation
        let alreadyShort = session?.id == id && session?.exhaustedAt != nil
        var refused = 0
        var consecutiveRefusals = 0
        var interrupted: Error?
        var retryPool: StationPool?
        while position.tracks.count < goal {
            try Task.checkCancellation()
            let pool: StationPool
            do {
                if let retry = retryPool {
                    pool = retry
                    retryPool = nil
                } else {
                    guard let more = try await source.next() else { break }
                    pool = more
                }
            } catch {
                try Task.checkCancellation()
                if position.tracks.isEmpty { throw error }
                interrupted = error
                break
            }
            try Task.checkCancellation()
            if !position.tracks.isEmpty {
                guard let session, session.id == id else { throw CancellationError() }
                let current = try await speaker.verifyStationQueue(session.queue)
                if current.state == "STOPPED" { throw StationEnded() }
                if let number = current.queueIndex, position.tracks.indices.contains(number - 1) {
                    position.index = number - 1
                    position.elapsed = current.elapsed ?? 0
                }
            } else if let earlier = before {
                // Finding songs takes a while, in which the song before the station may have ended and another begun.
                let current = try await speaker.nowPlaying()
                if current.track != earlier.track {
                    before = current
                    await leaveOut(current)
                }
            }
            let planner = StationPlanner(station: station, now: now(), plays: history.plays(in: home),
                                         openings: history.openings(in: home), ratings: ratings[station.id] ?? [],
                                         position: position, excluding: previous + omitted, avoidOpening: avoidOpening)
            let batch = await planner.plan(pool, count: goal - position.tracks.count, draw: draw)
            try Task.checkCancellation()
            guard !batch.isEmpty else { continue }
            // Before repeating an artist, replan against actual additions. A refused song can
            // shorten the projected interval between that artist's two songs.
            var distinct: [StationTrack] = []
            for track in batch {
                guard !distinct.contains(where: { $0.sameArtist(as: track) }) else { break }
                distinct.append(track)
            }
            let tracks = distinct.map { ApplePlaylistTrack(identifiers: [$0.id], title: $0.title) }
            let progress: Speaker.StationProgress = { [weak self] queue in
                await self?.accepted(queue, from: batch, id: id, station: station, token: token, start: initial,
                                     goal: goal, previous: previous, speaker: speaker, firstReady: firstReady)
            }
            let result: PlaylistResult
            if let snapshot, position.tracks.isEmpty {
                result = try await speaker.playStationTracks(tracks, replacing: snapshot, progress: progress)
            } else {
                guard let session, session.id == id else { throw CancellationError() }
                result = try await speaker.appendStationTracks(tracks, to: session.queue, progress: progress)
            }
            try Task.checkCancellation()
            guard operation == token else { throw CancellationError() }
            if result.added > 0 || !position.tracks.isEmpty {
                guard let session, session.id == id else { throw CancellationError() }
                position.tracks = session.tracks
            }
            refused += result.skipped.count
            let acceptedIDs = Set(position.tracks.map(\.id))
            omitted += distinct.filter { !acceptedIDs.contains($0.id) }
            // A short batch may be entirely refused. Try its unused candidates and later expansions
            // without repeatedly submitting the same tracks or masking an extended service failure.
            consecutiveRefusals = result.added == 0 ? consecutiveRefusals + result.skipped.count : 0
            if consecutiveRefusals >= (position.tracks.isEmpty ? 5 : 20) {
                throw SonosError("Sonos stopped accepting the station’s songs. Check that Apple Music plays in the Sonos app.")
            }
            if distinct.count < batch.count || !result.skipped.isEmpty { retryPool = pool }
        }
        try Task.checkCancellation()
        guard operation == token else { throw CancellationError() }
        let available = position.tracks.count - position.index
        let short = position.tracks.count < goal
        if session?.id == id {
            session?.filling = interrupted != nil
            // An interruption says nothing about how much music there is, or whether the listener was told.
            if interrupted == nil { session?.exhaustedAt = short ? position.index : nil }
            store(session, Key.session)
            await skipIfNeeded(on: speaker)
        }
        if interrupted == nil { retryAfter = .distantPast }
        let isNewlyShort = short && !alreadyShort && interrupted == nil
        // A refill adds to music that plays, and is tried again by itself. Only that the music runs out is news, and once.
        if action == .refill, !isNewlyShort { return nil }
        if available == 0 && refused > 0 { return "Sonos declined the station’s available songs. Try another seed or check Apple Music in the Sonos app." }
        if available == 0 { return "No songs fit these seeds and repeat settings. Try adding a seed or editing the station settings." }
        if let interrupted { return "Sonos has \(available) songs ready. Apple Music could not find more. \(interrupted.localizedDescription)" }
        if refused > 0, action != .refill {
            return "Sonos has \(available) songs ready. It declined \(refused) \(refused == 1 ? "other song" : "other songs")."
        }
        if isNewlyShort {
            return "Only \(available) \(available == 1 ? "song fits" : "songs fit") the available music and these repeat settings. Try adding a seed for more choice."
        }
        return nil
    }

    private func accepted(_ queue: StationQueue, from batch: [StationTrack], id: UUID, station: CustomStation,
                          token: UUID, start: Int, goal: Int, previous: [StationTrack], speaker: Speaker, firstReady: @MainActor () -> Void) async {
        guard operation == token, let track = batch.first(where: { $0.id == queue.catalogIDs.last }) else { return }
        if queue.catalogIDs.count == 1 {
            session = Session(id: id, station: saved.first { $0.id == station.id } ?? station, queue: queue, tracks: [], previous: previous)
            awaitingFirstSong = false
            currentIndex = nil
        }
        guard session?.id == id else { return }
        session?.tracks.append(track)
        session?.queue = queue
        session?.filling = true
        store(session, Key.session)
        if queue.catalogIDs.count <= 3 { history.opened(track, in: queue.householdID, at: now()) }
        let added = queue.catalogIDs.count - start
        progress = "\(added) of \(goal - start) queued"
        if added == 1 { firstReady() }
        await skipIfNeeded(on: speaker)
    }
}

private extension StationPlanner {
    /// Keep scoring large catalog pages off the main actor, in the caller's cancellable task.
    func plan(_ pool: StationPool, count: Int, draw: @Sendable () -> Double) async -> [StationTrack] {
        mix(from: pool, count: count, draw: draw)
    }
}
