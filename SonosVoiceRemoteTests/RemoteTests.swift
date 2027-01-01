import MusicKit
import XCTest
@testable import SonosLAN
@testable import SonosVoiceRemote

@MainActor
final class RemoteTests: XCTestCase {
    private var defaults: UserDefaults!
    private var songFile: URL!

    override func setUp() { startAfresh() }

    /// Gives the remotes made from here on nothing to remember.
    private func startAfresh() {
        let name = "RemoteTests." + UUID().uuidString
        defaults = UserDefaults(suiteName: name)
        songFile = .temporaryDirectory.appending(path: name + ".json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: songFile)
    }

    /// A remote that finds the simulated household the way the app finds real speakers. It cannot read Apple Music.
    private func remote(_ home: FixtureHousehold) -> Remote {
        let session = home.session()
        let seed = home.players[0].location
        let remote = Remote(defaults: defaults, session: session, lists: SongLists(file: songFile, patience: .milliseconds(50))) { _ in
            [try await Speaker.connect(seed, session: session).groups()]
        }
        remote.songs = { _ in throw SonosError("Apple Music is not available.") }
        return remote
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

    func testPresetsOfTheSameRoomsCanBeToldApart() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.toggle(room("Office", remote))
        await remote.settle()
        for (name, level) in [("Quiet", 10), ("Loud", 40)] {
            for player in home.players { remote.setVolume(level, for: player.id) }
            await remote.settle()
            remote.savePreset(named: name, keepingVolumes: true)
            XCTAssertEqual(remote.activePreset, remote.presets.last?.id)
        }

        for preset in [remote.presets[0], remote.presets[1], remote.presets[0]] {
            remote.apply(preset)
            XCTAssertEqual(remote.activePreset, preset.id)
            await remote.settle()
            await remote.refresh()
            XCTAssertEqual(remote.activePreset, preset.id)
            XCTAssertEqual(home["Office"].volume, preset.volumes?[home["Office"].id])
        }

        remote.apply(remote.presets[1])
        await remote.settle()
        XCTAssertEqual(self.remote(home).activePreset, remote.presets[1].id)
        remote.toggle(room("Office", remote))
        XCTAssertNil(remote.activePreset)
        await remote.settle()
        remote.delete(remote.presets[1])
        remote.toggle(room("Office", remote))
        XCTAssertEqual(remote.activePreset, remote.presets[0].id)
        await remote.settle()
    }

    func testPresetWithARoomThatIsOffIsStillTheChosenOne() async throws {
        let home = FixtureHousehold([["Kitchen"], ["Living Room"], ["Office"]])
        let outside = Preset(name: "Outside", rooms: [home["Kitchen"].id, "RINCON_OFF"])
        let work = Preset(name: "Work", rooms: [home["Office"].id, "RINCON_OFF"])
        defaults.set(try JSONEncoder().encode([outside, work]), forKey: "remote.presets")
        let remote = remote(home)
        await remote.refresh()

        for preset in [outside, work, outside] {
            remote.apply(preset)
            await remote.settle()
            await remote.refresh()
            XCTAssertEqual(remote.activePreset, preset.id)
            XCTAssertNil(remote.notice)
        }
    }

    func testARoomTakenOutOfAPresetDoesNotCountAsOff() async throws {
        let home = FixtureHousehold([["Kitchen"], ["Roam"]])
        let both = Preset(name: "Both", rooms: home.players.map(\.id)), kitchen = Preset(name: "Kitchen only", rooms: [home["Kitchen"].id])
        defaults.set(try JSONEncoder().encode([both, kitchen]), forKey: "remote.presets")
        let remote = remote(home)
        await remote.refresh()
        remote.apply(both)
        await remote.settle()
        remote.toggle(room("Roam", remote))
        await remote.settle()
        XCTAssertEqual(remote.activePreset, kitchen.id)

        home.hidden = [home["Roam"].id]
        await remote.refresh()
        XCTAssertEqual(remote.rooms.map(\.name), ["Kitchen"])
        XCTAssertEqual(remote.activePreset, kitchen.id)
    }

    func testClearUnchecksEveryRoomAndStopsTheMusic() async {
        // The earlier version of the app remembers a room, which must not come back once the rooms are cleared.
        let home = FixtureHousehold([["Kitchen"], ["Living Room"], ["Office"]])
        defaults.set(home["Kitchen"].id, forKey: "localSonos.lastCoordinator")
        home.playlists["pl.jazz"] = ["1", "2"]
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Living Room", remote))
        await remote.settle()
        remote.play(playlist)
        await remote.finishStarting()
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Kitchen", "Living Room"])
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        remote.savePreset(named: "Downstairs", keepingVolumes: false)

        remote.clearRooms()
        XCTAssertTrue(remote.selection.isEmpty)
        XCTAssertNil(remote.activePreset)
        await remote.settle()
        await remote.refresh()

        XCTAssertTrue(remote.selection.isEmpty)
        XCTAssertNil(remote.nowPlaying)
        XCTAssertNil(remote.notice)
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")

        let reopened = self.remote(home)
        await reopened.refresh()
        XCTAssertTrue(reopened.selection.isEmpty)

        reopened.apply(reopened.presets[0])
        await reopened.settle()
        XCTAssertEqual(reopened.selectedRooms.map(\.name), ["Kitchen", "Living Room"])
        XCTAssertEqual(reopened.activePreset, reopened.presets[0].id)
    }

    /// Kitchen, Living Room and Office, with the first two playing a playlist.
    private func playingDownstairs(leader: String = "Kitchen") async -> (FixtureHousehold, Remote) {
        let home = FixtureHousehold([["Kitchen"], ["Living Room"], ["Office"]])
        home.playlists["pl.jazz"] = ["1", "2"]
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room(leader, remote))
        await remote.settle()
        for name in ["Kitchen", "Living Room"] where name != leader { remote.toggle(room(name, remote)) }
        remote.play(playlist)
        await remote.finishStarting()
        XCTAssertEqual(home[leader].state, "PLAYING")
        return (home, remote)
    }

    func testRoomsStayCheckedWhenClearCannotStopTheirMusic() async {
        let (home, remote) = await playingDownstairs()
        for name in ["Loud", "Quiet"] { remote.savePreset(named: name, keepingVolumes: true) }
        home["Kitchen"].faulting = ["Pause", "Stop"]

        remote.clearRooms()
        let stopped = await remote.settle()
        XCTAssertFalse(stopped)
        await remote.refresh()
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Kitchen", "Living Room"])
        XCTAssertEqual(remote.nowPlaying?.title, "Song 1")
        XCTAssertEqual(remote.activePreset, remote.presets[1].id)
        XCTAssertTrue(remote.notice?.contains("701") == true)

        home["Kitchen"].faulting = []
        remote.notice = nil
        remote.clearRooms()
        await remote.settle()
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")
        XCTAssertTrue(remote.selection.isEmpty)
        XCTAssertNil(remote.notice)
    }

    func testOnlyTheRoomsThatMayStillBePlayingStayChecked() async {
        let (home, remote) = await playingDownstairs()
        home["Office"].queue = ["9"]
        home["Office"].track = 1
        home["Office"].source = home["Office"].queueURI
        home["Office"].state = "PLAYING"
        home["Office"].faulting = ["Pause", "Stop"]

        remote.toggle(room("Office", remote))
        remote.clearRooms()
        await remote.settle()
        await remote.refresh()
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertEqual(remote.nowPlaying?.title, "Song 9")
        XCTAssertNotNil(remote.notice)
    }

    func testSaysTheMusicGoesOnEvenWhenTheNewRoomsFailToo() async {
        let (home, remote) = await playingDownstairs()
        home["Kitchen"].faulting = ["Pause", "Stop"]
        remote.clearRooms()
        remote.apply(Preset(name: "Work", rooms: [home["Office"].id, "RINCON_OFF"]))
        home["Office"].faulting = ["GetZoneGroupState"]
        await remote.settle()
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertTrue(remote.notice?.hasPrefix("Sonos did not confirm that the music stopped.") == true)
        // The rooms that still play are the ones the listener can control.
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Kitchen", "Living Room"])
    }

    func testSaysSoWhenSonosDoesNotConfirmThatTheMusicStopped() async {
        let (home, remote) = await playingDownstairs()
        home.incompleteReadingsAfter(0, count: 1_000)
        remote.clearRooms()
        await remote.settle()
        home.incompleteReadings = 0
        await remote.refresh()
        XCTAssertTrue(remote.notice?.hasPrefix("Sonos did not confirm that the music stopped.") == true)
        XCTAssertTrue(remote.selection.isEmpty)
        // It did all the same, as the room known to lead was asked directly.
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")

        // Checking the rooms again finds their music.
        remote.toggle(room("Kitchen", remote))
        remote.toggle(room("Living Room", remote))
        await remote.settle()
        XCTAssertEqual(remote.nowPlaying?.title, "Song 1")
    }

    func testARoomThatDoesNotAnswerCanBeUnchecked() async {
        for clear in [true, false] {
            startAfresh()
            let home = FixtureHousehold([["Kitchen"], ["Office"]])
            let remote = remote(home)
            await remote.refresh()
            remote.toggle(room("Kitchen", remote))
            await remote.settle()
            // It was unplugged, and the other speakers still list it.
            home["Kitchen"].losesRequests = ["GetZoneGroupState": 100, "GetMediaInfo": 100, "GetTransportInfo": 100, "Pause": 100]

            if clear { remote.clearRooms() } else { remote.toggle(room("Kitchen", remote)) }
            await remote.settle()
            await remote.refresh()
            XCTAssertTrue(remote.selection.isEmpty)
            XCTAssertNotNil(remote.notice)
        }
    }

    func testClearAsksAnotherSpeakerWhenTheFirstDoesNotAnswer() async {
        let (home, remote) = await playingDownstairs(leader: "Living Room")
        home["Living Room"].losesRequests["GetZoneGroupState"] = 100
        remote.clearRooms()
        await remote.settle()
        XCTAssertEqual(home["Living Room"].state, "PAUSED_PLAYBACK")
        XCTAssertTrue(remote.selection.isEmpty)
        XCTAssertNil(remote.notice)
    }

    func testClearStopsALongPlaylistThatIsStillBeingAdded() async {
        for (refused, again) in [(["Pause"], false), (["Pause", "Stop"], false), ([], true)] as [(Set<String>, Bool)] {
            startAfresh()
            let home = FixtureHousehold([["Kitchen", "Office"]])
            let kitchen = home["Kitchen"]
            kitchen.delays["AddMultipleURIsToQueue"] = 0.01
            // Long enough for the app to look twice at whether the music has stopped, and start it again.
            home["Office"].delays["BecomeCoordinatorOfStandaloneGroup"] = 0.3
            let remote = remote(home)
            remote.songs = { [long] _ in Self.tracks(long) }
            await remote.refresh()
            for room in remote.rooms { remote.toggle(room) }
            await remote.settle()
            await Speaker.$playCheckInterval.withValue(.milliseconds(10)) {
                remote.play(playlist)
                await wait { remote.loading != nil }
                kitchen.update { $0.faulting = refused }
                remote.clearRooms()
                if again { remote.toggle(room("Kitchen", remote)) }
                await remote.settle()
            }
            try? await Task.sleep(for: .milliseconds(100))

            let added = kitchen.update { $0.songsAdded }
            XCTAssertLessThan(added, long.count)
            XCTAssertNil(remote.starting)
            if again {
                XCTAssertEqual(kitchen.state, "PAUSED_PLAYBACK")
                XCTAssertEqual(remote.selectedRooms.map(\.name), ["Kitchen"])
                XCTAssertEqual(remote.notice, "The rest of “Jazz” was not added.")
            } else if refused.contains("Stop") {
                XCTAssertEqual(kitchen.state, "PLAYING")
                XCTAssertEqual(remote.selection.count, 2)
                XCTAssertTrue(remote.notice?.hasSuffix("The rest of “Jazz” was not added.") == true)
            } else {
                XCTAssertEqual(kitchen.state, "STOPPED")
                XCTAssertTrue(remote.selection.isEmpty)
                XCTAssertNil(remote.notice)
            }
        }
    }

    func testSaysTheMusicGoesOnEvenWhenRoomsChosenLaterFail() async {
        let (home, remote) = await playingDownstairs()
        // Nothing answers, and the listener chooses other rooms before the app has given up.
        for player in home.players { player.losesRequests["GetZoneGroupState"] = 100 }
        home["Kitchen"].losesRequests["Pause"] = 100
        home["Kitchen"].setDelay(0.3, for: "GetZoneGroupState")
        remote.clearRooms()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(remote.roomsBusy)
        remote.apply(Preset(name: "Work", rooms: [home["Office"].id]))
        await remote.settle()
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertTrue(remote.notice?.hasPrefix("Sonos did not confirm that the music stopped.") == true)
    }

    func testClearStopsTheMusicWhenAnotherAppHasMadeAnotherRoomTheLeader() async {
        let (home, remote) = await playingDownstairs()
        // Kitchen hands its music to Living Room and joins it, which the app has not seen yet.
        home.join("Kitchen", to: "Office")
        home.join("Kitchen", to: "Living Room")
        XCTAssertEqual(home["Living Room"].state, "PLAYING")

        remote.clearRooms()
        await remote.settle()
        XCTAssertEqual(home["Living Room"].state, "PAUSED_PLAYBACK")
        XCTAssertTrue(remote.selection.isEmpty)
        XCTAssertNil(remote.notice)

        remote.toggle(room("Kitchen", remote))
        remote.toggle(room("Living Room", remote))
        await remote.settle()
        XCTAssertEqual(home["Living Room"].queue, ["1", "2"])
        XCTAssertEqual(remote.nowPlaying?.title, "Song 1")
    }

    func testClearingAgainWhileTheMusicGoesOnTriesAgain() async {
        let (home, remote) = await playingDownstairs()
        // The first attempt fails, and takes a while to.
        home["Kitchen"].faultsLeft = ["Pause": 2, "Stop": 1]
        home["Kitchen"].setDelay(0.3, for: "Stop")
        remote.clearRooms()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(remote.roomsBusy)
        remote.apply(Preset(name: "Work", rooms: [home["Office"].id]))
        remote.clearRooms()
        await remote.settle()
        await remote.refresh()
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")
        XCTAssertTrue(remote.selection.isEmpty)
        XCTAssertEqual(home.layout, [["Kitchen"], ["Living Room"], ["Office"]])
        XCTAssertNil(remote.notice)
    }

    func testRoomsClearedAgainBeforeTheMusicStoppedAreNotGrouped() async {
        let (home, remote) = await playingDownstairs()
        home["Kitchen"].setDelay(0.2, for: "Pause")
        remote.clearRooms()
        remote.apply(Preset(name: "Back", rooms: [home["Kitchen"].id, home["Office"].id]))
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(remote.roomsBusy)
        remote.clearRooms()
        await remote.settle()
        XCTAssertFalse(home["Office"].log.contains("SetAVTransportURI"))
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")
        XCTAssertTrue(remote.selection.isEmpty)
        XCTAssertNil(remote.notice)
    }

    func testClearPausesASpeakerThatIsStillAddingAPlaylist() async {
        let (home, remote) = await playingDownstairs()
        // It answers nothing in the meantime, and then does what it was asked.
        home["Kitchen"].losesRequests = ["GetZoneGroupState": 100, "GetTransportInfo": 100]
        home["Living Room"].losesRequests = ["GetZoneGroupState": 100]
        home["Office"].losesRequests = ["GetZoneGroupState": 100]
        remote.clearRooms()
        await remote.settle()
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")
        XCTAssertTrue(remote.selection.isEmpty)
        XCTAssertNotNil(remote.notice)
    }

    func testARoomCheckedAgainAfterClearHasItsQueue() async {
        for (names, leader) in [(["Kitchen"], "Kitchen"), (["Kitchen", "Living Room"], "Living Room")] {
            startAfresh()
            let (home, remote) = await playingDownstairs(leader: leader)
            // Sonos will not pause this music, only stop it.
            home[leader].faulting = ["Pause"]
            remote.clearRooms()
            await remote.settle()
            XCTAssertEqual(home.layout, [["Kitchen"], ["Living Room"], ["Office"]])

            // The app remembers which room has the queue.
            let reopened = self.remote(home)
            await reopened.refresh()
            for name in names { reopened.toggle(room(name, reopened)) }
            await reopened.settle()
            XCTAssertEqual(reopened.selectedRooms.map(\.name), names)
            XCTAssertEqual(home[leader].queue, ["1", "2"])
            XCTAssertEqual(reopened.nowPlaying?.title, "Song 1")
            XCTAssertEqual(reopened.nowPlaying?.isPlaying, false)
        }
    }

