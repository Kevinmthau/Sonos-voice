import XCTest
@testable import SonosLAN
@testable import SonosVoiceRemote

private actor FixtureCatalog: StationCatalogReading {
    var pools: [StationPool]
    var requested = false
    var suspended: Bool

    init(_ pools: [StationPool], suspended: Bool = false) {
        self.pools = pools
        self.suspended = suspended
    }

    func next() async throws -> StationPool? {
        requested = true
        while suspended { try await Task.sleep(for: .milliseconds(5)) }
        return pools.isEmpty ? nil : pools.removeFirst()
    }

    func resume() { suspended = false }
}

@MainActor
final class CustomStationTests: XCTestCase {
    private let home = FixtureHousehold([["Kitchen"], ["Office"]])
    private var kitchen: FixturePlayer { home["Kitchen"] }
    private let suite = "CustomStationTests." + UUID().uuidString
    private lazy var defaults = UserDefaults(suiteName: suite)!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private let station = CustomStation(name: "Late night", seeds: [StationSeed(kind: .song, catalogID: "1", title: "Seed")])

    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    private nonisolated static func song(_ number: Int) -> StationTrack {
        StationTrack(id: String(number), title: "Song \(number)", artist: "Artist \(number)", artistID: "A\(number)",
                     isrc: "ISRC\(number)", duration: 240, genres: ["Jazz"], playlists: ["Jazz favorites"])
    }

    private func pool(_ numbers: ClosedRange<Int>) -> StationPool {
        StationPool(seeds: [Self.song(1)], candidates: numbers.map(Self.song))
    }

    private func remote(_ songs: ClosedRange<Int> = 1...120) async -> Remote {
        let session = home.session(), address = kitchen.location
        let remote = Remote(defaults: defaults, session: session) { _ in
            [try await Speaker.connect(address, session: session).groups()]
        }
        let catalog = pool(songs)
        remote.stations.catalog = { _, _, _ in FixtureCatalog([catalog]) }
        remote.stations.resolve = { reference in
            if case .catalog(let id) = reference, let number = Int(id) { return Self.song(number) }
            return Self.song(1)
        }
        remote.stations.draw = { 0 }
        remote.stations.now = { [weak self] in self?.clock ?? .distantPast }
        await remote.refresh()
        if remote.selection.isEmpty {
            remote.toggle(remote.rooms.first { $0.id == kitchen.id }!)
            await remote.settle()
        }
        return remote
    }

    private func start(_ remote: Remote) async {
        remote.playCustomStation(station)
        await remote.finishStarting()
    }

    private var plays: [StationPlay] { StationHistory(defaults).plays(in: home.householdID) }

    func testFreshOpeningsAndCrossStationHistoryAfterLaunch() async throws {
        let remote = await remote()
        remote.saveCustomStation(station)
        await start(remote)
        XCTAssertNil(remote.notice)
        let original = kitchen.queue
        XCTAssertEqual(original.count, 50)
        let first = try XCTUnwrap(original.first)
        XCTAssertNotEqual(first, "1")
        await remote.refresh()
        await remote.refresh()
        XCTAssertEqual(plays.map(\.track.id), [first])
        clock.addTimeInterval(86400)
        await start(remote)
        let second = try XCTUnwrap(kitchen.queue.first)
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(kitchen.queue.contains(first))
        XCTAssertTrue(kitchen.queue.contains(original[10]))
        let reopened = await self.remote()
        XCTAssertEqual(reopened.customStations, [station])
        var other = station
        other.id = UUID()
        other.name = "Afternoon"
        reopened.playCustomStation(other)
        await reopened.finishStarting()
        XCTAssertEqual(kitchen.queue.count, 50)
        XCTAssertFalse(kitchen.queue.contains(first))
        XCTAssertFalse(kitchen.queue.contains(second))
        XCTAssertEqual(plays.count, 3)
        XCTAssertEqual(Set(kitchen.queue).count, 50)
        reopened.clearStationHistory()
        XCTAssertTrue(plays.isEmpty)
        XCTAssertTrue(StationHistory(defaults).openings(in: home.householdID).isEmpty)
        XCTAssertEqual(reopened.customStations, [station])
    }

