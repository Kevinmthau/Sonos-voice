import SonosLAN
import XCTest
@testable import SonosVoiceRemote

@MainActor
final class RemoteTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        defaults = UserDefaults(suiteName: "RemoteTests." + UUID().uuidString)
    }

    /// A remote that finds the simulated household the way the app finds real speakers.
    private func remote(_ home: FixtureHousehold) -> Remote {
        let session = home.session()
        let seed = home.players[0].location
        return Remote(defaults: defaults, session: session) { _ in
            try await Speaker.connect(seed, session: session).groups()
        }
    }

    private func room(_ name: String, _ remote: Remote) -> RoomMember { remote.rooms.first { $0.name == name }! }
    private let playlist = SavedItem(id: "pl.jazz", kind: .playlist, appleIDs: ["pl.jazz", "p.jazz"], title: "Jazz", subtitle: "Playlist", artwork: nil)
    private let station = SavedItem(id: "ra.123", kind: .station, appleIDs: ["ra.123"], title: "Chill", subtitle: "Station", artwork: nil)

    func testCheckedRoomsBecomeOneGroup() async {
        let home = FixtureHousehold([["Kitchen"], ["Living Room"], ["Office"]])
        let remote = remote(home)
        await remote.refresh()
        XCTAssertEqual(remote.phase, .ready)
        XCTAssertEqual(remote.rooms.map(\.name), ["Kitchen", "Living Room", "Office"])
        XCTAssertTrue(remote.selection.isEmpty)

        remote.toggle(room("Kitchen", remote))
        remote.toggle(room("Living Room", remote))
        XCTAssertTrue(remote.roomsBusy)
        await remote.settle()

        XCTAssertEqual(home.layout, [["Kitchen", "Living Room"], ["Office"]])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Kitchen", "Living Room"])
        XCTAssertFalse(remote.roomsBusy)
        XCTAssertNil(remote.notice)
    }

    func testUncheckedRoomLeavesAndTheMusicStays() async {
        let home = FixtureHousehold([["Kitchen", "Living Room"], ["Office"]])
        home.playlists["pl.jazz"] = ["1", "2"]
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.toggle(room("Living Room", remote))
        remote.play(playlist)
        await remote.finishStarting()
        XCTAssertEqual(remote.nowPlaying?.title, "Song 1")

        remote.toggle(room("Kitchen", remote))
        await remote.settle()

        XCTAssertEqual(home.layout, [["Kitchen"], ["Living Room"], ["Office"]])
        XCTAssertEqual(home["Living Room"].state, "PLAYING")
        XCTAssertEqual(home["Kitchen"].state, "STOPPED")
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Living Room"])
        XCTAssertEqual(remote.nowPlaying?.title, "Song 1")
    }

    func testUncheckingTheLastRoomStopsItsMusic() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        home.playlists["pl.jazz"] = ["1", "2"]
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.play(playlist)
        await remote.finishStarting()
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")

        remote.toggle(room("Kitchen", remote))
        await remote.settle()

        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")
        XCTAssertTrue(remote.selection.isEmpty)
        XCTAssertNil(remote.nowPlaying)
    }

    func testSkippedMessageCountsOneSong() {
        XCTAssertEqual(Remote.skippedMessage(PlaylistResult(added: 1, skipped: ["A"])),
                       "1 song is playing. 1 song was left out because Sonos or Apple Music could not find it: “A”.")
    }

    func testPresetChoosesItsRoomsAndVolumes() async {
        let home = FixtureHousehold([["Kitchen"], ["Living Room"], ["Office"]])
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.toggle(room("Office", remote))
        await remote.settle()
        remote.setVolume(31, for: home["Kitchen"].id)
        remote.setVolume(12, for: home["Office"].id)
        await remote.settle()
        remote.savePreset(named: " Work ", keepingVolumes: true)
        XCTAssertEqual(remote.presets.map(\.name), ["Work"])
        XCTAssertEqual(remote.activePreset, remote.presets[0].id)

        remote.toggle(room("Kitchen", remote))
        remote.toggle(room("Living Room", remote))
        await remote.settle()
        home["Office"].volume = 50
        XCTAssertNil(remote.activePreset)
        XCTAssertEqual(home.layout, [["Kitchen"], ["Office", "Living Room"]])

        remote.apply(remote.presets[0])
        await remote.settle()

        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Kitchen", "Office"])
        XCTAssertEqual(home.layout, [["Living Room"], ["Office", "Kitchen"]])
        XCTAssertEqual(home["Kitchen"].volume, 31)
        XCTAssertEqual(home["Office"].volume, 12)
        XCTAssertEqual(remote.roomNames(in: remote.presets[0]), "Kitchen, Office")
    }

    func testFollowsGroupingDoneInAnotherApp() async throws {
        let home = FixtureHousehold([["Kitchen"], ["Living Room"], ["Office"]])
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        await remote.settle()

        try await home.speaker("Office").join(coordinator: room("Kitchen", remote))
        await remote.refresh()

        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Kitchen", "Office"])
        XCTAssertEqual(remote.volumes[home["Office"].id], 20)
        XCTAssertEqual(remote.groupVolume, 20)
    }

    func testPlaysASavedPlaylistAndStationInTheCheckedRooms() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        home.playlists["pl.jazz"] = ["1", "2", "3"]
        let remote = remote(home)
        await remote.refresh()
        remote.play(playlist)
        XCTAssertEqual(remote.notice, "Choose a room to play in first.")
        remote.notice = nil

        remote.toggle(room("Kitchen", remote))
        remote.toggle(room("Office", remote))
        remote.play(playlist)
        XCTAssertEqual(remote.starting, playlist.id)
        await remote.finishStarting()

        // Playing does not wait for the grouping delay: the rooms are grouped first.
        XCTAssertEqual(home.layout, [["Kitchen", "Office"]])
        XCTAssertEqual(home["Kitchen"].queue, ["1", "2", "3"])
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertNil(remote.starting)
        XCTAssertNil(remote.notice)
        XCTAssertEqual(remote.nowPlaying?.title, "Song 1")
        XCTAssertEqual(remote.nowPlaying?.isPlaying, true)

        remote.play(station)
        await remote.finishStarting()
        XCTAssertEqual(home["Kitchen"].source, "x-sonosapi-radio:radio%3ara.123?sid=204&flags=8300")
        XCTAssertEqual(remote.nowPlaying?.title, "Chill")
        XCTAssertNil(remote.notice)
    }

    func testRefusedJoinPreservesThePlayingQueueUntilASuccessfulRetry() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2"]
        kitchen.track = 1
        kitchen.source = kitchen.queueURI
        kitchen.state = "PLAYING"
        home.playlists["pl.jazz"] = ["3", "4"]
        home["Office"].faulting = ["SetAVTransportURI"]
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        await remote.settle()

        remote.toggle(room("Office", remote))
        remote.play(playlist)
        await remote.finishStarting()

        XCTAssertTrue(remote.notice?.contains("701") == true)
        XCTAssertNil(remote.starting)
        XCTAssertNil(remote.loading)
        XCTAssertFalse(remote.roomsBusy)
        XCTAssertEqual(kitchen.queue, ["1", "2"])
        XCTAssertEqual(kitchen.state, "PLAYING")
        XCTAssertTrue(home.players.allSatisfy { $0.requested.isEmpty && $0.log.isEmpty })

        home["Office"].faulting = []
        remote.notice = nil
        remote.apply(Preset(name: "Both", rooms: home.players.map(\.id)))
        remote.play(playlist)
        await remote.finishStarting()
        XCTAssertEqual(home.layout, [["Kitchen", "Office"]])
        XCTAssertEqual(kitchen.queue, ["3", "4"])
        XCTAssertNil(remote.notice)
    }

    func testRefusedDepartureDoesNotStartAStationInTheOldGroup() async {
        let home = FixtureHousehold([["Kitchen", "Office"]])
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.toggle(room("Office", remote))
        await remote.settle()
        home["Office"].faulting = ["BecomeCoordinatorOfStandaloneGroup"]

        remote.toggle(room("Office", remote))
        remote.play(station)
        await remote.finishStarting()

        XCTAssertTrue(remote.notice?.contains("701") == true)
        XCTAssertNil(remote.starting)
        XCTAssertEqual(home.layout, [["Kitchen", "Office"]])
        XCTAssertTrue(home.players.allSatisfy { $0.requested.isEmpty && $0.log.isEmpty })
    }

    func testRapidRoomChangesCannotRedirectAPendingPlay() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.play(station)
        // Change the selection before the play task gets a turn on the main actor.
        remote.toggle(room("Office", remote))
        remote.toggle(room("Kitchen", remote))
        await remote.settle()
        await remote.finishStarting()

        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertNil(remote.starting)
        XCTAssertTrue(home.players.allSatisfy { $0.requested.isEmpty && $0.log.isEmpty })

        remote.play(station)
        await remote.finishStarting()
        XCTAssertEqual(home["Office"].state, "PLAYING")
        XCTAssertTrue(home["Kitchen"].log.isEmpty)
    }

    func testChangingRoomsAndBackWhileFetchingSongsCancelsTheStart() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        let office = room("Office", remote)
        let kitchen = home["Kitchen"]
        remote.songs = { [weak remote] _ in
            // The rooms change once the speaker has been asked for the playlist.
            for _ in 0..<400 where kitchen.requested.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            guard let remote else { throw CancellationError() }
            await MainActor.run {
                remote.toggle(office)
                remote.toggle(office)
            }
            return [ApplePlaylistTrack(identifiers: ["10"], title: "Song 10")]
        }
        remote.play(playlist)
        await remote.finishStarting()
        await remote.settle()

        XCTAssertFalse(home["Kitchen"].requested.isEmpty)
        XCTAssertTrue(home["Kitchen"].batchSizes.isEmpty)
        XCTAssertTrue(home.players.allSatisfy { $0.log.isEmpty && $0.queue.isEmpty })
        XCTAssertNil(remote.starting)
        XCTAssertNil(remote.notice)
    }

    func testAnotherControllerAddsARoomWhileFetchingSongs() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        home["Kitchen"].queue = ["1", "2"]
        let remote = remote(home)
        await remote.refresh()
        let kitchen = room("Kitchen", remote)
        let office = room("Office", remote)
        let session = home.session()
        remote.toggle(kitchen)
        remote.songs = { _ in
            try await Speaker.connect(office.location, session: session).join(coordinator: kitchen)
            return [ApplePlaylistTrack(identifiers: ["10"], title: "Song 10")]
        }

        remote.play(playlist)
        await remote.finishStarting()

        XCTAssertEqual(home.layout, [["Kitchen", "Office"]])
        XCTAssertEqual(home["Kitchen"].queue, ["1", "2"])
        XCTAssertTrue(home["Kitchen"].batchSizes.isEmpty)
        XCTAssertTrue(home["Kitchen"].log.isEmpty)
        XCTAssertEqual(remote.notice, "The Sonos group changed. Check the rooms and try again.")
        XCTAssertNil(remote.starting)
    }

    func testUnexpectedGroupChangeBeforeNextPollBlocksPlayback() async throws {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        await remote.settle()
        try await home.speaker("Office").join(coordinator: room("Kitchen", remote))

        remote.play(station)
        await remote.finishStarting()

        XCTAssertNotNil(remote.notice)
        XCTAssertNil(remote.starting)
        XCTAssertTrue(home["Kitchen"].log.isEmpty)
        XCTAssertTrue(home.players.allSatisfy { $0.requested.isEmpty })
    }

    func testAddsSongsItselfWhenSonosRefusesThePlaylist() async {
        let home = FixtureHousehold([["Kitchen"]])
        home.refusedSongs = ["12"]
        let remote = remote(home)
        remote.songs = { item in
            XCTAssertEqual(item.id, "pl.jazz")
            return (10..<14).map { ApplePlaylistTrack(identifiers: [String($0)], title: "Song \($0)") }
        }
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.play(playlist)
        await remote.finishStarting()

        XCTAssertEqual(home["Kitchen"].queue, ["10", "11", "13"])
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertEqual(remote.notice, "3 songs are playing. 1 song was left out because Sonos or Apple Music could not find it: “Song 12”.")
    }

    func testReportsAPlaylistSonosCannotPlay() async {
        let home = FixtureHousehold([["Kitchen"]])
        let remote = remote(home)
        remote.songs = { _ in throw SonosError("Apple Music no longer has this playlist.") }
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.play(playlist)
        await remote.finishStarting()
        XCTAssertEqual(remote.notice, "Sonos could not open “Jazz” (error 800). The app then tried to add its songs one at a time, which also failed: Apple Music no longer has this playlist.")
        XCTAssertNil(remote.starting)
        XCTAssertEqual(home["Kitchen"].state, "STOPPED")
    }

    // MARK: Stations made from songs

    private let songStation = SavedItem(id: "ra.268443131", kind: .station, appleIDs: ["ra.268443131"], title: "Blue In Green Station",
                                        subtitle: "Station · Miles Davis", artwork: URL(string: "https://example.com/a.jpg"))

    /// Records the songs asked for, and answers with the station of the song.
    private final class SongLookups: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [AppleSongReference] = []
        var songs: [AppleSongReference] { lock.withLock { asked } }
        func record(_ song: AppleSongReference) { lock.withLock { asked.append(song) } }
    }

    private func stationLookup(_ lookups: SongLookups) -> @Sendable (AppleSongReference) async throws -> SavedItem {
        { song in
            lookups.record(song)
            guard case .catalog(let id) = song else { throw SonosError("Not in the catalog") }
            return try SongStation.item(stationID: "ra.\(id)", songID: id, name: id == "268443131" ? "Blue In Green Station" : "Song \(id) Station",
                                        artist: "Miles Davis", artwork: URL(string: "https://example.com/a.jpg"))
        }
    }

    func testCreateStationPlaysTheSongsOwnStationInTheCheckedRoomsAndCanBeSaved() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        home["Kitchen"].queue = ["1", "2"]
        let remote = remote(home)
        let lookups = SongLookups()
        remote.songStation = stationLookup(lookups)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.setVolume(33, for: home["Kitchen"].id)

        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        XCTAssertEqual(remote.creatingStation, "Blue In Green")
        await remote.finishStarting()

        XCTAssertEqual(lookups.songs, [.catalog("268443131")])
        XCTAssertEqual(home["Kitchen"].source, "x-sonosapi-radio:radio%3ara.268443131?sid=204&flags=8300")
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertEqual(home["Kitchen"].queue, ["1", "2"])
        XCTAssertEqual(home["Kitchen"].volume, 33)
        XCTAssertTrue(home["Office"].requested.isEmpty && home["Office"].log.isEmpty)
        XCTAssertEqual(home.layout, [["Kitchen"], ["Office"]])
        XCTAssertNil(remote.notice)
        XCTAssertNil(remote.starting)
        XCTAssertNil(remote.creatingStation)
        XCTAssertEqual(remote.nowPlaying?.title, "Blue In Green Station")
        XCTAssertEqual(remote.createdStation, songStation)

        // The station is offered for saving while it plays, and kept with its name and artwork.
        XCTAssertEqual(remote.stationToSave, songStation)
        remote.toggleSaved(songStation)
        XCTAssertNil(remote.stationToSave)
        XCTAssertTrue(remote.isStationSaved(ofSong: "268443131"))
        let later = self.remote(home)
        XCTAssertEqual(later.saved, [songStation])

        // A saved song station plays like any other station.
        await later.refresh()
        home["Kitchen"].state = "STOPPED"
        later.play(later.saved[0])
        await later.finishStarting()
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertNil(later.notice)
    }

    func testCreateStationNeedsACheckedRoom() async {
        let home = FixtureHousehold([["Kitchen"]])
        let remote = remote(home)
        let lookups = SongLookups()
        remote.songStation = stationLookup(lookups)
        await remote.refresh()
        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        await remote.finishStarting()
        XCTAssertEqual(remote.notice, "Choose a room to play in first.")
        XCTAssertTrue(lookups.songs.isEmpty)
        XCTAssertNil(remote.creatingStation)
        XCTAssertTrue(home["Kitchen"].log.isEmpty)
    }

    func testChangingRoomsWhileTheStationIsFoundCancelsIt() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        await remote.settle()
        let office = room("Office", remote)
        let lookups = SongLookups()
        let lookup = stationLookup(lookups)
        remote.songStation = { [weak remote] song in
            guard let remote else { throw CancellationError() }
            await MainActor.run {
                remote.toggle(office)
                remote.toggle(office)
            }
            return try await lookup(song)
        }
        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        await remote.finishStarting()
        await remote.settle()

        XCTAssertEqual(lookups.songs.count, 1)
        XCTAssertTrue(home.players.allSatisfy { $0.requested.isEmpty && !$0.log.contains("Play") })
        XCTAssertNil(remote.starting)
        XCTAssertNil(remote.creatingStation)
        XCTAssertNil(remote.createdStation)
        XCTAssertNil(remote.notice)
    }

    func testRapidRoomChangesCannotRedirectACreatedStation() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        let remote = remote(home)
        remote.songStation = stationLookup(SongLookups())
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        remote.toggle(room("Office", remote))
        remote.toggle(room("Kitchen", remote))
        await remote.settle()
        await remote.finishStarting()

        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertTrue(home.players.allSatisfy { $0.requested.isEmpty && !$0.log.contains("Play") })
        XCTAssertNil(remote.creatingStation)
    }

    func testAnotherControllerAddsARoomWhileTheStationIsFound() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        let remote = remote(home)
        await remote.refresh()
        let kitchen = room("Kitchen", remote)
        let office = room("Office", remote)
        remote.toggle(kitchen)
        await remote.settle()
        let session = home.session()
        let lookup = stationLookup(SongLookups())
        remote.songStation = { song in
            try await Speaker.connect(office.location, session: session).join(coordinator: kitchen)
            return try await lookup(song)
        }
        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        await remote.finishStarting()

        XCTAssertEqual(remote.notice, "The Sonos group changed. Check the rooms and try again.")
        XCTAssertFalse(home["Kitchen"].log.contains("Play"))
        XCTAssertNil(remote.createdStation)
    }

    func testAStationAppleMusicLacksIsReportedAndNotOfferedForSaving() async {
        let home = FixtureHousehold([["Kitchen"]])
        home.missingStations = ["ra.268443131"]
        home["Kitchen"].source = home["Kitchen"].queueURI
        let remote = remote(home)
        remote.songStation = stationLookup(SongLookups())
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        await remote.finishStarting()

        XCTAssertTrue(remote.notice?.hasPrefix("Sonos could not play “Blue In Green Station” (error 701).") == true, remote.notice ?? "")
        XCTAssertEqual(home["Kitchen"].source, home["Kitchen"].queueURI)
        XCTAssertNil(remote.createdStation)
        XCTAssertNil(remote.stationToSave)
        XCTAssertNil(remote.creatingStation)
    }

    func testAStationAppleMusicCannotFindIsReported() async {
        let home = FixtureHousehold([["Kitchen"]])
        let remote = remote(home)
        remote.songStation = { _ in throw SonosError("Apple Music has no station for “Blue In Green”.") }
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        await remote.finishStarting()

        XCTAssertEqual(remote.notice, "Apple Music has no station for “Blue In Green”.")
        XCTAssertTrue(home["Kitchen"].requested.isEmpty)
        XCTAssertNil(remote.starting)
        XCTAssertNil(remote.creatingStation)
    }

    func testCreateStationFromTheSongPlayingNow() async {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.source = "x-sonosapi-radio:radio%3ara.1767078991?sid=204&flags=28780&sn=18"
        kitchen.state = "PLAYING"
        kitchen.streamTrack = "x-sonosprog-http:song%3a1440950520.mp4?sid=204&flags=8232&sn=18"
        kitchen.streamMetadata = "<DIDL-Lite xmlns:dc=\"urn:dc\"><item><dc:title>Down On the Corner</dc:title><dc:creator>Creedence Clearwater Revival</dc:creator></item></DIDL-Lite>"
        let remote = remote(home)
        let lookups = SongLookups()
        remote.songStation = stationLookup(lookups)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        await remote.settle()
        XCTAssertTrue(remote.canMakeStationOfCurrentSong)

        remote.playStationOfCurrentSong()
        XCTAssertEqual(remote.creatingStation, "Down On the Corner")
        await remote.finishStarting()

        XCTAssertEqual(lookups.songs, [.catalog("1440950520")])
        XCTAssertEqual(kitchen.source, "x-sonosapi-radio:radio%3ara.1440950520?sid=204&flags=8300&sn=18")
        XCTAssertEqual(remote.createdStation?.title, "Song 1440950520 Station")
        XCTAssertNil(remote.notice)
    }

    func testTheStationIsOfTheSongShownAtTheTap() async {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.state = "PLAYING"
        kitchen.streamTrack = "x-sonosprog-http:song%3a1440950520.mp4?sid=204&flags=8232"
        kitchen.streamMetadata = "<DIDL-Lite xmlns:dc=\"urn:dc\"><item><dc:title>Down On the Corner</dc:title></item></DIDL-Lite>"
        let remote = remote(home)
        let lookups = SongLookups()
        remote.songStation = stationLookup(lookups)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        await remote.settle()

        remote.playStationOfCurrentSong()
        // The next song starts before the speaker is asked.
        kitchen.streamTrack = "x-sonosprog-http:song%3a1440857781.mp4?sid=204&flags=8232"
        await remote.finishStarting()
        XCTAssertEqual(lookups.songs, [.catalog("1440950520")])
    }

    func testANewerPlayWhileTheStationIsFoundWins() async {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["pl.jazz"] = ["1", "2"]
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        await remote.settle()
        let lookup = stationLookup(SongLookups())
        remote.songStation = { [weak remote] song in
            guard let remote else { throw CancellationError() }
            let playlist = SavedItem(id: "pl.jazz", kind: .playlist, appleIDs: ["pl.jazz"], title: "Jazz", subtitle: "Playlist", artwork: nil)
            await MainActor.run { remote.play(playlist) }
            return try await lookup(song)
        }
        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        // Wait for the station task to reach the lookup, then for the newer play.
        while remote.starting?.hasPrefix("station-of:") == true { await Task.yield() }
        await remote.finishStarting()

        XCTAssertEqual(home["Kitchen"].source, home["Kitchen"].queueURI)
        XCTAssertFalse(home["Kitchen"].requested.contains { $0.uri.contains("ra.268443131") })
        XCTAssertNil(remote.creatingStation)
        XCTAssertNil(remote.createdStation)
        XCTAssertNil(remote.starting)
    }

    func testNoStationFromASongOfAnotherService() async {
        let home = FixtureHousehold([["Kitchen"]])
        home["Kitchen"].streamTrack = "x-sonos-http:song%3a42.mp4?sid=9&flags=8232"
        home["Kitchen"].streamMetadata = "<DIDL-Lite xmlns:dc=\"urn:dc\"><item><dc:title>Elsewhere</dc:title></item></DIDL-Lite>"
        let remote = remote(home)
        let lookups = SongLookups()
        remote.songStation = stationLookup(lookups)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        await remote.settle()
        // The address looks like Apple Music's, so the speaker is asked which service it is from.
        remote.playStationOfCurrentSong()
        await remote.finishStarting()
        XCTAssertEqual(remote.notice, "The song playing now is not from Apple Music.")
        XCTAssertTrue(lookups.songs.isEmpty)
        XCTAssertTrue(home["Kitchen"].requested.isEmpty)
    }

    func testSavesAndRemovesASongsStationWithoutPlayingIt() async {
        let home = FixtureHousehold([["Kitchen"]])
        let remote = remote(home)
        remote.songStation = stationLookup(SongLookups())
        await remote.toggleStation(ofSong: "268443131")
        XCTAssertEqual(remote.saved, [songStation])
        XCTAssertTrue(remote.isStationSaved(ofSong: "268443131"))
        XCTAssertFalse(remote.isStationSaved(ofSong: "300865222"))
        XCTAssertEqual(self.remote(home).saved, [songStation])
        await remote.toggleStation(ofSong: "268443131")
        XCTAssertTrue(remote.saved.isEmpty)
        XCTAssertTrue(home["Kitchen"].log.isEmpty)

        remote.songStation = { _ in throw SonosError("Apple Music no longer has this song.") }
        await remote.toggleStation(ofSong: "268443131")
        XCTAssertEqual(remote.notice, "Apple Music no longer has this song.")
        XCTAssertTrue(remote.saved.isEmpty)
    }

    func testOnlyTheSongsOwnStationIsAccepted() throws {
        let item = try SongStation.item(stationID: "ra.268443131", songID: "268443131", name: "Blue In Green Station",
                                        artist: "Miles Davis", artwork: nil)
        XCTAssertEqual(item.kind, .station)
        XCTAssertEqual(item.appleIDs, ["ra.268443131"])
        XCTAssertEqual(item.subtitle, "Station · Miles Davis")
        // Miles Davis's artist station is not the station of his song.
        XCTAssertThrowsError(try SongStation.item(stationID: "ra.44984", songID: "268443131", name: "Miles Davis & Similar Artists Station",
                                                  artist: "Miles Davis", artwork: nil))
        XCTAssertThrowsError(try SongStation.item(stationID: "pl.268443131", songID: "268443131", name: "", artist: "", artwork: nil))
    }

    func testRemembersPresetsSavedMusicAndRooms() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        let first = remote(home)
        await first.refresh()
        first.toggle(room("Office", first))
        await first.settle()
        first.savePreset(named: "Desk", keepingVolumes: false)
        first.toggleSaved(playlist)
        first.toggleSaved(station)
        XCTAssertTrue(first.isSaved(SavedItem(id: "p.jazz", kind: .playlist, appleIDs: ["p.jazz"], title: "Jazz", subtitle: "", artwork: nil)))
        first.moveSaved(from: IndexSet(integer: 1), to: 0)

        let second = remote(home)
        XCTAssertEqual(second.presets.map(\.name), ["Desk"])
        XCTAssertEqual(second.saved.map(\.title), ["Chill", "Jazz"])
        XCTAssertEqual(second.selectedRooms.map(\.name), ["Office"])
        await second.refresh()
        XCTAssertEqual(second.selectedRooms.map(\.name), ["Office"])

        second.toggleSaved(station)
        second.delete(second.presets[0])
        let third = remote(home)
        XCTAssertEqual(third.saved.map(\.title), ["Jazz"])
        XCTAssertTrue(third.presets.isEmpty)
    }

    func testKeepsPresetsSavedByTheEarlierApp() throws {
        let earlier = #"[{"id":"0E5B2F0C-4F0B-4C3E-9B0B-2D6C7C0A1F11","name":"Upstairs","coordinator":"RINCON_B","members":["RINCON_B","RINCON_A"]}]"#
        defaults.set(Data(earlier.utf8), forKey: "localSonos.presets")
        let remote = remote(FixtureHousehold([["Kitchen"]]))
        XCTAssertEqual(remote.presets.map(\.name), ["Upstairs"])
        XCTAssertEqual(remote.presets[0].rooms, ["RINCON_A", "RINCON_B"])
    }

    func testSaysWhenTheSpeakersCannotBeFound() async {
        let remote = Remote(defaults: defaults, session: FixtureHousehold([["Kitchen"]]).session()) { _ in
            throw SonosError("No Sonos speakers replied.")
        }
        await remote.refresh()
        XCTAssertEqual(remote.phase, .unreachable("No Sonos speakers replied."))
        XCTAssertTrue(remote.rooms.isEmpty)
    }
}