    func testClearStopsTheMusicWhenOtherRoomsAreChosenBeforeItIsDone() async {
        let home = FixtureHousehold([["Kitchen"], ["Living Room"], ["Office"]])
        home.playlists["pl.jazz"] = ["1", "2"]
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.play(playlist)
        await remote.finishStarting()

        // Living Room takes a while to join, and the listener does not wait for it.
        home["Living Room"].setDelay(0.5, for: "SetAVTransportURI")
        remote.apply(Preset(name: "Downstairs", rooms: [home["Kitchen"].id, home["Living Room"].id]))
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(remote.roomsBusy)
        remote.clearRooms()
        remote.apply(Preset(name: "Work", rooms: [home["Office"].id]))
        await remote.settle()

        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")
        XCTAssertEqual(home.layout, [["Kitchen"], ["Living Room"], ["Office"]])
        XCTAssertNil(remote.notice)
    }

    func testClearStopsARoomUncheckedJustBefore() async {
        let (home, remote) = await playingDownstairs()
        remote.toggle(room("Living Room", remote))
        remote.clearRooms()
        await remote.settle()
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")
        XCTAssertNotEqual(home["Living Room"].state, "PLAYING")
        XCTAssertTrue(remote.selection.isEmpty)
    }

    func testClearStopsRoomsThatCouldNotBeGrouped() async {
        let (home, remote) = await playingApart()
        remote.clearRooms()
        await remote.settle()
        XCTAssertEqual(home.players.map(\.state), ["PAUSED_PLAYBACK", "PAUSED_PLAYBACK", "STOPPED"])
        XCTAssertTrue(remote.selection.isEmpty)
        XCTAssertNil(remote.notice)
    }

    /// Den, Kitchen and Office, with the first two checked and playing their own music, because they refused to be grouped.
    private func playingApart() async -> (FixtureHousehold, Remote) {
        let home = FixtureHousehold([["Den"], ["Kitchen"], ["Office"]])
        for name in ["Den", "Kitchen"] {
            let player = home[name]
            player.queue = ["1"]
            player.track = 1
            player.source = player.queueURI
            player.state = "PLAYING"
            player.faulting = ["SetAVTransportURI"]
        }
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Den", remote))
        remote.toggle(room("Kitchen", remote))
        await remote.settle()
        XCTAssertTrue(remote.notice?.contains("701") == true)
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Den", "Kitchen"])
        remote.notice = nil
        return (home, remote)
    }

    func testARoomThatCouldNotBeGroupedStopsWhenUnchecked() async {
        let (home, remote) = await playingApart()
        remote.toggle(room("Kitchen", remote))
        await remote.settle()
        XCTAssertEqual(home.players.map(\.state), ["PLAYING", "PAUSED_PLAYBACK", "STOPPED"])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Den"])
        XCTAssertNil(remote.notice)
    }

    func testRoomsThatCouldNotBeGroupedStopWhenUncheckedOneAfterTheOther() async {
        let (home, remote) = await playingApart()
        home["Kitchen"].setDelay(1.5, for: "Pause")
        remote.toggle(room("Kitchen", remote))
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(remote.roomsBusy)
        remote.toggle(room("Den", remote))
        await remote.settle()
        XCTAssertEqual(home.players.map(\.state), ["PAUSED_PLAYBACK", "PAUSED_PLAYBACK", "STOPPED"])
        XCTAssertTrue(remote.selection.isEmpty)
        XCTAssertNil(remote.notice)
    }

    func testClearGoesOnAfterTheAppHasLeftTheScreen() async {
        let (home, remote) = await playingDownstairs()
        remote.deactivate()
        XCTAssertEqual(remote.backgroundTime, .invalid)

        home["Kitchen"].setDelay(0.3, for: "Pause")
        remote.clearRooms()
        remote.deactivate()
        XCTAssertNotEqual(remote.backgroundTime, .invalid)
        await remote.settle()
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")
        XCTAssertEqual(remote.backgroundTime, .invalid)
    }

    func testEveryClearedRoomIsTriedAgainAfterAFailure() async {
        let (home, remote) = await playingDownstairs()
        let office = home["Office"]
        office.queue = ["9"]
        office.track = 1
        office.source = office.queueURI
        office.state = "PLAYING"
        office.faultsLeft = ["Pause": 2, "Stop": 1]
        office.setDelay(0.3, for: "Stop")
        // Office is cleared before it has joined.
        remote.toggle(room("Office", remote))
        remote.clearRooms()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(remote.roomsBusy)
        remote.toggle(room("Kitchen", remote))
        remote.toggle(room("Kitchen", remote))
        await remote.settle()
        XCTAssertEqual(office.state, "PAUSED_PLAYBACK")
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")
        XCTAssertTrue(remote.selection.isEmpty)
        XCTAssertNil(remote.notice)
    }

    func testChoosingOtherRoomsLeavesTheMusicOfRoomsThatCouldNotBeGrouped() async {
        let (home, remote) = await playingApart()
        remote.apply(Preset(name: "Work", rooms: [home["Office"].id]))
        await remote.settle()
        XCTAssertEqual(home.players.map(\.state), ["PLAYING", "PLAYING", "STOPPED"])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertNil(remote.notice)
    }

    func testChoosingOtherRoomsTwiceLeavesThatMusicToo() async {
        let (home, remote) = await playingApart()
        let work = Preset(name: "Work", rooms: [home["Office"].id])
        // Nothing answers the first time, not even the reading that follows.
        for player in home.players { player.losesRequests["GetZoneGroupState"] = 100 }
        remote.apply(work)
        await remote.settle()
        XCTAssertNotNil(remote.notice)
        for player in home.players { player.losesRequests = [:] }
        remote.notice = nil
        remote.apply(work)
        await remote.settle()
        XCTAssertEqual(home.players.map(\.state), ["PLAYING", "PLAYING", "STOPPED"])
        XCTAssertNil(remote.notice)
    }

    private func toggle(_ names: String..., on remote: Remote) {
        for name in names { remote.toggle(room(name, remote)) }
    }

    /// Gives a room music that another app started.
    private func playItsOwnMusic(_ player: FixturePlayer) {
        player.queue = ["9"]
        player.track = 1
        player.source = player.queueURI
        player.state = "PLAYING"
    }

    func testUncheckingTheLastRoomStopsItsMusicEvenWhenAnotherIsCheckedAtOnce() async {
        let (home, remote) = await playingDownstairs()
        toggle("Living Room", "Kitchen", "Office", on: remote)
        await remote.settle()

        XCTAssertEqual(home.players.map(\.state), ["PAUSED_PLAYBACK", "STOPPED", "STOPPED"])
        XCTAssertEqual(home.layout, [["Kitchen"], ["Living Room"], ["Office"]])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertNil(remote.notice)
    }

    func testTheMusicMovesToARoomCheckedJustBeforeTheOthersAreUnchecked() async {
        let (home, remote) = await playingDownstairs()
        toggle("Office", "Kitchen", "Living Room", on: remote)
        await remote.settle()

        XCTAssertEqual(home.players.map(\.state), ["STOPPED", "STOPPED", "PLAYING"])
        XCTAssertEqual(home.layout, [["Kitchen"], ["Living Room"], ["Office"]])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertEqual(remote.nowPlaying?.title, "Song 1")
        XCTAssertNil(remote.notice)
    }

    func testTheMusicStaysWhenTheRoomItWouldMoveToRefusesIt() async {
        let (home, remote) = await playingDownstairs()
        home["Office"].faulting = ["SetAVTransportURI"]
        toggle("Office", "Living Room", "Kitchen", on: remote)
        await remote.settle()

        // The room that still plays is checked again, so it can be controlled.
        XCTAssertEqual(home.players.map(\.state), ["PLAYING", "STOPPED", "STOPPED"])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Kitchen"])
        XCTAssertEqual(remote.nowPlaying?.title, "Song 1")
        XCTAssertTrue(remote.notice?.contains("701") == true)
    }

    /// Kitchen, Living Room and Office, with only Kitchen checked. It plays a playlist.
    private func playingInTheKitchen() async -> (FixtureHousehold, Remote) {
        let home = FixtureHousehold([["Kitchen"], ["Living Room"], ["Office"]])
        home.playlists["pl.jazz"] = ["1", "2"]
        let remote = remote(home)
        await remote.refresh()
        toggle("Kitchen", on: remote)
        remote.play(playlist)
        await remote.finishStarting()
        return (home, remote)
    }

    func testAnUncheckedRoomStopsAfterGroupingFailedHalfway() async {
        let (home, remote) = await playingDownstairs()
        // Living Room leaves, and then Office refuses to join.
        home["Office"].faulting = ["SetAVTransportURI"]
        home["Office"].setDelay(0.5, for: "SetAVTransportURI")
        toggle("Living Room", "Office", on: remote)
        await wait { home["Office"].update { $0.arrived.contains("SetAVTransportURI") } }
        XCTAssertTrue(remote.roomsBusy)
        toggle("Kitchen", "Office", "Living Room", on: remote)
        await remote.settle()
        XCTAssertEqual(home.players.filter { $0.state == "PLAYING" }.map(\.name), [])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Living Room"])
        XCTAssertNil(remote.notice)
    }

    func testTheRoomThatHasTheMusicIsCheckedWhenSonosDoesNotConfirmThatTheLeaderLeft() async {
        let (home, remote) = await playingDownstairs()
        home["Kitchen"].afterAction = { [unowned home] _, action in
            if action == "BecomeCoordinatorOfStandaloneGroup" { home["Living Room"].losesRequests["GetZoneGroupState"] = 1 }
        }
        toggle("Kitchen", on: remote)
        await remote.settle()
        XCTAssertEqual(home.players.map(\.state), ["STOPPED", "PLAYING", "STOPPED"])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Living Room"])
        XCTAssertEqual(remote.nowPlaying?.title, "Song 1")
        XCTAssertNotNil(remote.notice)
    }

    func testTheRoomThatPlaysIsCheckedAgainWhenTheOneThatWasToStayIsOff() async {
        let (home, remote) = await playingDownstairs()
        // Living Room drops out, which the app has not seen yet.
        home.join("Living Room", to: "Office")
        home.join("Office", to: "Kitchen")
        home.hidden = [home["Living Room"].id]
        home["Living Room"].losesRequests["GetZoneGroupState"] = 100
        toggle("Kitchen", on: remote)
        await remote.settle()
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Kitchen", "Office"])
        XCTAssertEqual(remote.nowPlaying?.title, "Song 1")
        XCTAssertNotNil(remote.notice)
    }

    func testTheRoomTheMusicMovedToIsCheckedWhenSonosDoesNotConfirmIt() async {
        let (home, remote) = await playingInTheKitchen()
        home["Kitchen"].afterAction = { [unowned home] _, action in
            if action == "BecomeCoordinatorOfStandaloneGroup" { home["Office"].losesRequests["GetZoneGroupState"] = 1 }
        }
        toggle("Office", "Kitchen", on: remote)
        await remote.settle()
        XCTAssertEqual(home.players.map(\.state), ["STOPPED", "STOPPED", "PLAYING"])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertEqual(remote.nowPlaying?.title, "Song 1")
        XCTAssertNotNil(remote.notice)
    }

    func testAPresetOfOtherRoomsLeavesTheMusicWhenItsRoomsAreSlowToGroup() async {
        let work = { (home: FixtureHousehold) in Preset(name: "Work", rooms: [home["Living Room"].id, home["Office"].id]) }
        // Tapped again, or one of its rooms unchecked, before the first attempt fails.
        for again in [true, false] {
            startAfresh()
            let (home, remote) = await playingInTheKitchen()
            home["Office"].faultsLeft = ["SetAVTransportURI": 1]
            home["Office"].setDelay(0.3, for: "SetAVTransportURI")
            remote.apply(work(home))
            await wait { home["Office"].update { $0.arrived.contains("SetAVTransportURI") } }
            XCTAssertTrue(remote.roomsBusy)
            if again { remote.apply(work(home)) } else { toggle("Office", on: remote) }
            await remote.settle()
            XCTAssertEqual(home.players.filter { $0.state == "PLAYING" }.map(\.name), ["Kitchen"])
            XCTAssertEqual(remote.selectedRooms.map(\.name), again ? ["Living Room", "Office"] : ["Living Room"])
            XCTAssertNil(remote.notice)
        }
    }

    func testTheMusicMovesWhenARequestIsLost() async {
        for action in ["GetTransportInfo", "GetMediaInfo", "describe"] {
            startAfresh()
            let (home, remote) = await playingInTheKitchen()
            home["Kitchen"].losesRequests[action] = 1
            toggle("Office", "Kitchen", on: remote)
            await remote.settle()
            XCTAssertEqual(home.players.map(\.state), ["STOPPED", "STOPPED", "PLAYING"], action)
            XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
            XCTAssertNil(remote.notice)
        }
    }

    func testARoomThatDoesNotSayWhetherItPlaysCanBeSwapped() async {
        let (home, remote) = await playingInTheKitchen()
        home["Kitchen"].losesRequests["GetTransportInfo"] = 2
        toggle("Office", "Kitchen", on: remote)
        await remote.settle()
        XCTAssertEqual(home.players.map(\.state), ["PAUSED_PLAYBACK", "STOPPED", "STOPPED"])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertEqual(remote.notice, "Sonos did not say whether the music could move to the rooms you checked, so it was not moved.")
    }

    func testMusicStartsInTheNextRoomWhenTheOneBeforeItIsGone() async {
        let (home, remote) = await playingInTheKitchen()
        // Unplugged, but Sonos still lists it.
        let kitchen = home["Kitchen"]
        for action in ["describe", "GetZoneGroupState", "GetTransportInfo", "GetMediaInfo", "Pause", "Stop", "BecomeCoordinatorOfStandaloneGroup"] {
            kitchen.losesRequests[action] = 1000
        }
        toggle("Office", "Kitchen", on: remote)
        remote.play(playlist)
        await remote.finishStarting()
        XCTAssertEqual(home["Office"].state, "PLAYING")
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertTrue(remote.notice?.hasPrefix("Sonos did not confirm that the music stopped.") == true)
    }

    func testNothingChangesWhenTheNextRoomDoesNotAnswer() async {
        let (home, remote) = await playingInTheKitchen()
        home["Office"].losesRequests["GetZoneGroupState"] = 2
        toggle("Office", "Kitchen", on: remote)
        await remote.settle()
        XCTAssertEqual(home.players.map(\.state), ["PLAYING", "STOPPED", "STOPPED"])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Kitchen"])
        XCTAssertNotNil(remote.notice)
    }

    func testTheMusicMovesWhenItIsOnlyBetweenSongs() async {
        let (home, remote) = await playingInTheKitchen()
        home["Kitchen"].state = "STOPPED"
        home["Kitchen"].setDelay(0.1, for: "GetTransportInfo")
        home["Kitchen"].afterAction = { player, action in
            if action == "GetTransportInfo" { player.state = "PLAYING" }
        }
        toggle("Office", "Kitchen", on: remote)
        await remote.settle()
        XCTAssertEqual(home.players.map(\.state), ["STOPPED", "STOPPED", "PLAYING"])
        XCTAssertNil(remote.notice)
    }

    func testAnyRoomThatStayedIsFollowedWhenAnotherIsOff() async {
        for off in ["Den", "Office"] {
            startAfresh()
            let home = FixtureHousehold([["Kitchen", "Den", "Office"]])
            home.playlists["pl.jazz"] = ["1", "2"]
            let remote = remote(home)
            await remote.refresh()
            toggle("Kitchen", on: remote)
            await remote.settle()
            for name in ["Den", "Office"] where !remote.selectedRooms.contains(where: { $0.name == name }) { toggle(name, on: remote) }
            remote.play(playlist)
            await remote.finishStarting()
            // Kitchen leaves, but the reading that would confirm it is lost, and then Sonos no longer lists one of the others.
            home["Kitchen"].afterAction = { [unowned home] _, action in
                guard action == "BecomeCoordinatorOfStandaloneGroup" else { return }
                home.join(off, to: "Kitchen")
                home.hidden = [home[off].id]
                for player in home.players where player.name != "Kitchen" { player.losesRequests["GetZoneGroupState"] = 1 }
            }
            toggle("Kitchen", on: remote)
            await remote.settle()
            let stays = off == "Den" ? "Office" : "Den"
            XCTAssertEqual(home[stays].state, "PLAYING")
            XCTAssertEqual(remote.selectedRooms.map(\.name), [stays])
            XCTAssertEqual(remote.nowPlaying?.title, "Song 1")
        }
    }