    func testMissedOpeningIsDownrankedButNeverCountedAsHeard() async {
        let remote = await remote(1...12)
        kitchen.afterAction = { player, action in
            if action == "Play" { player.state = "PAUSED_PLAYBACK" }
        }
        await start(remote)
        let first = kitchen.queue.first
        XCTAssertNotNil(first)
        XCTAssertTrue(plays.isEmpty)
        let reopened = await self.remote(1...12)
        await start(reopened)
        XCTAssertNotEqual(kitchen.queue.first, first)
        XCTAssertTrue(kitchen.queue.contains(first ?? ""))
        XCTAssertTrue(plays.isEmpty)
    }

    func testOutsidePlaybackUsesOnlyObservedAppleSongsInOneHousehold() async throws {
        let remote = await remote()
        kitchen.queue = ["8", "9", "10"]
        kitchen.source = kitchen.queueURI
        kitchen.track = 2
        for state in ["STOPPED", "PAUSED_PLAYBACK", "TRANSITIONING"] {
            kitchen.state = state
            await remote.refresh()
        }
        XCTAssertTrue(plays.isEmpty)
        kitchen.state = "PLAYING"
        kitchen.streamTrack = "x-sonos-http:song%3a5.mp4?sid=9"
        await remote.refresh()
        XCTAssertTrue(plays.isEmpty)
        kitchen.streamTrack = nil
        await remote.refresh()
        await remote.refresh()
        XCTAssertEqual(plays.map(\.track.id), ["9"])
        let current = await remote.customStationOfCurrentSong()
        XCTAssertEqual(current?.seeds.first?.catalogID, "9")
        let reopened = await self.remote()
        XCTAssertEqual(plays.count, 1)
        reopened.playCustomStation(try XCTUnwrap(current))
        await reopened.finishStarting()
        XCTAssertFalse(kitchen.queue.contains("9"))
        XCTAssertTrue(kitchen.queue.contains("8"))
        XCTAssertTrue(kitchen.queue.contains("10"))
        XCTAssertTrue(StationHistory(defaults).plays(in: "another").isEmpty)
        clock.addTimeInterval(90 * 86400)
        reopened.stations.history.prune(at: clock)
        XCTAssertTrue(plays.isEmpty)
    }

    func testShortMixExpandsFirstAndEmptyMixPreservesPlayingSourceAndQueue() async {
        let remote = await remote()
        let catalog = FixtureCatalog([pool(1...1), pool(1...5)])
        remote.stations.catalog = { _, _, _ in catalog }
        await start(remote)
        XCTAssertEqual(kitchen.queue, ["2", "3", "4", "5"])
        XCTAssertTrue(remote.notice?.contains("4 songs") == true)
        let log = kitchen.log
        let empty = FixtureCatalog([pool(1...1)])
        remote.stations.catalog = { _, _, _ in empty }
        await start(remote)
        XCTAssertTrue(remote.notice?.contains("No songs") == true)
        XCTAssertEqual(remote.stationToEdit, station)
        XCTAssertEqual(kitchen.log, log)
        XCTAssertEqual(kitchen.state, "PLAYING")
        XCTAssertEqual(kitchen.queue, ["2", "3", "4", "5"])
    }