    func testTheLeaderCanBePausedWhenItIsNotKnownWhetherItLeft() async {
        for pause in [{ (remote: Remote) in remote.send(.pause) }, { $0.clearRooms() }] {
            startAfresh()
            let (home, remote) = await playingDownstairs()
            home["Kitchen"].losesRequests["BecomeCoordinatorOfStandaloneGroup"] = 1
            home["Kitchen"].setDelay(0.3, for: "BecomeCoordinatorOfStandaloneGroup")
            toggle("Kitchen", on: remote)
            await wait { home["Kitchen"].update { $0.arrived.contains("BecomeCoordinatorOfStandaloneGroup") } }
            XCTAssertTrue(remote.roomsBusy)
            for player in home.players { player.update { $0.losesRequests["GetZoneGroupState"] = 100 } }
            await remote.settle()
            XCTAssertEqual(home["Kitchen"].state, "PLAYING")
            pause(remote)
            await remote.settle()
            await wait { home["Kitchen"].update { $0.state } == "PAUSED_PLAYBACK" }
        }
    }

    func testSaysSoWhenTheMusicDoesNotArrive() async {
        let (home, remote) = await playingInTheKitchen()
        home["Kitchen"].afterAction = { [unowned home] _, action in
            if action == "BecomeCoordinatorOfStandaloneGroup" { home["Office"].state = "STOPPED" }
        }
        toggle("Office", "Kitchen", on: remote)
        await remote.settle()
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertEqual(remote.notice, "The music stopped as it moved to the rooms you checked. Start it again there.")
    }

    func testARoomThatIsGoneCanBeSwappedWhileSongsAreAddedToIt() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        let kitchen = home["Kitchen"]
        kitchen.delays["AddMultipleURIsToQueue"] = 0.05
        let remote = await remoteInTheKitchen(home, songs: long)
        remote.play(playlist)
        await wait { remote.loading != nil }
        playItsOwnMusic(home["Office"])
        kitchen.update { kitchen in
            for action in ["describe", "GetZoneGroupState", "GetTransportInfo", "GetMediaInfo", "Pause", "Stop", "BecomeCoordinatorOfStandaloneGroup"] {
                kitchen.losesRequests[action] = 1000
            }
        }
        toggle("Office", "Kitchen", on: remote)
        await remote.settle()
        XCTAssertEqual(home["Office"].state, "PLAYING")
        XCTAssertEqual(home["Office"].queue, ["9"])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertNotNil(remote.notice)
    }

    func testSaysTheRestWasNotAddedWhereTheMusicPlaysOn() async {
        let home = FixtureHousehold([["Kitchen"], ["Living Room"], ["Office"]])
        home["Kitchen"].delays["AddMultipleURIsToQueue"] = 0.05
        let remote = await remoteInTheKitchen(home, songs: long)
        toggle("Living Room", on: remote)
        remote.play(playlist)
        await wait { remote.loading != nil }
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Kitchen", "Living Room"])
        toggle("Kitchen", on: remote)
        remote.apply(Preset(name: "Work", rooms: [home["Office"].id]))
        await remote.settle()
        XCTAssertEqual(home["Living Room"].state, "PLAYING")
        XCTAssertEqual(remote.notice, "The rest of “Jazz” was not added.")
    }

    func testAPresetKeepsItsMusicWhenTheRoomBeforeIsTappedByMistake() async {
        let (home, remote) = await playingInTheKitchen()
        playItsOwnMusic(home["Office"])
        remote.apply(Preset(name: "Work", rooms: [home["Office"].id]))
        toggle("Kitchen", "Kitchen", on: remote)
        await remote.settle()
        XCTAssertEqual(home["Office"].queue, ["9"])
        XCTAssertEqual(home["Office"].state, "PLAYING")
        XCTAssertNotEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertNil(remote.notice)
    }

    func testAPresetWithTheRoomTheMusicIsMovingToTakesItOver() async {
        let (home, remote) = await playingInTheKitchen()
        toggle("Office", "Kitchen", on: remote)
        remote.apply(Preset(name: "Work", rooms: [home["Living Room"].id, home["Office"].id]))
        await remote.settle()
        XCTAssertEqual(home["Kitchen"].state, "STOPPED")
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Living Room", "Office"])
        XCTAssertEqual(remote.nowPlaying?.title, "Song 1")
        XCTAssertEqual(remote.nowPlaying?.isPlaying, true)
        XCTAssertNil(remote.notice)
    }

    func testTheMusicMovesWhenAnotherAppHasMadeAnotherRoomTheLeader() async {
        let (home, remote) = await playingDownstairs()
        // Kitchen hands its music to Living Room and joins it, which the app has not seen yet.
        home.join("Kitchen", to: "Office")
        home.join("Kitchen", to: "Living Room")
        XCTAssertEqual(home["Living Room"].state, "PLAYING")
        toggle("Office", "Living Room", "Kitchen", on: remote)
        await remote.settle()
        XCTAssertEqual(home.players.map(\.state), ["STOPPED", "STOPPED", "PLAYING"])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertNil(remote.notice)
    }

    func testARoomKeepsItsOwnMusicWhenTheOneBeforeItPlaysTheTV() async {
        let home = FixtureHousehold([["Den"], ["Office"]])
        home["Den"].source = "x-sonos-htastream:\(home["Den"].id):spdif"
        home["Den"].state = "PLAYING"
        home["Den"].faulting = ["Pause", "Stop"]
        let remote = remote(home)
        await remote.refresh()
        toggle("Den", on: remote)
        await remote.settle()
        playItsOwnMusic(home["Office"])
        toggle("Office", "Den", on: remote)
        await remote.settle()
        XCTAssertEqual(home.players.map(\.state), ["PLAYING", "PLAYING"])
        XCTAssertEqual(home["Office"].queue, ["9"])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertNil(remote.notice)
    }

    func testARoomCheckedAgainWhileItsMusicIsMovedStaysInTheGroup() async {
        let (home, remote) = await playingInTheKitchen()
        home["Office"].setDelay(0.5, for: "SetAVTransportURI")
        toggle("Office", "Kitchen", on: remote)
        await wait { home["Office"].update { $0.arrived.contains("SetAVTransportURI") } }
        XCTAssertTrue(remote.roomsBusy)
        toggle("Kitchen", on: remote)
        await remote.settle()
        XCTAssertEqual(home.layout, [["Kitchen", "Office"], ["Living Room"]])
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertFalse(home["Kitchen"].log.contains("BecomeCoordinatorOfStandaloneGroup"))
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Kitchen", "Office"])
        XCTAssertNil(remote.notice)
    }

    func testTheMusicMovesToAnotherRoomWhenTheFirstRefusesIt() async {
        let (home, remote) = await playingInTheKitchen()
        home["Office"].faulting = ["SetAVTransportURI"]
        home["Office"].setDelay(0.5, for: "SetAVTransportURI")
        toggle("Office", "Kitchen", on: remote)
        await wait { home["Office"].update { $0.arrived.contains("SetAVTransportURI") } }
        XCTAssertTrue(remote.roomsBusy)
        toggle("Living Room", "Office", on: remote)
        await remote.settle()
        XCTAssertEqual(home.players.filter { $0.state == "PLAYING" }.map(\.name), ["Living Room"])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Living Room"])
        XCTAssertNil(remote.notice)
    }

    func testARoomCheckedAgainAtOnceGoesOnPlaying() async {
        let (home, remote) = await playingDownstairs()
        toggle("Living Room", "Kitchen", "Kitchen", on: remote)
        await remote.settle()
        XCTAssertEqual(home.players.map(\.state), ["PLAYING", "STOPPED", "STOPPED"])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Kitchen"])
        XCTAssertNil(remote.notice)
    }

    func testRoomsCanBeSwappedWhileOthersAreStillBeingGrouped() async {
        // Living Room is still joining, or about to refuse to.
        for refuses in [false, true] {
            for (taps, playing) in [(["Kitchen", "Living Room", "Office"], nil), (["Office", "Living Room", "Kitchen"], "Office")] {
                startAfresh()
                let home = FixtureHousehold([["Kitchen"], ["Living Room"], ["Office"]])
                home.playlists["pl.jazz"] = ["1", "2"]
                let remote = remote(home)
                await remote.refresh()
                toggle("Kitchen", on: remote)
                remote.play(playlist)
                await remote.finishStarting()

                home["Living Room"].setDelay(0.5, for: "SetAVTransportURI")
                if refuses { home["Living Room"].faulting = ["SetAVTransportURI"] }
                remote.apply(Preset(name: "Downstairs", rooms: [home["Kitchen"].id, home["Living Room"].id]))
                await wait { home["Living Room"].update { $0.arrived.contains("SetAVTransportURI") } }
                XCTAssertTrue(remote.roomsBusy)
                for name in taps { toggle(name, on: remote) }
                await remote.settle()

                XCTAssertEqual(home.players.filter { $0.state == "PLAYING" }.map(\.name), [playing].compactMap { $0 }, "\(taps), refuses: \(refuses)")
                XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
                XCTAssertNil(remote.notice)
            }
        }
    }

    func testARoomUncheckedJustBeforeAPresetOfOtherRoomsStops() async {
        let (home, remote) = await playingDownstairs()
        toggle("Kitchen", on: remote)
        remote.apply(Preset(name: "Work", rooms: [home["Office"].id]))
        await remote.settle()
        // Only Kitchen was unchecked. A preset leaves the music of other rooms alone.
        XCTAssertEqual(home.players.map(\.state), ["STOPPED", "PLAYING", "STOPPED"])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertNil(remote.notice)
    }

    func testRoomsThatWereNotUncheckedPlayOnWhenTheirLeaderDoesNotLeave() async {
        let (home, remote) = await playingDownstairs()
        home["Kitchen"].losesRequests["BecomeCoordinatorOfStandaloneGroup"] = 1000
        toggle("Kitchen", on: remote)
        remote.apply(Preset(name: "Work", rooms: [home["Office"].id]))
        await remote.settle()
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertEqual(home.layout, [["Kitchen", "Living Room"], ["Office"]])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertTrue(remote.notice?.hasPrefix("Sonos did not confirm that the music stopped.") == true)
    }

    func testMusicStaysInRoomsThatWereNotUncheckedOneByOne() async {
        let (home, remote) = await playingDownstairs()
        remote.apply(Preset(name: "Work", rooms: [home["Office"].id]))
        toggle("Kitchen", "Kitchen", on: remote)
        await remote.settle()
        XCTAssertEqual(home.players.map(\.state), ["STOPPED", "PLAYING", "STOPPED"])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertNil(remote.notice)
    }

    func testARoomThatDoesNotAnswerCanBeUncheckedWithoutAWarning() async {
        let (home, remote) = await playingInTheKitchen()
        // Living Room is asleep, but Sonos still lists it.
        home["Living Room"].losesRequests = ["SetAVTransportURI": 1000, "Pause": 1000, "GetTransportInfo": 1000]
        home["Living Room"].setDelay(0.3, for: "SetAVTransportURI")
        remote.apply(Preset(name: "Downstairs", rooms: [home["Kitchen"].id, home["Living Room"].id]))
        await wait { home["Living Room"].update { $0.arrived.contains("SetAVTransportURI") } }
        toggle("Living Room", on: remote)
        await remote.settle()
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Kitchen"])
        XCTAssertNil(remote.notice)
    }

    func testTheMusicMovesAfterARoomWasTappedTwiceByMistake() async {
        let (home, remote) = await playingInTheKitchen()
        toggle("Kitchen", "Kitchen", "Office", "Kitchen", on: remote)
        await remote.settle()
        XCTAssertEqual(home.players.map(\.state), ["STOPPED", "STOPPED", "PLAYING"])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertNil(remote.notice)
    }

    func testPresetsTappedOneAfterTheOtherLeaveTheMusicWhereItIs() async {
        let (home, remote) = await playingInTheKitchen()
        let work = Preset(name: "Work", rooms: [home["Living Room"].id, home["Office"].id])
        home["Office"].faultsLeft = ["SetAVTransportURI": 1]
        home["Office"].setDelay(0.3, for: "SetAVTransportURI")
        remote.apply(work)
        await wait { home["Office"].update { $0.arrived.contains("SetAVTransportURI") } }
        remote.apply(Preset(name: "Everywhere", rooms: home.players.map(\.id)))
        remote.apply(work)
        await remote.settle()
        XCTAssertNotEqual(home["Living Room"].state, "PLAYING")
        XCTAssertTrue(home["Living Room"].queue.isEmpty)
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Living Room", "Office"])
        XCTAssertNil(remote.notice)
    }

    func testMusicThatStartsALittleLaterAfterItMovedIsNoNews() async {
        let (home, remote) = await playingInTheKitchen()
        var looks = 0
        home["Office"].afterAction = { player, action in
            guard action == "GetTransportInfo" else { return }
            looks += 1
            if looks == 4 { player.state = "PLAYING" }
        }
        home["Kitchen"].afterAction = { [unowned home] _, action in
            if action == "BecomeCoordinatorOfStandaloneGroup" { home["Office"].state = "STOPPED" }
        }
        toggle("Office", "Kitchen", on: remote)
        await remote.settle()
        XCTAssertEqual(home["Office"].state, "PLAYING")
        XCTAssertNil(remote.notice)
    }

    func testRoomsThatPlayOnAreCheckedAgainWhenAPresetOfOthersFails() async {
        for name in ["Living Room", "Kitchen"] {
            startAfresh()
            let (home, remote) = await playingDownstairs()
            home["Office"].losesRequests["GetZoneGroupState"] = 2
            toggle(name, on: remote)
            remote.apply(Preset(name: "Work", rooms: [home["Office"].id]))
            await remote.settle()
            let other = name == "Kitchen" ? "Living Room" : "Kitchen"
            XCTAssertEqual(home.players.filter { $0.state == "PLAYING" }.map(\.name), [other])
            XCTAssertEqual(remote.selectedRooms.map(\.name), [other])
            XCTAssertEqual(remote.nowPlaying?.title, "Song 1")
            XCTAssertNotNil(remote.notice)
        }
    }

    func testRoomsAPresetLeavesOutStopWhenTheMusicCannotMoveToItsRooms() async {
        let home = FixtureHousehold([["Den", "Kitchen"], ["Office"]])
        home["Den"].source = "x-sonos-htastream:\(home["Den"].id):spdif"
        home["Den"].state = "PLAYING"
        home["Den"].faulting = ["Pause", "Stop"]
        let remote = remote(home)
        await remote.refresh()
        toggle("Den", "Kitchen", on: remote)
        await remote.settle()
        toggle("Office", on: remote)
        remote.apply(Preset(name: "Work", rooms: [home["Office"].id]))
        await remote.settle()
        // The TV plays on, without Kitchen.
        XCTAssertEqual(home.layout, [["Den"], ["Kitchen"], ["Office"]])
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertNil(remote.notice)
    }

    func testALostReplyDoesNotCostARoomItsOwnMusic() async {
        for tv in [false, true] {
            for (name, action) in [("Office", "GetZoneGroupState"), ("Kitchen", "GetMediaInfo")] {
                startAfresh()
                let home = FixtureHousehold([["Kitchen"], ["Office"]])
                let remote = remote(home)
                await remote.refresh()
                toggle("Kitchen", on: remote)
                await remote.settle()
                if tv {
                    home["Kitchen"].source = "x-sonos-htastream:\(home["Kitchen"].id):spdif"
                    home["Kitchen"].state = "PLAYING"
                }
                playItsOwnMusic(home["Office"])
                home[name].losesRequests[action] = 1
                toggle("Office", "Kitchen", on: remote)
                await remote.settle()
                XCTAssertEqual(home["Office"].state, "PLAYING", "\(action), TV: \(tv)")
                XCTAssertEqual(home["Office"].queue, ["9"])
            }
        }
    }

    func testARoomKeepsItsOwnMusicWhenTheOneBeforeItHasNone() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        let remote = remote(home)
        await remote.refresh()
        toggle("Kitchen", on: remote)
        await remote.settle()
        playItsOwnMusic(home["Office"])
        toggle("Office", "Kitchen", on: remote)
        await remote.settle()
        XCTAssertEqual(home["Office"].state, "PLAYING")
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        XCTAssertEqual(remote.nowPlaying?.title, "Song 9")
        XCTAssertNil(remote.notice)
    }

    func testARoomTappedByMistakeKeepsItsMusic() async {
        let home = FixtureHousehold([["Kitchen"], ["Living Room"], ["Office"]])
        playItsOwnMusic(home["Office"])
        let remote = remote(home)
        await remote.refresh()
        toggle("Office", "Office", "Kitchen", on: remote)
        await remote.settle()
        XCTAssertEqual(home["Office"].state, "PLAYING")
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Kitchen"])
        XCTAssertNil(remote.notice)
    }

    func testClearForgetsThePresetChosenBefore() async throws {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        let downstairs = Preset(name: "Downstairs", rooms: [home["Kitchen"].id, "RINCON_OFF"])
        let kitchen = Preset(name: "Kitchen only", rooms: [home["Kitchen"].id])
        defaults.set(try JSONEncoder().encode([downstairs, kitchen]), forKey: "remote.presets")
        let remote = remote(home)
        await remote.refresh()
        for clear in [{ remote.clearRooms() }, { remote.toggle(self.room("Kitchen", remote)) }] {
            remote.apply(downstairs)
            XCTAssertEqual(remote.activePreset, downstairs.id)
            await remote.settle()
            clear()
            await remote.settle()
            remote.toggle(room("Kitchen", remote))
            XCTAssertEqual(remote.activePreset, kitchen.id)
            await remote.settle()
        }
    }

    func testTheScreenIsToldWhenTheRoomsAreNoLongerBusy() async {
        let home = FixtureHousehold([["Kitchen"]])
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        XCTAssertTrue(remote.roomsBusy)
        let told = expectation(description: "The end of the work is observed")
        @MainActor func watch() {
            let busy = withObservationTracking { remote.roomsBusy } onChange: { Task { @MainActor in watch() } }
            if !busy { told.fulfill() }
        }
        watch()
        await remote.settle()
        await fulfillment(of: [told], timeout: 2)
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

    func testPlayingLeavesOnlyTheCheckedRoomsOnTheScreen() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        home.playlists["pl.jazz"] = ["1", "2"]
        let remote = remote(home)
        await remote.refresh()
        remote.showsAllRooms = true
        // Without a room nothing plays, and the listener has yet to choose one.
        remote.play(playlist)
        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        XCTAssertTrue(remote.showsAllRooms)
        remote.notice = nil

        remote.toggle(room("Kitchen", remote))
        XCTAssertTrue(remote.showsAllRooms)
        remote.play(playlist)
        XCTAssertFalse(remote.showsAllRooms)
        await remote.finishStarting()

        // The player bar's button counts when it plays, not when it pauses.
        remote.showsAllRooms = true
        remote.togglePlayback()
        XCTAssertEqual(remote.nowPlaying?.isPlaying, false)
        XCTAssertTrue(remote.showsAllRooms)
        remote.togglePlayback()
        XCTAssertEqual(remote.nowPlaying?.isPlaying, true)
        XCTAssertFalse(remote.showsAllRooms)

        let lookups = SongLookups()
        remote.songStation = stationLookup(lookups)
        remote.showsAllRooms = true
        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        XCTAssertFalse(remote.showsAllRooms)
        await remote.finishStarting()
        XCTAssertNil(remote.notice)
    }

    func testTheVolumeMovesInStepsAndStopsAtTheEnds() async {
        let home = FixtureHousehold([["Dining Room"]])
        home["Dining Room"].volume = 2
        let remote = remote(home)
        let id = home["Dining Room"].id
        await remote.refresh()
        // Nothing is known yet of how loud a room is that is not checked.
        remote.stepVolume(by: 1, for: id)
        XCTAssertNil(remote.volumes[id])

        remote.toggle(room("Dining Room", remote))
        await remote.settle()
        XCTAssertEqual(remote.volumes[id], 2)
        for _ in 0..<3 { remote.stepVolume(by: -1, for: id) }
        XCTAssertEqual(remote.volumes[id], 0)
        await remote.settle()
        XCTAssertEqual(home["Dining Room"].volume, 0)
        for _ in 0..<2 { remote.stepVolume(by: 1, for: id) }
        await remote.settle()
        XCTAssertEqual(home["Dining Room"].volume, 2)
        remote.setVolume(100, for: id)
        remote.stepVolume(by: 1, for: id)
        XCTAssertEqual(remote.volumes[id], 100)
    }

    func testAStepStartsFromTheVolumeTheRoomHasAndNotTheOneShown() async {
        let home = FixtureHousehold([["Dining Room"], ["Office"]])
        let dining = home["Dining Room"], id = dining.id
        dining.volume = 45
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Dining Room", remote))
        await remote.settle()
        XCTAssertEqual(remote.volumes[id], 45)

        // Turned down on the speaker, and the app has not read it since.
        dining.update { $0.volume = 10 }
        remote.stepVolume(by: 1, for: id)
        await remote.settle()
        XCTAssertEqual(dining.volume, 11)
        XCTAssertEqual(remote.volumes[id], 11)

        // Turned down while the room was not checked.
        remote.toggle(room("Office", remote))
        remote.toggle(room("Dining Room", remote))
        await remote.settle()
        dining.update { $0.volume = 5 }
        remote.toggle(room("Dining Room", remote))
        remote.stepVolume(by: -1, for: id)
        await remote.settle()
        XCTAssertEqual(dining.volume, 4)
        XCTAssertEqual(remote.volumes[id], 4)
    }

    func testAStepAfterTheGroupVolumeMovedStartsFromThere() async {
        let home = FixtureHousehold([["Dining Room", "Kitchen"]])
        let dining = home["Dining Room"], id = dining.id
        dining.volume = 40
        // The group volume moves every room's own.
        for player in home.players {
            player.afterAction = { _, action in if action == "SetGroupVolume" { dining.volume = 15 } }
        }
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Dining Room", remote))
        await remote.settle()
        remote.toggle(room("Kitchen", remote))
        await remote.settle()
        XCTAssertEqual(remote.volumes[id], 40)

        remote.stepVolume(by: 1, for: id)
        await remote.settle()
        XCTAssertEqual(dining.volume, 41)
        remote.beginGroupVolume()
        remote.setGroupVolume(12)
        await remote.settle()
        // The slider shows it at once, although the room was changed by itself just before.
        XCTAssertEqual(remote.volumes[id], 15)
        remote.stepVolume(by: 1, for: id)
        await remote.settle()
        XCTAssertEqual(dining.volume, 16)
        XCTAssertEqual(remote.volumes[id], 16)
    }

    func testStepsAndTheSliderCountInTheOrderTheyWereUsed() async {
        let home = FixtureHousehold([["Dining Room"]])
        let dining = home["Dining Room"], id = dining.id
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Dining Room", remote))
        await remote.settle()
        dining.update { $0.log = [] }

        // Steps the speaker has not been asked for yet go as one.
        for _ in 0..<5 { remote.stepVolume(by: 1, for: id) }
        await remote.settle()
        XCTAssertEqual(dining.volume, 25)
        XCTAssertEqual(dining.log.filter { $0.hasSuffix("Volume") }.count, 1)

        remote.stepVolume(by: 1, for: id)
        remote.setVolume(60, for: id)
        remote.stepVolume(by: -1, for: id)
        remote.stepVolume(by: -1, for: id)
        XCTAssertEqual(remote.volumes[id], 58)
        await remote.settle()
        XCTAssertEqual(dining.volume, 58)
        XCTAssertEqual(remote.volumes[id], 58)

        // More steps while the speaker takes its time.
        dining.setDelay(0.1, for: "SetRelativeVolume")
        remote.stepVolume(by: 1, for: id)
        try? await Task.sleep(for: .milliseconds(50))
        remote.stepVolume(by: 1, for: id)
        remote.stepVolume(by: 1, for: id)
        XCTAssertEqual(remote.volumes[id], 61)
        await remote.settle()
        XCTAssertEqual(dining.volume, 61)
        XCTAssertEqual(remote.volumes[id], 61)
    }

    func testAStepThatGotLostIsNotSentAgain() async {
        let home = FixtureHousehold([["Dining Room"]])
        let dining = home["Dining Room"], id = dining.id
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Dining Room", remote))
        await remote.settle()
        dining.update { $0.losesRequests["SetRelativeVolume"] = 1 }
        remote.stepVolume(by: 1, for: id)
        await remote.settle()
        XCTAssertEqual(dining.volume, 20)
        await remote.refresh()
        XCTAssertEqual(remote.volumes[id], 20)
        remote.stepVolume(by: 1, for: id)
        await remote.settle()
        XCTAssertEqual(dining.volume, 21)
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
        remote.songs = { [weak remote] _ in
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

        XCTAssertTrue(home.players.allSatisfy { $0.requested.isEmpty && $0.log.isEmpty && $0.queue.isEmpty })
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

    // MARK: Albums and songs

    private let album = SavedItem(id: "268443092", kind: .album, appleIDs: ["268443092", "library-album:-42"], title: "Kind of Blue",
                                  subtitle: "Album · Miles Davis", artwork: nil)
    private let song = SavedItem(id: "268443131", kind: .song, appleIDs: ["268443131", "i.AbC"], title: "Blue in Green",
                                 subtitle: "Song · Miles Davis", artwork: nil)

    func testPlaysASavedAlbumAndSongInTheCheckedRooms() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        home.playlists["268443092"] = ["1", "2", "3"]
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.toggle(room("Office", remote))
        remote.play(album)
        await remote.finishStarting()
        XCTAssertEqual(home.layout, [["Kitchen", "Office"]])
        XCTAssertEqual(home["Kitchen"].queue, ["1", "2", "3"])
        // The number the album has on this iPhone is not for Sonos.
        XCTAssertEqual(home["Kitchen"].requested.map(\.uri), ["x-rincon-cpcontainer:1004206calbum%3a268443092"])
        XCTAssertEqual(remote.nowPlaying?.title, "Song 1")

        remote.play(album, order: .reversed)
        await remote.finishStarting()
        XCTAssertEqual(home["Kitchen"].queue, ["3", "2", "1"])

        remote.play(song)
        XCTAssertEqual(remote.starting, song.id)
        await remote.finishStarting()
        XCTAssertEqual(home["Kitchen"].queue, ["268443131"])
        XCTAssertEqual(remote.nowPlaying?.title, "Song 268443131")
        XCTAssertEqual(remote.nowPlaying?.isPlaying, true)
        XCTAssertNil(remote.starting)
        XCTAssertNil(remote.notice)
    }

    func testPlaysAnAlbumOnlyThisIPhoneKnowsByItsSongs() async {
        let home = FixtureHousehold([["Kitchen"]])
        let mine = SavedItem(id: "library-album:-42", kind: .album, appleIDs: ["library-album:-42"], title: "Mine", subtitle: "Album", artwork: nil)
        let remote = remote(home)
        remote.songs = { item in
            XCTAssertEqual(item.id, "library-album:-42")
            return [ApplePlaylistTrack(identifiers: ["10"], title: "One"), ApplePlaylistTrack(identifiers: [], title: "Two"),
                    ApplePlaylistTrack(identifiers: ["i.12"], title: "Three")]
        }
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.play(mine)
        await remote.finishStarting()
        XCTAssertEqual(home["Kitchen"].queue, ["10", "i.12"])
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertEqual(remote.notice, "2 songs are playing. 1 song was left out because Sonos or Apple Music could not find it: “Two”.")
    }

    func testReportsASongSonosCannotPlay() async {
        let home = FixtureHousehold([["Kitchen"]])
        home.refusedSongs = ["268443131", "i.AbC"]
        home["Kitchen"].queue = ["1"]
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.play(song)
        await remote.finishStarting()
        XCTAssertEqual(remote.notice, "Sonos could not open “Blue in Green” (error 800). Check that the song plays in the Sonos app.")
        XCTAssertNil(remote.starting)
        XCTAssertEqual(home["Kitchen"].queue, ["1"])
    }

    func testTellsTheIDsOfAnAlbumApart() {
        XCTAssertEqual(PlaylistSongs.albumIDs([], own: "268443092", inLibrary: false), ["268443092"])
        XCTAssertEqual(PlaylistSongs.albumIDs(["268443092"], own: "l.AbC", inLibrary: false), ["268443092", "l.AbC"])
        // The number of an album on this iPhone is no catalog ID, whichever way it is written.
        XCTAssertEqual(PlaylistSongs.albumIDs(["-42", "18446744073709551574"], own: "-42", inLibrary: true), ["library-album:-42"])
        XCTAssertEqual(PlaylistSongs.albumIDs(["l.AbC", "268443092", "4815162342"], own: "4815162342", inLibrary: true),
                       ["268443092", "l.AbC", "library-album:4815162342"])
        XCTAssertEqual(PlaylistSongs.albumIDs([], own: "l.AbC", inLibrary: true), ["l.AbC"])
    }

    /// Albums as Apple Music's API describes them, read by MusicKit.
    private func albumIDs(_ json: String) throws -> [String] {
        PlaylistSongs.identifiers(try JSONDecoder().decode(Album.self, from: Data(json.utf8)))
    }

    func testANumberOnlyThisIPhoneKnowsIsNeverACatalogID() throws {
        func album(_ id: String, _ parameters: String) -> String {
            #"{"id":"\#(id)","type":"library-albums","attributes":{"name":"Mine","artistName":"Me","trackCount":1,"playParams":\#(parameters)}}"#
        }
        let catalog = #"{"id":"268443092","kind":"album"}"#
        XCTAssertEqual(try albumIDs(album("268443092", catalog)), ["268443092"])
        let library = #"{"id":"l.AbC","kind":"album","isLibrary":true,"catalogId":"268443092"}"#
        XCTAssertEqual(try albumIDs(album("l.AbC", library)), ["268443092", "l.AbC"])
        // The play parameters say it is from the library, wherever it was found, and can hold the number twice.
        let local = #"{"id":"4815162342","kind":"album","isLibrary":true,"libraryId":"4815162343"}"#
        XCTAssertEqual(try albumIDs(album("4815162342", local)), ["library-album:4815162342"])
    }

    func testTheNumberOfALibrarySongIsNeverACatalogID() async throws {
        func ids(_ parameters: String) async throws -> Set<String> {
            let json = #"{"id":"4815162342","type":"library-songs","attributes":{"name":"Mine","artistName":"Me","playParams":\#(parameters)}}"#
            return await PlaylistSongs.identifiers(of: [try JSONDecoder().decode(Song.self, from: Data(json.utf8))])[0]
        }
        let marked = try await ids(#"{"id":"4815162342","kind":"song","isLibrary":true,"catalogId":"268443131"}"#)
        XCTAssertEqual(marked, ["268443131"])
        let unmarked = try await ids(#"{"id":"4815162342","kind":"song"}"#)
        XCTAssertEqual(unmarked, [])
        let numbered = try await ids(#"{"id":"i.AbC","kind":"song","isLibrary":true,"libraryId":"4815162342"}"#)
        XCTAssertEqual(numbered, ["i.AbC"])
    }

    func testACatalogSongThatDoesNotStreamHasNoIDForSonos() throws {
        func ids(_ parameters: String) throws -> Set<String> {
            let json = #"{"id":"268443131","type":"songs","attributes":{"name":"Blue in Green","artistName":"Miles Davis","url":"https://music.apple.com/us/album/blue-in-green/268443092?i=268443131"\#(parameters)}}"#
            return PlaylistSongs.identifiers(ofCatalogSong: try JSONDecoder().decode(Song.self, from: Data(json.utf8)))
        }
        XCTAssertEqual(try ids(#","playParams":{"id":"268443131","kind":"song"}"#), ["268443131"])
        XCTAssertEqual(try ids(""), [])
    }

    /// MusicKit ends the app when asked for the songs of a catalog playlist beyond the first 100, so the app asks for each page.
    func testReadsAPlaylistOfMoreThan100SongsPageByPage() async throws {
        func page(_ numbers: Range<Int>, next: Bool) -> Data {
            let songs = numbers.map { #"{"id":"\#($0)","type":"songs","attributes":{"name":"Song \#($0)","artistName":"Me","playParams":{"id":"\#($0)","kind":"song"}}}"# }
            return Data(#"{"data":[\#(songs.joined(separator: ","))]\#(next ? #","next":"/v1/more""# : "")}"#.utf8)
        }
        var asked: [String] = []
        let tracks = try await PlaylistSongs.listedTracks("catalog/us/playlists/pl.abc") { url in
            asked.append(url.absoluteString)
            return asked.count == 1 ? page(1001..<1101, next: true) : page(1101..<1107, next: false)
        }
        XCTAssertEqual(tracks.map(\.title), (1001..<1107).map { "Song \($0)" })
        XCTAssertEqual(asked, ["0", "100"].map { "https://api.music.apple.com/v1/catalog/us/playlists/pl.abc/tracks?limit=100&offset=\($0)" })
        do {
            _ = try await PlaylistSongs.listedTracks("catalog/us/playlists/pl.abc") { _ in page(0..<0, next: true) }
            XCTFail("Some of the songs never came")
        } catch { XCTAssertEqual(error.localizedDescription, "Apple Music returned only some of the songs.") }
    }

    func testReadsTheSongsOfAnAlbumFromTheMostCompleteList() async throws {
        let item = SavedItem(id: "268443092", kind: .album, appleIDs: ["268443092", "l.AbC", "library-album:-42"], title: "Mine", subtitle: "Album", artwork: nil)
        let one = ApplePlaylistTrack(identifiers: ["1"], title: "One"), two = ApplePlaylistTrack(identifiers: ["2"], title: "Two")
        let unknown = ApplePlaylistTrack(identifiers: [], title: "One")
        func titles(_ lists: [String: [ApplePlaylistTrack]]) async throws -> [String] {
            try await PlaylistSongs.albumTracks(item) { id in
                guard let list = lists[id] else { throw SonosError("Nothing for \(id)") }
                return list
            }.map(\.title)
        }
        // The library may have only some of the album's songs.
        let whole = try await titles(["268443092": [one, two], "library-album:-42": [one]])
        XCTAssertEqual(whole, ["One", "Two"])
        // A list whose songs Sonos cannot be asked for is of no use while another ID is left.
        let named = try await titles(["268443092": [unknown], "library-album:-42": [two]])
        XCTAssertEqual(named, ["Two"])
        // Most of the album has left the catalog, but not the library.
        let kept = try await titles(["268443092": [one, unknown, unknown], "library-album:-42": [two, one]])
        XCTAssertEqual(kept, ["Two", "One"])
        let unnamed = try await titles(["library-album:-42": [unknown]])
        XCTAssertEqual(unnamed, ["One"])
        do {
            _ = try await titles([:])
            XCTFail("There was nothing to read")
        } catch {}
    }

    func testASongIsKeptByTheIDsSonosKnows() {
        func ids(_ identifiers: Set<String>) -> [String]? {
            SongChoice.item(identifiers: identifiers, title: "Blue in Green", artist: "Miles Davis", artwork: nil)?.appleIDs
        }
        XCTAssertEqual(ids(["i.AbC", "268443131"]), ["268443131", "i.AbC"])
        XCTAssertEqual(ids(["i.AbC"]), ["i.AbC"])
        XCTAssertNil(ids([]))
        XCTAssertNil(ids(["268443131", "300865222"]))
        XCTAssertEqual(SongChoice.item(identifiers: ["1"], title: "Blue", artist: "", artwork: nil)?.subtitle, "Song")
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

    // MARK: Long playlists

    /// More songs than Sonos is asked to add in one request.
    private let long = (1000..<(1010 + Speaker.wholePlaylistLimit)).map(String.init)

    private nonisolated static func tracks(_ ids: [String]) -> [ApplePlaylistTrack] {
        ids.map { ApplePlaylistTrack(identifiers: [$0], title: "Song \($0)") }
    }

    /// A remote playing in the kitchen that has `songs` to play Jazz from.
    private func remoteInTheKitchen(_ home: FixtureHousehold, songs: [String]) async -> Remote {
        let remote = remote(home)
        remote.songs = { _ in Self.tracks(songs) }
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        await remote.settle()
        return remote
    }

    /// Waits for `condition`, for five seconds at most.
    private func wait(for condition: () -> Bool, line: UInt = #line) async {
        for _ in 0..<1000 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), line: line)
    }

    func testALongPlaylistPlaysWhileItsOtherSongsAreAdded() async {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.delays["AddMultipleURIsToQueue"] = 0.005
        let remote = await remoteInTheKitchen(home, songs: long)

        remote.play(playlist, order: .reversed)
        XCTAssertNil(remote.loading)
        await wait { remote.nowPlaying?.title == "Song \(long.last!)" }
        XCTAssertEqual(remote.starting, playlist.id)
        XCTAssertTrue(remote.loading?.hasPrefix("Playing · ") == true && remote.loading?.hasSuffix(" of 210 ready") == true, remote.loading ?? "nil")
        await remote.finishStarting()

        XCTAssertEqual(kitchen.queue, long.reversed())
        XCTAssertNil(remote.starting)
        XCTAssertNil(remote.loading)
        XCTAssertNil(remote.notice)
    }

    func testAShortPlaylistPlaysInTheOrderChosen() async {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["pl.jazz"] = ["1", "2", "3"]
        let remote = await remoteInTheKitchen(home, songs: ["1", "2", "3"])
        remote.play(playlist, order: .reversed)
        await remote.finishStarting()
        XCTAssertEqual(home["Kitchen"].queue, ["3", "2", "1"])
        XCTAssertEqual(remote.nowPlaying?.title, "Song 3")
        remote.play(playlist, order: .shuffled)
        await remote.finishStarting()
        XCTAssertEqual(home["Kitchen"].playMode, "SHUFFLE_NOREPEAT")
        remote.play(playlist)
        await remote.finishStarting()
        XCTAssertEqual(home["Kitchen"].queue, ["1", "2", "3"])
        XCTAssertEqual(home["Kitchen"].playMode, "NORMAL")
        XCTAssertNil(remote.notice)
    }

    func testAFewSongsMissingFromALongPlaylistAreNoNews() async {
        for (missing, isNews) in [(3, false), (9, true)] {
            startAfresh()
            let home = FixtureHousehold([["Kitchen"]])
            let remote = await remoteInTheKitchen(home, songs: long)
            let songs = Self.tracks(long)
            remote.songs = { _ in songs + (0..<missing).map { ApplePlaylistTrack(identifiers: [], title: "Gone \($0)") } }
            remote.play(playlist)
            await remote.finishStarting()
            XCTAssertEqual(home["Kitchen"].queue, long)
            XCTAssertEqual(remote.notice != nil, isNews, remote.notice ?? "nil")
        }
    }

    func testUncheckingRoomsWhileSongsAreAddedStopsAdding() async {
        let left = "The rest of “Jazz” was not added, because the room it was playing in left the group."
        // The room's queue empties as it leaves. When the speakers are slow to report the group, that shows first.
        for (layout, reading, message) in [([["Kitchen"]], 0, nil), ([["Kitchen", "Office"]], 0, left), ([["Kitchen", "Office"]], 0.1, left)]
            as [([[String]], Double, String?)] {
            startAfresh()
            let home = FixtureHousehold(layout)
            let kitchen = home["Kitchen"]
            kitchen.delays["AddMultipleURIsToQueue"] = 0.01
            let remote = remote(home)
            remote.songs = { [long] _ in Self.tracks(long) }
            await remote.refresh()
            for room in remote.rooms { remote.toggle(room) }
            await remote.settle()
            remote.play(playlist)
            await wait { remote.loading != nil }

            // The leader goes. Without another room, its music just stops.
            for player in home.players { player.setDelay(reading, for: "GetZoneGroupState") }
            remote.toggle(room("Kitchen", remote))
            await remote.settle()
            await wait { remote.starting == nil }

            let added = kitchen.update { $0.songsAdded }
            XCTAssertLessThan(added, long.count)
            XCTAssertEqual(remote.notice, message)
            XCTAssertNil(remote.loading)
        }
    }

    func testRoomsCanChangeUntilAReversedPlaylistIsSeenToPlay() async {
        // Its last song cannot play. All songs are in their place by the time the app sees that and goes on.
        for leaderLeaves in [false, true] {
            startAfresh()
            let home = FixtureHousehold([["Kitchen"], ["Office"]])
            home.playlists["pl.jazz"] = ["1", "2", "3"]
            home.unplayableSongs = ["3"]
            let kitchen = home["Kitchen"]
            let remote = await remoteInTheKitchen(home, songs: ["1", "2", "3"])
            if leaderLeaves {
                remote.toggle(room("Office", remote))
                await remote.settle()
            }
            remote.play(playlist, order: .reversed)
            await wait { kitchen.update { $0.queue } == ["3", "2", "1"] }
            try? await Task.sleep(for: .milliseconds(100))
            // The row does not go back to “Starting…”.
            XCTAssertEqual(remote.loading, "Playing")
            remote.toggle(room(leaderLeaves ? "Kitchen" : "Office", remote))
            await remote.finishStarting()
            await remote.settle()
            XCTAssertNil(remote.starting)
            XCTAssertNil(remote.loading)
            // No song was left to add when the room left.
            XCTAssertNil(remote.notice)
            guard !leaderLeaves else { continue }
            XCTAssertEqual(home.layout, [["Kitchen", "Office"]])
            XCTAssertEqual(kitchen.state, "PLAYING")
            XCTAssertEqual(kitchen.track, 2)
        }
    }

    func testSaysTheGroupChangedWhenAnotherAppRegroupsTheLeaderBeforeTheMusic() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        let remote = remote(home)
        await remote.refresh()
        let kitchen = room("Kitchen", remote), office = room("Office", remote)
        let session = home.session()
        remote.toggle(kitchen)
        remote.songs = { [weak remote, long] _ in
            try await Speaker.connect(kitchen.location, session: session).join(coordinator: office)
            await remote?.refresh()
            return Self.tracks(long)
        }
        remote.play(playlist)
        await remote.finishStarting()
        XCTAssertEqual(remote.notice, "The Sonos group changed. Check the rooms and try again.")
        XCTAssertNil(remote.starting)
        XCTAssertTrue(home.players.allSatisfy { $0.requested.isEmpty })
    }

    func testStopsAddingSongsWhenAnotherAppRegroupsTheLeader() async throws {
        for joins in [false, true] {
            startAfresh()
            let home = FixtureHousehold([["Kitchen", "Office"], ["Patio"]])
            let kitchen = home["Kitchen"]
            kitchen.delays["AddMultipleURIsToQueue"] = 0.01
            let remote = remote(home)
            remote.songs = { [long] _ in Self.tracks(long) }
            await remote.refresh()
            let patio = room("Patio", remote)
            remote.toggle(room("Kitchen", remote))
            remote.toggle(room("Office", remote))
            await remote.settle()
            remote.play(playlist)
            await wait { remote.loading != nil }

            let speaker = try await home.speaker("Kitchen")
            if joins { try await speaker.join(coordinator: patio) } else { try await speaker.leaveGroup() }
            await remote.refresh()
            await wait { remote.starting == nil }

            let added = kitchen.update { $0.songsAdded }
            XCTAssertLessThan(added, long.count, "joins: \(joins)")
            // The listener did that elsewhere, and needs no telling.
            XCTAssertNil(remote.notice, "joins: \(joins)")
        }
    }

    // MARK: Song lists

    /// Counts how often a playlist's songs are read, and answers with what it is set to.
    private final class Library: @unchecked Sendable {
        private let lock = NSLock()
        private var reads: [String] = []
        private var answer: [ApplePlaylistTrack] = []
        private var delay = Duration.zero
        var read: [String] { lock.withLock { reads } }
        func set(_ ids: [String], delay: Duration = .zero) { lock.withLock { answer = RemoteTests.tracks(ids); self.delay = delay } }
        @Sendable func songs(_ item: SavedItem) async throws -> [ApplePlaylistTrack] {
            let (songs, delay) = lock.withLock { reads.append(item.id); return (answer, self.delay) }
            try await Task.sleep(for: delay)
            return songs
        }
    }

    private func titles(_ lists: SongLists, _ library: Library) async throws -> [String] {
        try await lists.songs(of: playlist, read: library.songs).map(\.title)
    }

    func testALengthTheEarlierAppKeptIsStillOfUse() async {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["pl.jazz"] = ["1", "2", "3"]
        defaults.set(["pl.jazz": 3], forKey: "remote.playlistLengths")
        let library = Library()
        library.set(["1", "2", "3"], delay: .seconds(30))
        let remote = await remoteInTheKitchen(home, songs: [])
        remote.songs = library.songs
        remote.play(playlist)
        await remote.finishStarting()
        XCTAssertEqual(home["Kitchen"].queue, ["1", "2", "3"])
        XCTAssertEqual(library.read, [])
        XCTAssertNil(remote.notice)
    }

    func testAShortPlaylistStartsWithoutWaitingForItsSongs() async {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["pl.jazz"] = ["1", "2", "3"]
        let library = Library()
        library.set(["1", "2", "3"])
        let remote = await remoteInTheKitchen(home, songs: [])
        remote.songs = library.songs
        remote.play(playlist)
        await remote.finishStarting()
        XCTAssertEqual(library.read.count, 1)

        // Its length is known now, so Sonos is asked at once.
        library.set(["1", "2", "3"], delay: .seconds(30))
        remote.play(playlist, order: .reversed)
        await remote.finishStarting()
        XCTAssertEqual(home["Kitchen"].queue, ["3", "2", "1"])
        XCTAssertEqual(library.read.count, 1)
        XCTAssertNil(remote.notice)
    }

    func testTheLengthSonosFindsIsKeptWhenSongsCannotBeRead() async {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["pl.jazz"] = ["1", "2", "3"]
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.play(playlist)
        await remote.finishStarting()
        let lists = SongLists(file: songFile)
        let length = await lists.length(of: playlist)
        XCTAssertEqual(length, 3)
        // It is no list to play from.
        let library = Library()
        library.set(["1", "2"])
        let songs = try? await titles(lists, library)
        XCTAssertEqual(songs, ["Song 1", "Song 2"])
    }

    func testSongListsAreReadAheadAndKept() async throws {
        let library = Library()
        library.set(long)
        let expected = Self.tracks(long).map(\.title)
        let lists = SongLists(file: songFile, patience: .milliseconds(50))
        await lists.refresh([playlist], read: library.songs)
        let first = try await titles(lists, library)
        XCTAssertEqual(first, expected)
        // Read once: a list this new is not read again, not even after the app has been closed.
        let later = SongLists(file: songFile, patience: .milliseconds(50))
        await later.refresh([playlist], read: library.songs)
        let second = try await titles(later, library)
        XCTAssertEqual(second, expected)
        XCTAssertEqual(library.read, [playlist.id])

        // A playlist that is no longer among those played last is forgotten.
        await later.refresh([], read: library.songs)
        _ = try await titles(later, library)
        XCTAssertEqual(library.read, [playlist.id, playlist.id])
    }

    func testAnOldSongListIsPlayedOnlyWhenTheNewOneIsSlowToCome() async throws {
        let library = Library()
        library.set(long)
        func keepAnOldList() async throws {
            await SongLists(file: songFile).refresh([playlist], read: library.songs)
            // Dates are stored as seconds. An hour earlier will do.
            let text = try String(contentsOf: songFile, encoding: .utf8)
            let old = try XCTUnwrap(text.firstMatch(of: /"read":(\d+)/))
            try text.replacingOccurrences(of: "\"read\":\(old.1)", with: "\"read\":\(Int(old.1)! - 3600)").write(to: songFile, atomically: true, encoding: .utf8)
        }
        try await keepAnOldList()
        library.set(long + ["9999"])
        let prompt = try await titles(SongLists(file: songFile, patience: .seconds(5)), library)
        XCTAssertEqual(prompt.last, "Song 9999")

        try? FileManager.default.removeItem(at: songFile)
        library.set(long)
        try await keepAnOldList()
        library.set(long + ["9999"], delay: .milliseconds(300))
        let lists = SongLists(file: songFile, patience: .milliseconds(20))
        let slow = try await titles(lists, library)
        XCTAssertEqual(slow.last, "Song \(long.last!)")
        // The new list is there for the next start.
        try await Task.sleep(for: .milliseconds(500))
        let next = try await titles(lists, library)
        XCTAssertEqual(next.last, "Song 9999")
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

    func testCreateStationPlaysTheSongsOwnStationInTheCheckedRooms() async {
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

        // It is kept with its name and artwork, and plays again like any other station.
        XCTAssertEqual(remote.recentPlays, [.music(songStation)])
        let later = self.remote(home)
        XCTAssertEqual(later.recentPlays, [.music(songStation)])
        await later.refresh()
        home["Kitchen"].state = "STOPPED"
        later.play(songStation)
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
        XCTAssertTrue(remote.recentPlays.isEmpty)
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
        XCTAssertTrue(remote.recentPlays.isEmpty)
    }

    func testAStationAppleMusicLacksIsReportedAndNotKept() async {
        let home = FixtureHousehold([["Kitchen"]])
        home.missingStations = ["ra.268443131"]
        home["Kitchen"].source = home["Kitchen"].queueURI
        let remote = remote(home)
        remote.songStation = stationLookup(SongLookups())
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        await remote.finishStarting()

        XCTAssertEqual(remote.notice, "Sonos could not play “Blue In Green Station” (error 701). Apple Music may not offer this station in your "
                       + "country, or the Apple Music account linked to Sonos cannot play it.")
        XCTAssertEqual(home["Kitchen"].source, home["Kitchen"].queueURI)
        XCTAssertTrue(remote.recentPlays.isEmpty)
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

    /// Apple Music gives the app no developer token, so it has no answer about any song.
    private let noAnswer: @Sendable (AppleSongReference) async throws -> SavedItem = { song in
        guard case .catalog(let id) = song else { throw SonosError("Not in the catalog") }
        throw SongStation.Unanswered(songID: id, cause: SonosError("Failed to request developer token"))
    }

    func testCreateStationPlaysTheStationByItsIDWhenAppleMusicGivesNoAnswer() async {
        let home = FixtureHousehold([["Kitchen"]])
        home["Kitchen"].queue = ["1", "2"]
        let remote = remote(home)
        remote.songStation = noAnswer
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.playStation(ofSong: "268443131", title: "Blue In Green", artist: "Miles Davis")
        await remote.finishStarting()

        // The station has the song's name, and no artwork, as only Apple Music has that.
        let station = SavedItem(id: "ra.268443131", kind: .station, appleIDs: ["ra.268443131"], title: "Blue In Green Station",
                                subtitle: "Station · Miles Davis", artwork: nil)
        XCTAssertEqual(home["Kitchen"].source, "x-sonosapi-radio:radio%3ara.268443131?sid=204&flags=8300")
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertEqual(home["Kitchen"].queue, ["1", "2"])
        XCTAssertNil(remote.notice)
        XCTAssertNil(remote.starting)
        XCTAssertNil(remote.creatingStation)
        XCTAssertEqual(remote.recentPlays, [.music(station)])
    }

    func testAStationNobodyConfirmedIsReportedWhenSonosRefusesIt() async {
        let home = FixtureHousehold([["Kitchen"]])
        home.missingStations = ["ra.268443131"]
        home["Kitchen"].source = home["Kitchen"].queueURI
        let remote = remote(home)
        remote.songStation = noAnswer
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        await remote.finishStarting()

        // The refusal alone would blame the country or the account. Why the station was a guess is told too.
        XCTAssertEqual(remote.notice, "Sonos could not play “Blue In Green Station” (error 701). Apple Music may not offer this station in your "
                       + "country, or the Apple Music account linked to Sonos cannot play it. Apple Music could not be asked about this song "
                       + "(Failed to request developer token), so the station was a guess.")
        XCTAssertEqual(home["Kitchen"].source, home["Kitchen"].queueURI)
        XCTAssertTrue(remote.recentPlays.isEmpty)
        XCTAssertNil(remote.creatingStation)
    }

    func testAStationNobodyConfirmedIsKeptOnlyOnceItIsHeard() async {
        let home = FixtureHousehold([["Kitchen"]])
        home.silentStations = ["ra.268443131"]
        let remote = remote(home)
        remote.songStation = noAnswer
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        await remote.finishStarting()

        // Sonos took the station and Play without a fault, and nothing plays. The start is over all the same.
        XCTAssertEqual(home["Kitchen"].source, "x-sonosapi-radio:radio%3ara.268443131?sid=204&flags=8300")
        XCTAssertEqual(home["Kitchen"].state, "STOPPED")
        XCTAssertNil(remote.notice)
        XCTAssertNil(remote.starting)
        XCTAssertNil(remote.creatingStation)
        XCTAssertTrue(remote.recentPlays.isEmpty)
        await remote.refresh()
        XCTAssertTrue(remote.recentPlays.isEmpty)

        // A later reading shows it playing.
        home["Kitchen"].state = "PLAYING"
        await remote.refresh()
        XCTAssertEqual(remote.recentPlays.map(\.id), ["ra.268443131"])
    }

    func testAStationThatPlaysIsKeptThoughTheFirstReadingIsLost() async {
        let home = FixtureHousehold([["Kitchen"]])
        home["Kitchen"].queue = ["1", "2"]
        home["Kitchen"].source = home["Kitchen"].queueURI
        let remote = remote(home)
        remote.songStation = noAnswer
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        await remote.settle()
        // The reading right after Play gets no reply, so the app still shows the queue.
        home["Kitchen"].afterAction = { player, action in
            if action == "Play" { player.losesRequests["GetMediaInfo"] = 1 }
        }
        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        await remote.finishStarting()

        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertNil(remote.notice)
        XCTAssertTrue(remote.recentPlays.isEmpty)
        await remote.refresh()
        XCTAssertEqual(remote.recentPlays.map(\.id), ["ra.268443131"])
    }

    func testAStationStillStartingIsKeptOnceItPlays() async {
        let home = FixtureHousehold([["Kitchen"]])
        let remote = remote(home)
        remote.songStation = noAnswer
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        await remote.settle()
        // A real speaker says TRANSITIONING for a second or so after it accepts a station.
        home["Kitchen"].afterAction = { player, action in
            if action == "Play" { player.state = "TRANSITIONING" }
        }
        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        await remote.finishStarting()

        XCTAssertNil(remote.notice)
        XCTAssertNil(remote.starting)
        XCTAssertNil(remote.creatingStation)
        XCTAssertTrue(remote.recentPlays.isEmpty)
        home["Kitchen"].afterAction = nil
        home["Kitchen"].state = "PLAYING"
        await remote.refresh()
        XCTAssertEqual(remote.recentPlays.map(\.id), ["ra.268443131"])
    }

    func testAStationPausedBeforeItIsHeardIsKeptOnceItPlays() async {
        let home = FixtureHousehold([["Kitchen"]])
        let remote = remote(home)
        remote.songStation = noAnswer
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        await remote.settle()
        home["Kitchen"].afterAction = { player, action in
            if action == "Play" { player.state = "PAUSED_PLAYBACK" }
        }
        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        await remote.finishStarting()

        // The pause is someone's choice, so nothing is said. Nobody heard the station yet.
        XCTAssertNil(remote.notice)
        XCTAssertTrue(remote.recentPlays.isEmpty)
        // Telling the speaker to play is not hearing it play.
        home["Kitchen"].afterAction = nil
        home["Kitchen"].setDelay(0.3, for: "Play")
        remote.togglePlayback()
        XCTAssertEqual(remote.nowPlaying?.state, "PLAYING")
        XCTAssertTrue(remote.recentPlays.isEmpty)
        try? await Task.sleep(for: .milliseconds(600))
        await remote.refresh()
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertEqual(remote.recentPlays.map(\.id), ["ra.268443131"])
    }

    func testAGuessedStationIsKeptThoughTheRoomsChangeRightAfterItStarts() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        let remote = remote(home)
        remote.songStation = noAnswer
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        await remote.settle()
        home["Kitchen"].afterAction = { player, action in
            if action == "Play" { player.state = "TRANSITIONING" }
        }
        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        await remote.finishStarting()
        XCTAssertTrue(remote.recentPlays.isEmpty)

        // A second room is checked while the speaker is still getting the station.
        home["Kitchen"].afterAction = nil
        remote.toggle(room("Office", remote))
        await remote.settle()
        home["Kitchen"].state = "PLAYING"
        await remote.refresh()

        XCTAssertEqual(home.layout, [["Kitchen", "Office"]])
        XCTAssertTrue(home["Kitchen"].source.hasPrefix("x-sonosapi-radio:radio%3ara.268443131?"), home["Kitchen"].source)
        XCTAssertNil(remote.notice)
        XCTAssertEqual(remote.recentPlays.map(\.id), ["ra.268443131"])
    }

    func testAStationAppleMusicConfirmedIsKeptWithoutBeingHeard() async {
        let home = FixtureHousehold([["Kitchen"]])
        home.silentStations = ["ra.268443131"]
        let remote = remote(home)
        remote.songStation = stationLookup(SongLookups())
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        await remote.finishStarting()
        XCTAssertNil(remote.notice)
        XCTAssertEqual(remote.recentPlays, [.music(songStation)])
    }

    func testTheStationPlayedLatelyIsPlayedWhenAppleMusicGivesNoAnswer() async {
        let home = FixtureHousehold([["Kitchen"]])
        // Apple Music once answered for song 268443131 with the same song under another ID. Sonos has no station by the old one.
        home.missingStations = ["ra.268443131"]
        let kept = SavedItem(id: "ra.300865222", kind: .station, appleIDs: ["ra.300865222", "ra.268443131"], title: "Blue In Green Station",
                             subtitle: "Station · Miles Davis", artwork: URL(string: "https://example.com/a.jpg"))
        let remote = remote(home)
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.play(kept)
        await remote.finishStarting()
        home["Kitchen"].state = "STOPPED"
        remote.songStation = noAnswer
        remote.playStation(ofSong: "268443131", title: "Blue In Green", artist: "Miles Davis")
        await remote.finishStarting()

        XCTAssertEqual(home["Kitchen"].source, "x-sonosapi-radio:radio%3ara.300865222?sid=204&flags=8300")
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertNil(remote.notice)
        XCTAssertEqual(remote.recentPlays, [.music(kept)])
    }

    func testWhatAppleMusicSaidAboutTheSongIsKeptWhenItStopsAnswering() async {
        let home = FixtureHousehold([["Kitchen"]])
        // Apple Music described the song, under another ID than the one asked for, and then gave no answer about its station.
        let described = SavedItem(id: "ra.300865222", kind: .station, appleIDs: ["ra.300865222", "ra.268443131"], title: "Blue In Green Station",
                                  subtitle: "Station · Miles Davis", artwork: URL(string: "https://example.com/a.jpg"))
        let remote = remote(home)
        remote.songStation = { _ in
            throw SongStation.Unanswered(songID: "300865222", station: described, cause: URLError(.timedOut))
        }
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.playStation(ofSong: "268443131", title: "Blue in Green (Remastered)")
        await remote.finishStarting()

        XCTAssertEqual(home["Kitchen"].source, "x-sonosapi-radio:radio%3ara.300865222?sid=204&flags=8300")
        XCTAssertNil(remote.notice)
        XCTAssertEqual(remote.recentPlays, [.music(described)])
    }

    func testAGuessedStationThatFailsForAnotherReasonSaysNothingOfTheGuess() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        let remote = remote(home)
        await remote.refresh()
        let kitchen = room("Kitchen", remote)
        let office = room("Office", remote)
        remote.toggle(kitchen)
        await remote.settle()
        let session = home.session()
        let lookup = noAnswer
        remote.songStation = { song in
            try await Speaker.connect(office.location, session: session).join(coordinator: kitchen)
            return try await lookup(song)
        }
        remote.playStation(ofSong: "268443131", title: "Blue In Green")
        await remote.finishStarting()

        XCTAssertEqual(remote.notice, "The Sonos group changed. Check the rooms and try again.")
        XCTAssertFalse(home["Kitchen"].log.contains("Play"))
        XCTAssertTrue(remote.recentPlays.isEmpty)
    }

    func testCreateStationFromTheSongPlayingNowWhenAppleMusicGivesNoAnswer() async {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.state = "PLAYING"
        kitchen.streamTrack = "x-sonos-http:song%3a1440950520.mp4?sid=204&flags=8232&sn=18"
        kitchen.streamMetadata = "<DIDL-Lite xmlns:dc=\"urn:dc\"><item><dc:title>Down On the Corner</dc:title><dc:creator>Creedence Clearwater Revival</dc:creator></item></DIDL-Lite>"
        let remote = remote(home)
        remote.songStation = noAnswer
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        await remote.settle()

        remote.playStationOfCurrentSong()
        await remote.finishStarting()

        XCTAssertTrue(kitchen.source.hasPrefix("x-sonosapi-radio:radio%3ara.1440950520?"), kitchen.source)
        XCTAssertEqual(remote.recentPlays, [.music(SavedItem(id: "ra.1440950520", kind: .station, appleIDs: ["ra.1440950520"],
                                                             title: "Down On the Corner Station",
                                                             subtitle: "Station · Creedence Clearwater Revival", artwork: nil))])
        XCTAssertNil(remote.notice)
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
        XCTAssertEqual(remote.recentPlays.first?.music?.title, "Song 1440950520 Station")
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
        XCTAssertEqual(remote.recentPlays.map(\.id), ["pl.jazz"])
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

    func testCreateStationPlaysTheArtistsStationInTheCheckedRooms() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        home["Kitchen"].queue = ["1", "2"]
        let remote = remote(home)
        let station = SavedItem(id: "ra.44984", kind: .station, appleIDs: ["ra.44984"], title: "Miles Davis & Similar Artists Station",
                                subtitle: "Station", artwork: nil)
        remote.artistStation = { id in
            guard id == "44984" else { throw SonosError("Another artist") }
            return station
        }
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))

        remote.playStation(ofArtist: "44984", name: "Miles Davis")
        XCTAssertEqual(remote.creatingStation, "Miles Davis")
        await remote.finishStarting()

        XCTAssertEqual(home["Kitchen"].source, "x-sonosapi-radio:radio%3ara.44984?sid=204&flags=8300")
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertEqual(home["Kitchen"].queue, ["1", "2"])
        XCTAssertTrue(home["Office"].requested.isEmpty && home["Office"].log.isEmpty)
        XCTAssertNil(remote.notice)
        XCTAssertNil(remote.starting)
        XCTAssertNil(remote.creatingStation)
        XCTAssertEqual(remote.recentPlays, [.music(station)])
    }

    func testAnArtistWithoutAStationIsReported() async {
        let home = FixtureHousehold([["Kitchen"]])
        let remote = remote(home)
        remote.artistStation = { _ in throw SonosError("Apple Music has no station for “Miles Davis”.") }
        await remote.refresh()
        remote.toggle(room("Kitchen", remote))
        remote.playStation(ofArtist: "44984", name: "Miles Davis")
        await remote.finishStarting()

        XCTAssertEqual(remote.notice, "Apple Music has no station for “Miles Davis”.")
        XCTAssertTrue(home["Kitchen"].requested.isEmpty)
        XCTAssertTrue(remote.recentPlays.isEmpty)
        XCTAssertNil(remote.starting)
        XCTAssertNil(remote.creatingStation)
    }

    func testACustomStationCanStartFromAnArtist() {
        let station = remote(FixtureHousehold([["Kitchen"]])).customStation(ofArtist: "44984", name: "Miles Davis")
        XCTAssertEqual(station.name, "Miles Davis Mix")
        XCTAssertEqual(station.seeds, [StationSeed(kind: .artist, catalogID: "44984", title: "Miles Davis")])
    }

    func testRemembersPresetsAndRooms() async {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        let first = remote(home)
        await first.refresh()
        first.toggle(room("Office", first))
        await first.settle()
        first.savePreset(named: "Desk", keepingVolumes: false)

        let second = remote(home)
        XCTAssertEqual(second.presets.map(\.name), ["Desk"])
        XCTAssertEqual(second.selectedRooms.map(\.name), ["Office"])
        await second.refresh()
        XCTAssertEqual(second.selectedRooms.map(\.name), ["Office"])

        second.delete(second.presets[0])
        XCTAssertTrue(remote(home).presets.isEmpty)
    }

    // MARK: Recent plays

    private func songItem(_ id: Int) -> SavedItem {
        SavedItem(id: "\(id)", kind: .song, appleIDs: ["\(id)"], title: "Song \(id)", subtitle: "Song", artwork: nil)
    }

    /// A remote that controls the kitchen and has played `items` there, one after the other.
    private func remote(_ home: FixtureHousehold, played items: [SavedItem]) async -> Remote {
        let remote = remote(home)
        await remote.refresh()
        if remote.selection.isEmpty { remote.toggle(room("Kitchen", remote)) }
        await remote.settle()
        for item in items { await play(item, on: remote) }
        return remote
    }

    /// Plays an item without the pauses between looks at whether it plays.
    private func play(_ item: SavedItem, on remote: Remote) async {
        await Speaker.$playCheckInterval.withValue(.milliseconds(1)) {
            remote.play(item)
            await remote.finishStarting()
        }
    }

    func testKeepsTheFiveThingsPlayedLast() async {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["pl.jazz"] = ["1", "2"]
        let remote = await remote(home, played: (1...4).map(songItem) + [playlist, station])
        XCTAssertNil(remote.notice)
        XCTAssertEqual(remote.recentPlays.map(\.id), ["ra.123", "pl.jazz", "4", "3", "2"])
        // Playing one again moves it up, and costs no other its place.
        remote.play(songItem(3))
        await remote.finishStarting()
        XCTAssertEqual(remote.recentPlays.map(\.id), ["3", "ra.123", "pl.jazz", "4", "2"])
        XCTAssertEqual(self.remote(home).recentPlays, remote.recentPlays)
    }

    func testTheSameMusicFoundElsewhereIsKeptOnce() async {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["pl.jazz"] = ["1", "2"]
        let shared = SavedItem(id: "p.jazz", kind: .playlist, appleIDs: ["p.jazz", "pl.jazz"], title: "Jazz", subtitle: "Playlist", artwork: nil)
        // A song's station is not the song.
        let songOfStation = SavedItem(id: "123", kind: .song, appleIDs: ["123"], title: "Chill", subtitle: "Song", artwork: nil)
        let remote = await remote(home, played: [playlist, station, songOfStation, shared])
        XCTAssertEqual(remote.recentPlays, [.music(shared), .music(songOfStation), .music(station)])
    }

    func testWhatIsStartingLeadsTheListButStaysOnlyIfItPlays() async {
        let home = FixtureHousehold([["Kitchen"]])
        home.refusedSongs = ["9"]
        let remote = await remote(home, played: [songItem(1), songItem(2)])
        remote.play(songItem(9))
        XCTAssertEqual(remote.recentPlays.map(\.id), ["9", "2", "1"])
        await remote.finishStarting()
        XCTAssertNotNil(remote.notice)
        XCTAssertEqual(remote.recentPlays.map(\.id), ["2", "1"])
        XCTAssertEqual(self.remote(home).recentPlays.map(\.id), ["2", "1"])

        // Without a room nothing plays.
        remote.clearRooms()
        await remote.settle()
        remote.play(songItem(1))
        XCTAssertEqual(remote.recentPlays.map(\.id), ["2", "1"])
    }

    func testALongPlaylistIsKeptFromItsFirstSongOn() async {
        let home = FixtureHousehold([["Kitchen"]])
        home["Kitchen"].delays["AddMultipleURIsToQueue"] = 0.01
        let remote = await remote(home, played: [])
        remote.songs = { [long] _ in Self.tracks(long) }
        remote.play(playlist)
        await wait { remote.loading != nil }
        // The app reads the speakers every few seconds. At first the speaker is still getting the song.
        for _ in 0..<3 { await remote.refresh() }
        // It is kept while the other songs are still being added.
        XCTAssertNotNil(remote.starting)
        XCTAssertEqual(self.remote(home).recentPlays, [.music(playlist)])
        remote.clearRooms()
        await remote.settle()
        XCTAssertEqual(remote.recentPlays, [.music(playlist)])
    }

    func testALongPlaylistSonosAddsButDoesNotPlayIsNotKept() async {
        for refusesPlay in [true, false] {
            startAfresh()
            let home = FixtureHousehold([["Kitchen"]])
            let kitchen = home["Kitchen"]
            let remote = await remote(home, played: (1...5).map(songItem))
            let before = ["5", "4", "3", "2", "1"]
            XCTAssertEqual(remote.recentPlays.map(\.id), before)

            // Sonos takes the songs, and either refuses to play or finds that it can play none of them.
            kitchen.state = "STOPPED"
            if refusesPlay { kitchen.faulting = ["Play"] } else { home.unplayableSongs = Set(long) }
            remote.songs = { [long] _ in Self.tracks(long) }
            await play(playlist, on: remote)
            XCTAssertGreaterThan(kitchen.songsAdded, 1)
            XCTAssertNotNil(remote.notice)
            XCTAssertEqual(remote.recentPlays.map(\.id), before, "refuses Play: \(refusesPlay)")

            // Music that plays from the queue later is no sign of that playlist.
            kitchen.state = "PLAYING"
            await remote.refresh()
            XCTAssertEqual(remote.recentPlays.map(\.id), before, "refuses Play: \(refusesPlay)")
            XCTAssertEqual(self.remote(home).recentPlays.map(\.id), before, "refuses Play: \(refusesPlay)")
        }
    }

    func testMusicSavedWithAnEarlierVersionStandsInForRecentPlays() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let music = try JSONEncoder().encode((1...7).map(songItem))
        defaults.set(music, forKey: "remote.saved")
        let remote = await remote(home, played: [])
        XCTAssertEqual(remote.recentPlays.map(\.id), ["1", "2", "3", "4", "5"])
        remote.play(songItem(9))
        await remote.finishStarting()
        XCTAssertEqual(remote.recentPlays.map(\.id), ["9", "1", "2", "3", "4"])
        XCTAssertEqual(self.remote(home).recentPlays.map(\.id), ["9", "1", "2", "3", "4"])
        XCTAssertEqual(defaults.data(forKey: "remote.saved"), music)
    }

    func testKeepsTheLastThreeSearches() {
        let home = FixtureHousehold([["Office"]])
        let remote = remote(home)
        XCTAssertTrue(remote.recentSearches.isEmpty)

        for text in ["Miles Davis", "  ", "Jazz Chill ", "Kind of Blue", "Sleep Sounds"] { remote.noteSearch(text) }
        XCTAssertEqual(remote.recentSearches, ["Sleep Sounds", "Kind of Blue", "Jazz Chill"])

        // A search made again moves to the front, and costs no other its place.
        remote.noteSearch("jazz chill")
        XCTAssertEqual(remote.recentSearches, ["jazz chill", "Sleep Sounds", "Kind of Blue"])
        XCTAssertEqual(self.remote(home).recentSearches, remote.recentSearches)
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

    /// Finds the simulated household only where `search` says, as when a speaker has another address or none answers.
    private func remote(_ home: FixtureHousehold, search: @escaping (URL?) async throws -> Void) -> Remote {
        let session = home.session()
        let seed = home.players[0].location
        return Remote(defaults: defaults, session: session, lists: SongLists(file: songFile)) { address in
            // The household is kept for as long as it can be found.
            defer { withExtendedLifetime(home) {} }
            try await search(address)
            return [try await Speaker.connect(seed, session: session).groups()]
        }
    }

    func testSearchesTheNetworkWhenTheStoredAddressNoLongerAnswers() async {
        defaults.set("10.0.0.9", forKey: "remote.address")
        let remote = remote(FixtureHousehold([["Kitchen"]])) { address in
            if address != nil { throw SonosError("The speaker description is unavailable.") }
        }
        await remote.refresh()
        XCTAssertEqual(remote.phase, .ready)
        XCTAssertEqual(remote.rooms.map(\.name), ["Kitchen"])
    }

    /// Without Local Network access no address works, so what is wrong with the address is not all there is to say.
    func testSaysWhatIsWrongWithAnAddressWhenNoSpeakerIsFoundEither() async {
        let remote = remote(FixtureHousehold([["Kitchen"]])) { address in
            throw address == nil ? SonosError("Bonjour discovery failed.") : URLError(.notConnectedToInternet)
        }
        let advice = "A search of the network found no speakers either. Check Wi-Fi, and that this app has Local Network access in Settings."
        await remote.retry(at: "kitchen")
        XCTAssertEqual(remote.phase, .unreachable("Enter a speaker's IPv4 address or .local hostname. " + advice))
        await remote.retry(at: " 10.0.0.9 ")
        XCTAssertEqual(remote.phase, .unreachable("No speaker answers at 10.0.0.9. " + advice))
        // The address is kept, without the spaces.
        XCTAssertEqual(defaults.string(forKey: "remote.address"), "10.0.0.9")
    }

    /// iOS makes the app inactive while it asks for Local Network access, which ends the search that made it ask.
    func testASearchThatIsInterruptedIsNoFailure() async {
        let remote = remote(FixtureHousehold([["Kitchen"]])) { _ in try await Task.sleep(for: .seconds(5)) }
        let search = Task { await remote.refresh() }
        try? await Task.sleep(for: .milliseconds(50))
        search.cancel()
        await search.value
        XCTAssertEqual(remote.phase, .searching)
    }

    func testTryAgainDoesNotWaitForTheSearchBeforeIt() async {
        // A network search takes its time even when nobody waits for it anymore. This one ends when the test says so, or at
        // last by itself, so that the test fails if Try Again waits for it.
        var events: [String] = []
        var search: CheckedContinuation<Void, Never>?
        func endSearch() {
            search?.resume()
            search = nil
        }
        let remote = remote(FixtureHousehold([["Kitchen"]])) { address in
            guard address == nil else { return }
            await withCheckedContinuation { search = $0 }
            events.append("the search ended")
            throw SonosError("No Sonos speakers replied.")
        }
        let first = Task { await remote.refresh() }
        while search == nil { await Task.yield() }
        let limit = Task {
            try await Task.sleep(for: .seconds(20))
            endSearch()
        }
        await remote.retry(at: "10.0.0.2")
        events.append("the address was tried")
        limit.cancel()
        XCTAssertEqual(remote.phase, .ready)

        endSearch()
        await first.value
        while events.count < 2 { await Task.yield() }
        XCTAssertEqual(events, ["the address was tried", "the search ended"])
        // What became of the search no longer matters.
        XCTAssertEqual(remote.phase, .ready)
        XCTAssertEqual(remote.rooms.map(\.name), ["Kitchen"])
    }

    func testKeepsToOneOfTwoSonosSystems() async {
        let older = FixtureHousehold([["Attic"]], first: 11), newer = FixtureHousehold([["Kitchen"], ["Office"]])
        func remote() -> Remote {
            let seeds = [older, newer].map { ($0.session(), $0.players[0].location) }
            return Remote(defaults: defaults, session: newer.session(), lists: SongLists(file: songFile)) { _ in
                var found: [[RoomGroup]] = []
                for (session, seed) in seeds { found.append(try await Speaker.connect(seed, session: session).groups()) }
                return found
            }
        }
        // A speaker lists only the rooms of its own system, so those of both would not stay on the screen.
        let first = remote()
        for _ in 0..<2 {
            await first.refresh()
            XCTAssertEqual(first.rooms.map(\.name), ["Kitchen", "Office"])
        }

        // The system that was controlled before is the one to look for, even if it is the smaller.
        defaults.set(older.players[0].id, forKey: "remote.leader")
        defaults.removeObject(forKey: "remote.rooms")
        let second = remote()
        for _ in 0..<2 {
            await second.refresh()
            XCTAssertEqual(second.rooms.map(\.name), ["Attic"])
        }
    }

    /// Two Sonos systems on one network, and which of their speakers answer.
    @MainActor private final class TwoSystems {
        let controlled = FixtureHousehold([["Kitchen"], ["Office"]]), other = FixtureHousehold([["Attic"]], first: 11)
        /// Whether the speakers of `controlled` are off, as when they restart for an update.
        var isControlledOff = false {
            didSet { for player in controlled.players { player.update { $0.losesRequests = isControlledOff ? ["GetZoneGroupState": 1000] : [:] } } }
        }
        var isOtherOff = false
        /// Which system the speaker at an address belongs to. Nothing answers at any other.
        var addresses: [String: FixtureHousehold] = [:]
        /// What was looked for: the address, or "network".
        var searches: [String] = []

        func discover(_ address: URL?) async throws -> [[RoomGroup]] {
            searches.append(address?.host ?? "network")
            let homes = address.map { [addresses[$0.host!]].compactMap { $0 } } ?? [controlled, other]
            var found: [[RoomGroup]] = []
            for home in homes where !(home === controlled ? isControlledOff : isOtherOff) {
                found.append(try await Speaker.connect(home.players[0].location, session: home.session()).groups())
            }
            if found.isEmpty { throw URLError(.cannotConnectToHost) }
            return found
        }
    }

    private func remote(_ systems: TwoSystems) -> Remote {
        Remote(defaults: defaults, session: systems.controlled.session(), lists: SongLists(file: songFile)) { try await systems.discover($0) }
    }

    /// A remote that controls the Office of the first system.
    private func controllingOffice(_ systems: TwoSystems) async -> Remote {
        let remote = remote(systems)
        await remote.refresh()
        remote.toggle(room("Office", remote))
        await remote.settle()
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        return remote
    }

    /// All speakers of a system can be gone for a while, as when they restart for an update.
    func testAnotherSystemIsNotTakenForSpeakersThatMissOneReading() async {
        let systems = TwoSystems()
        let remote = await controllingOffice(systems)
        systems.isControlledOff = true
        // Someone who has moved to another home can say so at once, and the rooms are kept until then.
        for _ in 0..<2 {
            await remote.refresh()
            XCTAssertEqual(remote.phase, .unreachable("Another Sonos system answers on this network. To control that one, tap Try Again."))
            XCTAssertEqual(remote.rooms.map(\.name), ["Kitchen", "Office"])
            XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        }
        systems.isControlledOff = false
        await remote.refresh()
        XCTAssertEqual(remote.phase, .ready)
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])

        // The speakers have answered since, so the count starts over.
        systems.isControlledOff = true
        for _ in 0..<2 {
            await remote.refresh()
            XCTAssertEqual(remote.rooms.map(\.name), ["Kitchen", "Office"])
        }
        await remote.refresh()
        XCTAssertEqual(remote.phase, .ready)
        XCTAssertEqual(remote.rooms.map(\.name), ["Attic"])
    }

    func testTryAgainTakesAnotherSystemOnlyOnceTheSpeakersAreSeenNotToAnswer() async {
        let systems = TwoSystems()
        let remote = await controllingOffice(systems)
        systems.isControlledOff = true
        // The list is pulled down while all seems well, which is no wish for another system.
        await remote.retry()
        guard case .unreachable = remote.phase else { return XCTFail("\(remote.phase)") }
        XCTAssertEqual(remote.rooms.map(\.name), ["Kitchen", "Office"])
        await remote.retry()
        XCTAssertEqual(remote.phase, .ready)
        XCTAssertEqual(remote.rooms.map(\.name), ["Attic"])
    }

    func testReadingsWithoutANetworkDoNotCountTowardsAnotherSystem() async {
        let systems = TwoSystems()
        let remote = await controllingOffice(systems)
        systems.isControlledOff = true
        systems.isOtherOff = true
        for missed in 1...4 {
            await remote.refresh()
            // One or two missed readings are not worth a warning.
            if missed < 3 { XCTAssertEqual(remote.phase, .ready) } else { XCTAssertNotEqual(remote.phase, .ready) }
        }
        // Trying again without a network does not say what to do once there is one.
        await remote.retry()
        systems.isOtherOff = false
        for _ in 0..<2 {
            await remote.refresh()
            XCTAssertEqual(remote.phase, .unreachable("Another Sonos system answers on this network. To control that one, tap Try Again."))
            XCTAssertEqual(remote.rooms.map(\.name), ["Kitchen", "Office"])
        }
    }

    func testAnAddressLeadsToTheOtherSystemAndBack() async {
        let systems = TwoSystems()
        systems.addresses = ["10.0.0.2": systems.controlled, "10.0.0.11": systems.other]
        systems.isOtherOff = true
        let remote = await controllingOffice(systems)
        XCTAssertFalse(remote.hasOtherSystem)

        // The app moves to the other system while the speakers are off. They are on again, but the app asks only the other's.
        systems.isOtherOff = false
        systems.isControlledOff = true
        for _ in 0..<3 { await remote.refresh() }
        XCTAssertEqual(remote.rooms.map(\.name), ["Attic"])
        systems.isControlledOff = false
        await remote.refresh()
        XCTAssertEqual(remote.rooms.map(\.name), ["Attic"])
        XCTAssertTrue(remote.hasOtherSystem)
        XCTAssertTrue(self.remote(systems).hasOtherSystem, "The way back is gone once the app has been closed")

        await remote.retry(at: "10.0.0.2")
        XCTAssertEqual(remote.phase, .ready)
        XCTAssertEqual(remote.rooms.map(\.name), ["Kitchen", "Office"])
        XCTAssertTrue(remote.selection.isEmpty)
        await remote.retry(at: "10.0.0.11")
        XCTAssertEqual(remote.rooms.map(\.name), ["Attic"])
        XCTAssertNil(remote.notice)

        // Once the address has led to its speakers, they are asked directly.
        systems.searches = []
        await remote.refresh()
        XCTAssertEqual(systems.searches, [])
        XCTAssertEqual(remote.rooms.map(\.name), ["Attic"])
    }

    func testTwoSystemsFoundAtOnceCanBothBeReached() async {
        let systems = TwoSystems()
        let remote = remote(systems)
        await remote.refresh()
        XCTAssertEqual(remote.rooms.map(\.name), ["Kitchen", "Office"])
        XCTAssertTrue(remote.hasOtherSystem)
    }

    func testAnAddressThatDoesNotWorkLeavesTheRoomsAndSaysWhy() async {
        let systems = TwoSystems()
        let remote = await controllingOffice(systems)
        for (address, problem) in [("attic", "Enter a speaker's IPv4 address or .local hostname."), ("10.0.0.11", "No speaker answers at 10.0.0.11.")] {
            await remote.retry(at: address)
            XCTAssertEqual(remote.phase, .ready)
            XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
            XCTAssertEqual(remote.notice, problem + " The app goes on with the speakers it found.")
            // That is said once, and the address is not tried again while the speakers answer.
            remote.notice = nil
            systems.searches = []
            await remote.refresh()
            XCTAssertNil(remote.notice)
            XCTAssertEqual(systems.searches, [])
        }
        // The listener can try the same address again.
        systems.addresses = ["10.0.0.11": systems.other]
        await remote.retry(at: "10.0.0.11")
        XCTAssertEqual(remote.rooms.map(\.name), ["Attic"])
    }

    func testAnAddressEnteredWhileNothingAnswersIsTriedUntilItWorks() async {
        let systems = TwoSystems()
        let remote = await controllingOffice(systems)
        systems.isControlledOff = true
        systems.isOtherOff = true
        for _ in 0..<3 { await remote.refresh() }
        systems.addresses = ["10.0.0.11": systems.other]
        await remote.retry(at: "10.0.0.11")
        XCTAssertNotEqual(remote.phase, .ready)
        XCTAssertEqual(remote.rooms.map(\.name), ["Kitchen", "Office"])

        // Both systems answer again, and the address says which one is wanted.
        systems.isControlledOff = false
        systems.isOtherOff = false
        await remote.refresh()
        XCTAssertEqual(remote.phase, .ready)
        XCTAssertEqual(remote.rooms.map(\.name), ["Attic"])
    }

    /// A router can give a speaker's address to another one.
    func testAStoredAddressThatLeadsToAnotherSystemIsNotFollowed() async {
        let systems = TwoSystems()
        defaults.set("10.0.0.2", forKey: "remote.address")
        systems.addresses = ["10.0.0.2": systems.controlled]
        let remote = await controllingOffice(systems)
        systems.addresses = ["10.0.0.2": systems.other]
        systems.isControlledOff = true
        for _ in 0..<4 {
            await remote.refresh()
            XCTAssertEqual(remote.phase, .unreachable("The speaker at 10.0.0.2 belongs to another Sonos system. To control that one, tap Try Again."))
            XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])
        }
        // Speakers that have other addresses now are still found, also when the listener tries again without a new one.
        systems.isControlledOff = false
        systems.controlled["Office"].update { $0.losesRequests = ["GetZoneGroupState": 1] }
        systems.searches = []
        await remote.retry(at: "10.0.0.2")
        XCTAssertEqual(systems.searches, ["10.0.0.2", "network"])
        XCTAssertEqual(remote.phase, .ready)
        XCTAssertEqual(remote.selectedRooms.map(\.name), ["Office"])

        systems.isControlledOff = true
        await remote.refresh()
        await remote.retry(at: "10.0.0.2")
        XCTAssertEqual(remote.phase, .ready)
        XCTAssertEqual(remote.rooms.map(\.name), ["Attic"])
    }

    func testAnAddressThatNoLongerAnswersKeepsTheAppToItsSystem() async {
        let systems = TwoSystems()
        defaults.set("10.0.0.2", forKey: "remote.address")
        systems.addresses = ["10.0.0.2": systems.controlled]
        let remote = await controllingOffice(systems)
        systems.isControlledOff = true
        // The listener chose the system by its address, so it is for them to clear it.
        for _ in 0..<4 {
            await remote.retry()
            XCTAssertEqual(remote.phase, .unreachable("No speaker answers at 10.0.0.2. Another Sonos system does answer. "
                + "To control that one, clear the address and tap Try Again."))
            XCTAssertEqual(remote.rooms.map(\.name), ["Kitchen", "Office"])
        }
        await remote.retry(at: "")
        XCTAssertEqual(remote.rooms.map(\.name), ["Attic"])
    }

    func testPollingLeavesASearchTheListenerAskedForAlone() async {
        var searches = 0
        let home = FixtureHousehold([["Kitchen"]])
        let remote = remote(home) { _ in
            searches += 1
            try await Task.sleep(for: .milliseconds(200))
        }
        let search = Task { await remote.retry() }
        while searches == 0 { await Task.yield() }
        XCTAssertTrue(remote.isTryingAgain)
        await remote.poll()
        XCTAssertEqual(remote.phase, .ready)
        XCTAssertEqual(searches, 1)
        await search.value
        XCTAssertFalse(remote.isTryingAgain)

        // With none under way it reads the speakers itself.
        let before = home.requests.count
        await remote.poll()
        XCTAssertGreaterThan(home.requests.count, before)
    }

    /// The list gives up what it was pulled down for when it is drawn anew.
    func testPollingReadsTheSpeakersWhenTheReadingItWaitedForIsGivenUp() async {
        var searches = 0
        let remote = remote(FixtureHousehold([["Kitchen"]])) { _ in
            searches += 1
            if searches == 1 { try await Task.sleep(for: .seconds(20)) }
        }
        let search = Task { await remote.retry() }
        while searches == 0 { await Task.yield() }
        let polling = Task { await remote.poll() }
        // Until it waits for that reading too.
        for _ in 0..<20 { await Task.yield() }
        search.cancel()
        await polling.value
        XCTAssertEqual(searches, 2)
        XCTAssertEqual(remote.phase, .ready)
        XCTAssertEqual(remote.rooms.map(\.name), ["Kitchen"])
    }

    func testAnItemThisVersionCannotReadCostsNoOther() async {
        let music = Data(#"[{"id":"pl.jazz","kind":"playlist","appleIDs":["pl.jazz"],"title":"Jazz","subtitle":"Playlist"},{"id":"r.1","kind":"artist","appleIDs":["r.1"],"title":"Blue","subtitle":"Artist"}]"#.utf8)
        let presets = Data(#"[{"id":"0E5B2F0C-4F0B-4C3E-9B0B-2D6C7C0A1F11","name":"Desk","rooms":["RINCON_A"]},{"name":"Later"}]"#.utf8)
        defaults.set(music, forKey: "remote.saved")
        defaults.set(presets, forKey: "remote.presets")
        let home = FixtureHousehold([["Kitchen"]])
        let remote = remote(home)
        XCTAssertEqual(remote.recentPlays.map(\.id), ["pl.jazz"])
        XCTAssertEqual(remote.presets.map(\.name), ["Desk"])

        await remote.refresh()
        XCTAssertEqual(remote.phase, .ready)
        // A version that can read them still finds them.
        XCTAssertEqual(defaults.data(forKey: "remote.saved"), music)
        XCTAssertEqual(defaults.data(forKey: "remote.presets"), presets)
    }

    func testTheGroupVolumeKeepsTheBalanceTheRoomsHaveNow() async {
        let (home, remote) = await playingDownstairs()
        home["Kitchen"].update { $0.log = [] }
        remote.beginGroupVolume()
        remote.setGroupVolume(30)
        remote.setGroupVolume(35)
        await remote.settle()
        XCTAssertEqual(home["Kitchen"].log, ["SnapshotGroupVolume", "SetGroupVolume"])
        XCTAssertEqual(home["Kitchen"].groupVolume, 35)
    }

    func testTheGroupVolumeMovesInStepsFromWhereItIs() async {
        let (home, remote) = await playingDownstairs()
        let kitchen = home["Kitchen"]
        XCTAssertEqual(remote.groupVolume, 20)
        // Turned down since the app last read it.
        kitchen.update { $0.groupVolume = 10; $0.log = [] }
        for _ in 0..<3 { remote.stepGroupVolume(by: 1) }
        XCTAssertEqual(remote.groupVolume, 23)
        await remote.settle()
        XCTAssertEqual(kitchen.groupVolume, 13)
        XCTAssertEqual(remote.groupVolume, 13)
        // Steps that wait are sent as one, and the rooms keep the balance they have.
        XCTAssertEqual(kitchen.log, ["SnapshotGroupVolume", "SetRelativeGroupVolume"])

        // It stops at the ends.
        kitchen.update { $0.log = [] }
        remote.setGroupVolume(99)
        for _ in 0..<3 { remote.stepGroupVolume(by: 1) }
        XCTAssertEqual(remote.groupVolume, 100)
        await remote.settle()
        XCTAssertEqual(kitchen.groupVolume, 100)
        XCTAssertEqual(kitchen.log, ["SetGroupVolume"])
    }

    func testStepsOfTheGroupVolumeKeepOneBalanceUntilARoomChanges() async {
        let (home, remote) = await playingDownstairs()
        let kitchen = home["Kitchen"]
        func step() async {
            kitchen.update { $0.log = [] }
            remote.stepGroupVolume(by: -1)
            await remote.settle()
        }
        await step()
        XCTAssertEqual(kitchen.log, ["SnapshotGroupVolume", "SetRelativeGroupVolume"])
        await step()
        XCTAssertEqual(kitchen.log, ["SetRelativeGroupVolume"])

        // With a room changed by itself, the balance is another.
        remote.stepVolume(by: 5, for: kitchen.id)
        await remote.settle()
        await step()
        XCTAssertEqual(kitchen.log, ["SnapshotGroupVolume", "SetRelativeGroupVolume"])
        await step()
        XCTAssertEqual(kitchen.log, ["SetRelativeGroupVolume"])
    }

    func testTheBalanceIsNotedOnceTheRoomsHaveTheirVolume() async {
        let (home, remote) = await playingDownstairs()
        let kitchen = home["Kitchen"], living = home["Living Room"]
        var noted: [Int] = []
        kitchen.update {
            $0.log = []
            $0.afterAction = { _, action in if action == "SnapshotGroupVolume" { noted.append(living.volume) } }
        }
        living.setDelay(0.2, for: "SetRelativeVolume")
        living.setDelay(0.2, for: "SetVolume")

        // The speaker has not answered yet when the group is to move.
        for _ in 0..<5 { remote.stepVolume(by: 1, for: living.id) }
        remote.stepGroupVolume(by: 1)
        await remote.settle()
        XCTAssertEqual(noted, [25])
        XCTAssertEqual(kitchen.log, ["SnapshotGroupVolume", "SetRelativeGroupVolume"])

        // The same with the sliders.
        remote.setVolume(40, for: living.id)
        remote.beginGroupVolume()
        remote.setGroupVolume(30)
        await remote.settle()
        XCTAssertEqual(noted, [25, 40])
        XCTAssertEqual(kitchen.groupVolume, 30)
    }

    func testTheBalanceIsNotedAgainWhenARoomChangesMeanwhile() async {
        let (home, remote) = await playingDownstairs()
        let kitchen = home["Kitchen"], living = home["Living Room"]
        var noted: [Int] = []
        kitchen.update {
            $0.log = []
            $0.afterAction = { _, action in if action == "SnapshotGroupVolume" { noted.append(living.volume) } }
        }
        kitchen.setDelay(0.2, for: "SnapshotGroupVolume")
        living.setDelay(0.5, for: "SetRelativeVolume")

        remote.stepGroupVolume(by: 1)
        await wait { kitchen.update { $0.arrived.contains("SnapshotGroupVolume") } }
        for _ in 0..<5 { remote.stepVolume(by: 1, for: living.id) }
        await remote.settle()
        XCTAssertEqual(noted, [20, 25])
        XCTAssertEqual(kitchen.log, ["SnapshotGroupVolume", "SnapshotGroupVolume", "SetRelativeGroupVolume"])
    }

    /// Has each player tell of every change it makes to a volume, its own or its group's.
    private func volumeChanges(in home: FixtureHousehold) -> () -> [String] {
        var changes: [String] = []
        for player in home.players {
            player.update {
                $0.afterAction = { player, action in
                    if action.hasSuffix("Volume"), !action.hasPrefix("Get") { changes.append("\(player.name) \(action)") }
                }
            }
        }
        return { home.players[0].update { _ in changes } }
    }

    func testAGroupVolumeThatWaitsDoesNotUndoWhatIsAskedForAfterIt() async {
        let asks: [(String, (FixtureHousehold, Remote) -> Void)] = [
            ("a preset of the same rooms", { home, remote in
                let ids = [home["Kitchen"].id, home["Living Room"].id]
                remote.apply(Preset(name: "Quiet", rooms: ids, volumes: [ids[0]: 10, ids[1]: 10]))
            }),
            ("a preset of other rooms", { home, remote in
                remote.apply(Preset(name: "Work", rooms: [home["Office"].id], volumes: [home["Office"].id: 10]))
            }),
            ("a room's own level", { home, remote in remote.setVolume(10, for: home["Kitchen"].id) })
        ]
        for (name, ask) in asks {
            startAfresh()
            let (home, remote) = await playingDownstairs()
            let living = home["Living Room"]
            living.setDelay(0.6, for: "SetVolume")
            let changes = volumeChanges(in: home)
            remote.setVolume(25, for: living.id)
            await wait { living.update { $0.arrived.contains("SetVolume") } }
            remote.beginGroupVolume()
            remote.setGroupVolume(40)
            try? await Task.sleep(for: .milliseconds(50))
            remote.setGroupVolume(60)
            // Nothing is heard of it yet, so the listener turns to something else.
            try? await Task.sleep(for: .milliseconds(100))
            let before = changes().count
            ask(home, remote)
            await remote.settle()
            let after = changes().dropFirst(before)
            XCTAssertTrue(after.contains { $0 == "Kitchen SetVolume" || $0 == "Office SetVolume" }, "\(name): \(after)")
            XCTAssertFalse(after.contains { $0.hasSuffix(" SetGroupVolume") }, "\(name): \(after)")
        }
    }

    func testAGroupVolumeAskedForAfterAPresetFollowsIt() async {
        let (home, remote) = await playingDownstairs()
        let kitchen = home["Kitchen"], living = home["Living Room"]
        living.setDelay(0.6, for: "SetVolume")
        let changes = volumeChanges(in: home)
        remote.setVolume(25, for: living.id)
        await wait { living.update { $0.arrived.contains("SetVolume") } }
        remote.apply(Preset(name: "Quiet", rooms: [kitchen.id, living.id], volumes: [kitchen.id: 10, living.id: 10]))
        remote.stepGroupVolume(by: 1)
        await remote.settle()
        XCTAssertEqual(kitchen.volume, 10)
        XCTAssertEqual(living.volume, 10)
        XCTAssertEqual(changes().suffix(2), ["Kitchen SnapshotGroupVolume", "Kitchen SetRelativeGroupVolume"])
    }

    func testTheRoomThatLeadsNextNotesTheBalanceToo() async {
        let home = FixtureHousehold([["Kitchen", "Living Room"], ["Office", "Study"]])
        let remote = remote(home)
        await remote.refresh()
        toggle("Kitchen", "Living Room", on: remote)
        await remote.settle()
        home["Kitchen"].setDelay(0.3, for: "SnapshotGroupVolume")
        let changes = volumeChanges(in: home)

        // Other rooms are grouped while the balance of the first ones is being noted.
        remote.stepGroupVolume(by: 1)
        await wait { home["Kitchen"].update { $0.arrived.contains("SnapshotGroupVolume") } }
        remote.apply(Preset(name: "Work", rooms: [home["Office"].id, home["Study"].id]))
        await remote.settle()
        remote.stepGroupVolume(by: 1)
        await remote.settle()
        XCTAssertEqual(changes().filter { $0.hasPrefix("Office") }, ["Office SnapshotGroupVolume", "Office SetRelativeGroupVolume"])
    }

    func testAGroupVolumeThatWaitedGoesToTheRoomThatLeadsNow() async {
        let home = FixtureHousehold([["Kitchen", "Living Room", "Office"]])
        let remote = remote(home)
        await remote.refresh()
        toggle("Kitchen", "Living Room", "Office", on: remote)
        await remote.settle()
        home["Office"].setDelay(2, for: "SetVolume")
        let changes = volumeChanges(in: home)

        remote.setVolume(25, for: home["Office"].id)
        await wait { home["Office"].update { $0.arrived.contains("SetVolume") } }
        toggle("Kitchen", on: remote)
        remote.stepGroupVolume(by: 1)
        await wait { home.layout == [["Kitchen"], ["Living Room", "Office"]] }
        await remote.settle()
        XCTAssertEqual(changes(), ["Office SetVolume", "Living Room SnapshotGroupVolume", "Living Room SetRelativeGroupVolume"])
    }

    func testTheGroupVolumeDoesNotMoveByAnOldBalance() async {
        let (home, remote) = await playingDownstairs()
        let kitchen = home["Kitchen"]
        func move(to level: Int) async {
            kitchen.update { $0.log = [] }
            remote.setGroupVolume(level)
            await remote.settle()
        }
        // One lost request is sent again.
        kitchen.update { $0.losesRequests["SnapshotGroupVolume"] = 1 }
        remote.beginGroupVolume()
        await move(to: 30)
        XCTAssertEqual(kitchen.log, ["SnapshotGroupVolume", "SetGroupVolume"])
        XCTAssertEqual(kitchen.groupVolume, 30)

        // After two, the volume stays as it is, and the next level asks for the balance first.
        kitchen.update { $0.losesRequests["SnapshotGroupVolume"] = 2 }
        remote.beginGroupVolume()
        await move(to: 35)
        XCTAssertEqual(kitchen.log, [])
        XCTAssertEqual(remote.groupVolume, 30)
        await move(to: 40)
        XCTAssertEqual(kitchen.log, ["SnapshotGroupVolume", "SetGroupVolume"])
        await move(to: 45)
        XCTAssertEqual(kitchen.log, ["SetGroupVolume"])

        // A speaker that refuses to note the balance still changes its volume.
        kitchen.update { $0.faulting = ["SnapshotGroupVolume"] }
        remote.beginGroupVolume()
        await move(to: 50)
        XCTAssertEqual(kitchen.log, ["SetGroupVolume"])
        XCTAssertEqual(kitchen.groupVolume, 50)
    }
}