    func testFeedbackIsLocalAndUndoSurvivesSkip() async throws {
        let remote = await remote()
        remote.saveCustomStation(station)
        await start(remote)
        await remote.refresh()
        let song = Self.song(try XCTUnwrap(Int(kitchen.queue.first ?? "")))
        remote.giveFeedback(.up)
        XCTAssertEqual(remote.currentFeedback, .up)
        remote.giveFeedback(.down)
        await remote.stations.finishFeedback()
        XCTAssertEqual(kitchen.log.filter { $0 == "Next" }.count, 1)
        XCTAssertEqual(kitchen.track, 2)
        XCTAssertNil(remote.currentFeedback)
        var other = station
        other.id = UUID()
        let stored = StationPlayback(defaults: defaults)
        XCTAssertEqual(stored.feedback(for: song, in: station), .down)
        XCTAssertNil(stored.feedback(for: song, in: other))
        remote.undoFeedback()
        XCTAssertEqual(remote.stations.feedback(for: song, in: station), .up)
        XCTAssertFalse(remote.canUndoFeedback)
        kitchen.track = 3
        remote.giveFeedback(.down)
        await remote.stations.finishFeedback()
        XCTAssertEqual(kitchen.log.filter { $0 == "Next" }.count, 1)
    }

    func testReturnRefillsVerifiedQueueWithoutInferringSkippedTracksOrRestarting() async {
        let remote = await remote()
        await start(remote)
        let original = kitchen.queue
        remote.deactivate()
        kitchen.track = 42
        let reopened = await self.remote()
        await reopened.finishStarting()
        XCTAssertEqual(kitchen.queue.count, 91)
        XCTAssertEqual(Array(kitchen.queue.prefix(50)), original)
        XCTAssertEqual(Set(kitchen.queue).count, 91)
        XCTAssertEqual(kitchen.log.filter { $0 == "Play" }.count, 1)
        XCTAssertEqual(kitchen.track, 42)
        XCTAssertEqual(plays.map(\.track.id), [original[0], original[41]])
        kitchen.state = "STOPPED"
        kitchen.track = 0
        let log = kitchen.log
        await reopened.refresh()
        XCTAssertEqual(reopened.endedStation, station)
        XCTAssertEqual(kitchen.log, log)
    }

    func testAStationPutsAwayTheRoomsNotCheckedWhenItStartsButNotWhenItAddsSongs() async {
        let remote = await remote()
        remote.showsAllRooms = true
        await start(remote)
        XCTAssertFalse(remote.showsAllRooms)
        remote.showsAllRooms = true
        kitchen.track = 42
        await remote.refresh()
        await remote.finishStarting()
        XCTAssertEqual(kitchen.queue.count, 91)
        XCTAssertTrue(remote.showsAllRooms)
    }

    func testTransientDisconnectThenExternalEditRetiresSession() async {
        let remote = await remote()
        await start(remote)
        kitchen.track = 45
        let original = kitchen.queue
        kitchen.losesRequests["Browse"] = 1
        await remote.refresh()
        await remote.finishStarting()
        XCTAssertEqual(kitchen.queue, original)
        await remote.refresh()
        await remote.finishStarting()
        XCTAssertEqual(kitchen.queue.count, 94)
        kitchen.queue = ["900", "901"]
        kitchen.track = 1
        let log = kitchen.log
        await remote.refresh()
        await remote.finishStarting()
        remote.giveFeedback(.down)
        await remote.stations.finishFeedback()
        XCTAssertFalse(remote.feedbackAvailable)
        XCTAssertEqual(kitchen.log, log)
        XCTAssertEqual(kitchen.queue, ["900", "901"])
    }

    func testRoomChangeDuringPlanningAndAppendCancelsOldWork() async {
        let remote = await remote()
        let waiting = FixtureCatalog([pool(1...100)], suspended: true)
        remote.stations.catalog = { _, _, _ in waiting }
        remote.playCustomStation(station)
        for _ in 0..<200 {
            if await waiting.requested { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let office = remote.rooms.first { $0.id == home["Office"].id }!
        remote.toggle(office)
        remote.toggle(office)
        await waiting.resume()
        await remote.settle()
        XCTAssertTrue(home.players.allSatisfy { !$0.log.contains("Play") && $0.queue.isEmpty })
        let choices = pool(1...120)
        remote.stations.catalog = { _, _, _ in FixtureCatalog([choices]) }
        await start(remote)
        kitchen.track = 45
        kitchen.delays["AddMultipleURIsToQueue"] = 0.025
        await remote.refresh()
        for _ in 0..<200 where kitchen.update({ $0.queue.count }) == 50 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let partial = kitchen.update { $0.queue.count }
        XCTAssertGreaterThan(partial, 50)
        XCTAssertNotNil(remote.customProgress)
        remote.toggle(office)
        remote.toggle(office)
        await remote.settle()
        try? await Task.sleep(for: .milliseconds(75))
        XCTAssertLessThanOrEqual(kitchen.queue.count, partial + 1) // a request already in the speaker can finish
        XCTAssertTrue(home["Office"].queue.isEmpty)
        XCTAssertFalse(home["Office"].log.contains("Play"))
        XCTAssertNil(remote.starting)
    }

    func testEditsAndDeletionLeavePlaybackPresetsAndOtherRecentPlaysAlone() async {
        let remote = await remote()
        let native = SavedItem(id: "ra.11", kind: .station, appleIDs: ["ra.11"], title: "Native", subtitle: "Station", artwork: nil)
        remote.play(native)
        await remote.finishStarting()
        remote.savePreset(named: "Breakfast", keepingVolumes: true)
        let presets = defaults.data(forKey: "remote.presets")
        remote.saveCustomStation(station)
        await start(remote)
        XCTAssertEqual(remote.recentPlays, [.station(station), .music(native)])
        let log = kitchen.log
        var edited = station
        edited.artistMinutes = 60
        edited.discovery = 1
        edited.name = "Different"
        remote.saveCustomStation(edited)
        let reopened = await self.remote()
        XCTAssertEqual(reopened.customStations, [edited])
        XCTAssertEqual(reopened.recentPlays, [.station(edited), .music(native)])
        XCTAssertEqual(reopened.presets, remote.presets)
        reopened.deleteCustomStation(edited)
        XCTAssertTrue(reopened.customStations.isEmpty)
        XCTAssertEqual(kitchen.log, log)
        XCTAssertEqual(reopened.recentPlays, [.music(native)])
        XCTAssertEqual(defaults.data(forKey: "remote.presets"), presets)
    }
}

extension CustomStationTests {
    func testContinueChecksStoppedQueueAndExcludesPreviousSegment() async {
        let remote = await remote()
        await start(remote)
        let original = kitchen.queue
        kitchen.state = "STOPPED"
        kitchen.track = 0
        await remote.refresh()
        XCTAssertNotNil(remote.endedStation)
        remote.continueCustomStation()
        await remote.finishStarting()
        XCTAssertEqual(kitchen.queue.count, 50)
        XCTAssertTrue(Set(kitchen.queue).isDisjoint(with: original))
        XCTAssertEqual(kitchen.log.filter { $0 == "Play" }.count, 2)
        kitchen.state = "STOPPED"
        await remote.refresh()
        let log = kitchen.log
        kitchen.queue = ["999"]
        kitchen.track = 1
        remote.continueCustomStation()
        await remote.finishStarting()
        XCTAssertEqual(kitchen.queue, ["999"])
        XCTAssertEqual(kitchen.log, log)
    }

    func testNewerPlaySupersedesSuspendedStationAndAuthorizationFailurePreservesMusic() async {
        struct Denied: StationCatalogReading {
            func next() async throws -> StationPool? { throw SonosError("Allow Apple Music access.") }
        }
        let remote = await remote()
        let waiting = FixtureCatalog([pool(1...100)], suspended: true)
        remote.stations.catalog = { _, _, _ in waiting }
        remote.playCustomStation(station)
        for _ in 0..<200 {
            if await waiting.requested { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let requested = await waiting.requested
        XCTAssertTrue(requested)
        remote.play(SavedItem(id: "91", kind: .song, appleIDs: ["91"], title: "Mine", subtitle: "", artwork: nil))
        await waiting.resume()
        await remote.finishStarting()
        XCTAssertEqual(kitchen.queue, ["91"])
        let log = kitchen.log
        remote.stations.catalog = { _, _, _ in Denied() }
        await start(remote)
        XCTAssertEqual(remote.notice, "Allow Apple Music access.")
        XCTAssertEqual(kitchen.log, log)
        XCTAssertEqual(kitchen.queue, ["91"])
    }

    func testRefusedTrackIsReplacedFromCurrentPoolAndDoesNotCountTowardSpacing() async {
        let remote = await remote()
        var songs = pool(2...10)
        songs.candidates[8].artist = songs.candidates[0].artist
        songs.candidates[8].artistID = songs.candidates[0].artistID
        let available = songs
        remote.stations.catalog = { _, _, _ in FixtureCatalog([available]) }
        home.refusedSongs = ["5"]
        var short = station
        short.artistMinutes = 30
        await Speaker.$songRetryDelay.withValue(0) {
            remote.playCustomStation(short)
            await remote.finishStarting()
        }
        XCTAssertEqual(kitchen.queue, ["2", "3", "4", "6", "7", "8", "9"])
        XCTAssertTrue(remote.notice?.contains("declined 1") == true)
        XCTAssertFalse(kitchen.queue.contains("10"), "Only 28 minutes remain before the same artist would repeat.")
    }
}

extension CustomStationTests {
    func testPartialLoadResumesFromLastAcceptedSongAfterRelaunch() async {
        let remote = await remote()
        // Disconnect after the fifteenth acknowledged write. This is above the ordinary refill threshold.
        kitchen.afterAction = { player, action in
            if action == "AddMultipleURIsToQueue", player.queue.count == 15 {
                player.afterAction = nil
                player.faulting.insert("GetTransportSettings")
            }
        }
        await start(remote)
        XCTAssertEqual(kitchen.queue.count, 15)
        let partial = kitchen.queue
        XCTAssertNotNil(remote.notice)
        kitchen.faulting = []
        let reopened = await self.remote()
        await reopened.finishStarting()
        XCTAssertEqual(kitchen.queue.count, 50)
        XCTAssertEqual(Array(kitchen.queue.prefix(partial.count)), partial)
        XCTAssertEqual(Set(kitchen.queue).count, 50)
        XCTAssertEqual(kitchen.log.filter { $0 == "Play" }.count, 1)
        XCTAssertEqual(plays.count, 1)
    }

    func testLibrarySeedResolvesBeforePlaybackAndExcludedReleaseCannotRestart() async throws {
        let remote = await remote()
        kitchen.queue = ["i.local"]
        kitchen.source = kitchen.queueURI
        kitchen.track = 1
        kitchen.state = "PLAYING"
        remote.stations.resolve = { _ in Self.song(70) }
        await remote.refresh()
        let draft = await remote.customStationOfCurrentSong()
        XCTAssertEqual(draft?.seeds.first?.catalogID, "70")
        var choices = pool(2...100)
        choices.seeds = [Self.song(70)]
        choices.candidates[0].isrc = "ISRC70"
        let available = choices
        remote.stations.catalog = { _, _, _ in FixtureCatalog([available]) }
        remote.playCustomStation(try XCTUnwrap(draft))
        await remote.finishStarting()
        XCTAssertFalse(kitchen.queue.contains("2"))
        XCTAssertFalse(kitchen.queue.contains("70"))
        XCTAssertEqual(kitchen.queue.count, 50)
        XCTAssertFalse(kitchen.log.contains("SetAVTransportURI"))
    }
}


extension CustomStationTests {
    func testFeedbackCannotRatePreviousTrackWhileQueueVerificationIsPending() async throws {
        let remote = await remote()
        await start(remote)
        await remote.refresh()
        let displayed = try XCTUnwrap(remote.nowPlaying)
        let first = Self.song(try XCTUnwrap(Int(kitchen.queue[0])))
        let next = Self.song(try XCTUnwrap(Int(kitchen.queue[1])))
        XCTAssertTrue(remote.feedbackAvailable)

        kitchen.track = 2
        kitchen.delays["Browse"] = 0.5
        let refresh = Task { await remote.refresh() }
        for _ in 0..<200 where remote.nowPlaying?.queueIndex != 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(remote.nowPlaying?.queueIndex, 2)
        XCTAssertFalse(remote.feedbackAvailable)
        // Both a stale UI action and one against the newly displayed, unverified track are refused.
        remote.giveFeedback(.down, for: displayed)
        remote.giveFeedback(.down)
        XCTAssertNil(remote.stations.feedback(for: first, in: station))
        XCTAssertNil(remote.stations.feedback(for: next, in: station))
        await refresh.value
        kitchen.delays["Browse"] = nil
        XCTAssertTrue(remote.feedbackAvailable)
        remote.giveFeedback(.up)
        XCTAssertNil(remote.stations.feedback(for: first, in: station))
        XCTAssertEqual(remote.stations.feedback(for: next, in: station), .up)
        XCTAssertFalse(kitchen.log.contains("Next"))
    }

    func testOneRefusedFirstBatchContinuesCatalogExpansion() async throws {
        let remote = await remote()
        let catalog = FixtureCatalog([pool(2...2), pool(2...51)])
        remote.stations.catalog = { _, _, _ in catalog }
        home.refusedSongs = ["2"]
        await Speaker.$songRetryDelay.withValue(0) {
            await start(remote)
        }
        XCTAssertEqual(kitchen.queue, (3...51).map(String.init))
        XCTAssertEqual(kitchen.log.filter { $0 == "Play" }.count, 1)
        XCTAssertTrue(remote.notice?.contains("declined 1") == true)
    }

    func testRefillContinuesAfterEntireSmallBatchIsRefused() async throws {
        let remote = await remote()
        await start(remote)
        let original = kitchen.queue
        kitchen.track = 45
        let catalog = FixtureCatalog([pool(52...52), pool(52...100)])
        remote.stations.catalog = { _, _, _ in catalog }
        home.refusedSongs = ["52"]
        await Speaker.$songRetryDelay.withValue(0) {
            await remote.refresh()
            await remote.finishStarting()
        }
        XCTAssertEqual(Array(kitchen.queue.prefix(50)), original)
        XCTAssertEqual(kitchen.queue.count, 94)
        XCTAssertFalse(kitchen.queue.contains("52"))
        XCTAssertEqual(kitchen.track, 45)
        XCTAssertEqual(kitchen.log.filter { $0 == "Play" }.count, 1)
    }

    func testNewVerifiedSessionAfterRelaunchRestartsRepeatWindow() async throws {
        let remote = await remote()
        await start(remote)
        let first = try XCTUnwrap(kitchen.queue.first)
        XCTAssertEqual(plays.map(\.track.id), [first])

        // No further Apple Music plays were observed while the phone was away.
        clock.addTimeInterval(31 * 86400)
        kitchen.state = "STOPPED"
        kitchen.source = "x-sonos-htastream:tv"
        kitchen.track = 0
        let reopened = await self.remote()
        await start(reopened)
        XCTAssertEqual(kitchen.queue.first, first)
        await reopened.refresh()
        XCTAssertEqual(plays.map(\.track.id), [first, first])
        XCTAssertEqual(plays.last?.date, clock)

        // Reopening the same receipt still does not count one continuous play twice.
        let again = await self.remote()
        await again.refresh()
        XCTAssertEqual(plays.map(\.track.id), [first, first])
    }
}

extension CustomStationTests {
    private struct Unavailable: StationCatalogReading {
        func next() async throws -> StationPool? { throw SonosError("Too many requests.") }
    }

    /// Starts a station whose songs are still being looked for when this returns.
    private func startLooking(_ remote: Remote, for station: CustomStation, among songs: ClosedRange<Int>) async -> FixtureCatalog {
        let catalog = FixtureCatalog([pool(songs)], suspended: true)
        remote.stations.catalog = { _, _, _ in catalog }
        remote.playCustomStation(station)
        for _ in 0..<200 {
            if await catalog.requested { return catalog }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("The station never looked for songs")
        return catalog
    }

    /// Reads the speakers a minute later, when a refill that failed may be tried again. Returns what the listener is told.
    private func aMinuteLater(_ remote: Remote) async -> String? {
        clock.addTimeInterval(61)
        remote.notice = nil
        await remote.refresh()
        await remote.finishStarting()
        return remote.notice
    }

    func testARefillThatFailsIsTriedAgainWithoutAlerts() async {
        let remote = await remote()
        await start(remote)
        kitchen.track = 45
        remote.stations.catalog = { _, _, _ in Unavailable() }
        for _ in 0..<3 {
            let notice = await aMinuteLater(remote)
            XCTAssertNil(notice)
            XCTAssertNil(remote.stationToEdit)
        }
        XCTAssertEqual(kitchen.queue.count, 50)

        // The speaker can be what fails, too.
        let songs = pool(1...120)
        remote.stations.catalog = { _, _, _ in FixtureCatalog([songs]) }
        kitchen.faulting = ["MusicServices", "ListAvailableServices"]
        let notice = await aMinuteLater(remote)
        XCTAssertNil(notice)
        XCTAssertEqual(kitchen.queue.count, 50)

        kitchen.faulting = []
        home.refusedSongs = ["60"]
        let refused = await Speaker.$songRetryDelay.withValue(0) { await aMinuteLater(remote) }
        XCTAssertNil(refused, "One refused song is no news when others were added in its place.")
        XCTAssertEqual(kitchen.queue.count, 94)
        XCTAssertEqual(remote.activeStationName, station.name)
    }

    func testAStartThatIsInterruptedSaysSoOnce() async {
        struct Interrupted: StationCatalogReading {
            let first: FixtureCatalog
            func next() async throws -> StationPool? {
                guard let pool = try await first.next() else { throw SonosError("Too many requests.") }
                return pool
            }
        }
        let remote = await remote()
        let few = FixtureCatalog([pool(2...12)])
        remote.stations.catalog = { _, _, _ in Interrupted(first: few) }
        await start(remote)
        XCTAssertEqual(kitchen.queue.count, 11)
        XCTAssertTrue(remote.notice?.contains("Too many requests.") == true)
        remote.stations.catalog = { _, _, _ in Unavailable() }
        for _ in 0..<2 {
            let notice = await aMinuteLater(remote)
            XCTAssertNil(notice)
        }
    }

    func testThatTheMusicRunsOutIsSaidOnceThoughARefillIsInterruptedLater() async {
        let remote = await remote()
        await start(remote)
        let nothingNew = pool(1...51)
        kitchen.track = 45
        remote.stations.catalog = { _, _, _ in FixtureCatalog([nothingNew]) }
        let first = await aMinuteLater(remote)
        XCTAssertTrue(first?.hasPrefix("Only 6 songs fit") == true)
        for track in 46...49 {
            kitchen.track = track
            let isDown = track.isMultiple(of: 2)
            let catalog: any StationCatalogReading = isDown ? Unavailable() : FixtureCatalog([nothingNew])
            remote.stations.catalog = { _, _, _ in catalog }
            let notice = await aMinuteLater(remote)
            XCTAssertNil(notice, "Song \(track)")
        }
    }

    func testAStationStartsThoughTheSongBeforeItEndsMeanwhile() async {
        let remote = await remote()
        kitchen.queue = ["900", "2", "901"]
        kitchen.source = kitchen.queueURI
        kitchen.track = 1
        kitchen.state = "PLAYING"
        await remote.refresh()
        let catalog = await startLooking(remote, for: station, among: 2...20)
        kitchen.update { $0.track = 2 }
        await catalog.resume()
        await remote.finishStarting()
        XCTAssertEqual(kitchen.queue, (3...20).map(String.init), "The song playing now is not in the mix.")
        XCTAssertEqual(kitchen.log.filter { $0 == "Play" }.count, 1)
        XCTAssertFalse(remote.notice?.contains("changed") == true)
        XCTAssertEqual(plays.map(\.track.id), ["900", "2", "3"], "Each song heard counts, also the one that began meanwhile.")
        await remote.refresh()
        XCTAssertEqual(remote.activeStationName, station.name)
    }

    func testAStartThatIsCalledOffLeavesTheStationBeforeIt() async {
        let remote = await remote()
        await start(remote)
        await remote.refresh()
        let queue = kitchen.queue
        let other = CustomStation(name: "Morning", seeds: station.seeds)
        let catalog = await startLooking(remote, for: other, among: 60...120)
        kitchen.update { $0.state = "PAUSED_PLAYBACK" } // by someone else
        await catalog.resume()
        await remote.finishStarting()
        XCTAssertTrue(remote.notice?.contains("changed") == true)
        XCTAssertEqual(kitchen.queue, queue)
        XCTAssertEqual(remote.activeStationName, station.name)

        kitchen.state = "PLAYING"
        kitchen.track = 45
        let songs = pool(1...120)
        remote.stations.catalog = { _, _, _ in FixtureCatalog([songs]) }
        _ = await aMinuteLater(remote)
        XCTAssertEqual(kitchen.queue.count, 94, "The station still playing goes on being filled.")
    }

    func testTappingThePresetOfTheCheckedRoomsKeepsTheStation() async {
        let remote = await remote()
        kitchen.volume = 31
        await remote.refresh()
        remote.savePreset(named: "Kitchen", keepingVolumes: true)
        kitchen.volume = 50
        let catalog = await startLooking(remote, for: station, among: 1...120)
        remote.apply(remote.presets[0])
        await remote.settle()
        XCTAssertEqual(kitchen.volume, 31)
        XCTAssertEqual(remote.starting, station.id.uuidString, "A start goes on, as it is for the same rooms.")
        await catalog.resume()
        await remote.finishStarting()
        XCTAssertEqual(kitchen.queue.count, 50)

        kitchen.volume = 50
        remote.apply(remote.presets[0])
        await remote.settle()
        await remote.refresh()
        XCTAssertEqual(kitchen.volume, 31)
        XCTAssertEqual(remote.activeStationName, station.name)
        kitchen.track = 45
        let songs = pool(1...120)
        remote.stations.catalog = { _, _, _ in FixtureCatalog([songs]) }
        _ = await aMinuteLater(remote)
        XCTAssertEqual(kitchen.queue.count, 94)

        remote.savePreset(named: "Office", keepingVolumes: false)
        remote.toggle(remote.rooms.first { $0.id == home["Office"].id }!)
        await remote.settle()
        XCTAssertNil(remote.activeStationName, "Other rooms still end it.")
    }

    func testAStationPlayedOnceIsKeptAmongTheRecentPlaysOnly() async {
        let remote = await remote()
        await start(remote)
        XCTAssertTrue(remote.customStations.isEmpty)
        let reopened = await self.remote()
        XCTAssertEqual(reopened.recentPlays, [.station(station)])
        reopened.deleteCustomStation(station)
        XCTAssertTrue(reopened.recentPlays.isEmpty)
        let again = await self.remote()
        XCTAssertTrue(again.recentPlays.isEmpty)
    }

    func testAStationThatCannotStartIsNotKept() async {
        struct Denied: StationCatalogReading {
            func next() async throws -> StationPool? { throw SonosError("Allow Apple Music access.") }
        }
        let remote = await remote()
        remote.stations.catalog = { _, _, _ in Denied() }
        remote.playCustomStation(station)
        XCTAssertEqual(remote.recentPlays, [.station(station)])
        await remote.finishStarting()
        XCTAssertNotNil(remote.notice)
        XCTAssertTrue(remote.recentPlays.isEmpty)
    }
}
