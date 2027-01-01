import XCTest
@testable import SonosLAN

final class RoomsTests: XCTestCase {
    private func ids(_ home: FixtureHousehold, _ names: String...) -> Set<String> { Set(names.map { home[$0].id }) }

    private func play(_ player: FixturePlayer) {
        player.queue = ["1", "2"]
        player.track = 1
        player.source = player.queueURI
        player.state = "PLAYING"
    }

    func testGroupsRoomsThatStandAlone() async throws {
        let home = FixtureHousehold([["Kitchen"], ["Living Room"], ["Office"]])
        let group = try await home.speaker("Office").gather(ids(home, "Kitchen", "Living Room"))
        XCTAssertEqual(group.rooms.map(\.name).sorted(), ["Kitchen", "Living Room"])
        XCTAssertEqual(home.layout, [["Kitchen", "Living Room"], ["Office"]])
    }

    func testAddedRoomJoinsTheMusic() async throws {
        let home = FixtureHousehold([["Office"], ["Kitchen"], ["Living Room"]])
        play(home["Office"])
        let group = try await home.speaker("Kitchen").gather(ids(home, "Kitchen", "Office"), keeping: home["Office"].id)
        XCTAssertEqual(group.coordinator.name, "Office")
        XCTAssertEqual(home.layout, [["Living Room"], ["Office", "Kitchen"]])
        XCTAssertEqual(home["Office"].state, "PLAYING")
    }

    func testUncheckedLeaderHandsTheMusicToTheRoomsThatStay() async throws {
        let home = FixtureHousehold([["Kitchen", "Living Room"], ["Office"]])
        play(home["Kitchen"])
        let group = try await home.speaker("Kitchen").gather(ids(home, "Living Room"), keeping: home["Kitchen"].id)
        XCTAssertEqual(group.coordinator.name, "Living Room")
        XCTAssertEqual(home["Living Room"].state, "PLAYING")
        XCTAssertEqual(home["Living Room"].queue, ["1", "2"])
        XCTAssertEqual(home["Kitchen"].state, "STOPPED")
        XCTAssertEqual(home.layout, [["Kitchen"], ["Living Room"], ["Office"]])
    }

    func testLeaderThatStaysKeepsTheMusicWhenAskedItself() async throws {
        let home = FixtureHousehold([["Kitchen", "Living Room", "Office"]])
        play(home["Kitchen"])
        let group = try await home.speaker("Kitchen").gather(ids(home, "Kitchen", "Living Room"), keeping: home["Kitchen"].id)
        XCTAssertEqual(group.coordinator.name, "Kitchen")
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
        XCTAssertEqual(home["Kitchen"].queue, ["1", "2"])
        XCTAssertFalse(home["Kitchen"].log.contains("BecomeCoordinatorOfStandaloneGroup"))
        XCTAssertEqual(home.layout, [["Kitchen", "Living Room"], ["Office"]])
    }

    func testChoosingOtherRoomsLeavesTheOldGroupPlaying() async throws {
        let home = FixtureHousehold([["Kitchen", "Living Room"], ["Office"]])
        play(home["Kitchen"])
        let group = try await home.speaker("Kitchen").gather(ids(home, "Office"), keeping: home["Kitchen"].id)
        XCTAssertEqual(group.coordinator.name, "Office")
        XCTAssertEqual(home.layout, [["Kitchen", "Living Room"], ["Office"]])
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
    }

    func testRoomLeavesAGroupTheListenerWasNotControlling() async throws {
        let home = FixtureHousehold([["Kitchen", "Living Room"], ["Office"]])
        play(home["Kitchen"])
        let group = try await home.speaker("Office").gather(ids(home, "Living Room", "Office"), keeping: home["Office"].id)
        XCTAssertEqual(group.coordinator.name, "Office")
        XCTAssertEqual(home.layout, [["Kitchen"], ["Office", "Living Room"]])
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
    }

    func testLeaderOfOtherRoomsLeavesThemItsMusic() async throws {
        let home = FixtureHousehold([["Kitchen", "Living Room"], ["Office"]])
        play(home["Kitchen"])
        let group = try await home.speaker("Office").gather(ids(home, "Kitchen"))
        XCTAssertEqual(group.rooms.map(\.name), ["Kitchen"])
        XCTAssertEqual(home["Living Room"].state, "PLAYING")
        XCTAssertEqual(home["Kitchen"].state, "STOPPED")
    }

    func testPrefersTheRoomThatIsPlayingAsLeader() async throws {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        play(home["Office"])
        let group = try await home.speaker("Kitchen").gather(ids(home, "Kitchen", "Office"))
        XCTAssertEqual(group.coordinator.name, "Office")
        XCTAssertEqual(home["Office"].state, "PLAYING")
    }

    func testPrefersTheRoomThatLedLastUnlessAnotherPlays() async throws {
        let home = FixtureHousehold([["Den"], ["Kitchen"], ["Office"]])
        for player in home.players { play(player) }
        home["Den"].state = "PAUSED_PLAYBACK"
        home["Kitchen"].state = "STOPPED"
        home["Office"].state = "TRANSITIONING"
        var group = try await home.speaker("Den").gather(ids(home, "Den", "Kitchen"), last: home["Kitchen"].id)
        XCTAssertEqual(group.coordinator.name, "Kitchen")
        try await home.speaker("Den").leaveGroup()
        group = try await home.speaker("Den").gather(ids(home, "Den", "Kitchen", "Office"), last: home["Kitchen"].id)
        XCTAssertEqual(group.coordinator.name, "Office")
    }

    func testSilencedRoomsStopAndTheLeaderKeepsItsQueue() async throws {
        let home = FixtureHousehold([["Kitchen", "Living Room"], ["Office"]])
        play(home["Kitchen"])
        play(home["Office"])
        try await home.speaker("Living Room").silence(ids(home, "Kitchen", "Living Room").union(["RINCON_OFF"]))
        XCTAssertEqual(home.layout, [["Kitchen"], ["Living Room"], ["Office"]])
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")
        XCTAssertEqual(home["Kitchen"].queue, ["1", "2"])
        XCTAssertEqual(home["Living Room"].state, "STOPPED")
        XCTAssertEqual(home["Office"].state, "PLAYING")
        XCTAssertTrue(home["Office"].log.isEmpty)
    }

    func testSilencedRoomsLeaveTheOthersOfTheirGroupPlaying() async throws {
        let home = FixtureHousehold([["Kitchen", "Living Room", "Office"]])
        play(home["Kitchen"])
        try await home.speaker("Kitchen").silence(ids(home, "Kitchen", "Living Room"))
        XCTAssertEqual(home.layout, [["Kitchen"], ["Living Room"], ["Office"]])
        XCTAssertEqual(home["Office"].state, "PLAYING")
        XCTAssertEqual(home["Office"].queue, ["1", "2"])
        XCTAssertEqual(home["Kitchen"].state, "STOPPED")
    }

    /// What is said to play on after `names` were silenced, and where. Nil when all music was stopped.
    private func stillPlaying(_ home: FixtureHousehold, askedOf room: String, _ names: String...) async throws -> (rooms: Set<String>, leader: String?)? {
        do {
            try await home.speaker(room).silence(Set(names.map { home[$0].id }))
            return nil
        } catch let error as NotSilenced {
            func name(_ id: String) -> String { home.players.first { $0.id == id }!.name }
            return (Set(error.playing.map(name)), error.leader.map(name))
        }
    }

    func testSilencingSaysWhereTheMusicGoesOnAndStillStopsTheOtherRooms() async throws {
        let home = FixtureHousehold([["Den"], ["Kitchen"], ["Office"]])
        for player in home.players { play(player) }
        home["Den"].faulting = ["Pause", "Stop"]
        var playing = try await stillPlaying(home, askedOf: "Office", "Den", "Kitchen", "Office")
        XCTAssertEqual(playing?.rooms, ["Den"])
        XCTAssertEqual(playing?.leader, "Den")
        XCTAssertEqual(home.players.map(\.state), ["PLAYING", "PAUSED_PLAYBACK", "PAUSED_PLAYBACK"])

        play(home["Kitchen"])
        home["Kitchen"].faulting = ["Pause", "Stop"]
        playing = try await stillPlaying(home, askedOf: "Office", "Den", "Kitchen", "Office")
        XCTAssertEqual(playing?.rooms, ["Den", "Kitchen"])
        XCTAssertNotNil(playing)
        XCTAssertNil(playing?.leader)

        // A room that does not answer is not known to play.
        home["Kitchen"].faulting = ["Pause", "Stop", "GetTransportInfo"]
        playing = try await stillPlaying(home, askedOf: "Office", "Den", "Kitchen", "Office")
        XCTAssertEqual(playing?.rooms, ["Den"])
        XCTAssertEqual(playing?.leader, "Den")
    }

    func testMusicThatSonosWillNotPauseIsStopped() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        play(home["Kitchen"])
        home["Kitchen"].faulting = ["Pause"]
        // The second never gets past buffering.
        for state in ["PLAYING", "TRANSITIONING"] {
            home["Kitchen"].state = state
            try await home.speaker("Kitchen").silence(ids(home, "Kitchen"))
            XCTAssertEqual(home["Kitchen"].state, "STOPPED")
            XCTAssertEqual(home["Kitchen"].queue, ["1", "2"])
        }
    }

    func testAPauseThatGotLostIsSentAgain() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        play(home["Kitchen"])
        // Wi-Fi can lose the next request too.
        home["Kitchen"].losesRequests = ["Pause": 1, "GetTransportInfo": 1, "GetMediaInfo": 1]
        let leaders = try await home.speaker("Kitchen").silence(ids(home, "Kitchen"))
        XCTAssertEqual(leaders, [home["Kitchen"].id])
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")
        XCTAssertEqual(home["Kitchen"].log, ["Pause"])
    }

    func testASongThatIsOnlyStartingIsPausedOnceSonosAllowsIt() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        play(home["Kitchen"])
        home["Kitchen"].state = "TRANSITIONING"
        home["Kitchen"].faultingOnce = ["Pause"]
        try await home.speaker("Kitchen").silence(ids(home, "Kitchen"))
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")
        XCTAssertEqual(home["Kitchen"].log, ["Pause"])
    }

    func testARefusedPauseDoesNotMatterWithoutMusic() async throws {
        let home = FixtureHousehold([["Den"], ["Kitchen"]])
        for player in home.players { player.faulting = ["Pause", "Stop"] }
        home["Den"].source = "x-sonos-htastream:\(home["Den"].id):spdif"
        home["Den"].state = "PLAYING"
        let playing = try await stillPlaying(home, askedOf: "Den", "Den", "Kitchen")
        XCTAssertNil(playing)
    }

    func testARoomThatCannotLeaveATVIsStillPlaying() async throws {
        let home = FixtureHousehold([["Den", "Kitchen"]])
        home["Den"].source = "x-sonos-htastream:\(home["Den"].id):spdif"
        home["Den"].state = "PLAYING"
        home["Den"].faulting = ["Pause", "Stop"]
        home["Kitchen"].faulting = ["BecomeCoordinatorOfStandaloneGroup"]
        var playing = try await stillPlaying(home, askedOf: "Den", "Den", "Kitchen")
        XCTAssertEqual(playing?.rooms, ["Den", "Kitchen"])
        XCTAssertEqual(playing?.leader, "Den")

        // Nor is it known to be quiet when its leader no longer answers.
        home["Den"].faulting = ["Pause", "Stop", "GetTransportInfo"]
        home["Den"].faulting.remove("Pause")
        playing = try await stillPlaying(home, askedOf: "Kitchen", "Den", "Kitchen")
        XCTAssertEqual(playing?.rooms, [])
        home["Den"].state = "PLAYING"
        home["Den"].faulting = ["Pause", "Stop"]

        home["Kitchen"].faulting = []
        // A request lost on the way is sent again.
        home["Kitchen"].losesRequests["BecomeCoordinatorOfStandaloneGroup"] = 1
        playing = try await stillPlaying(home, askedOf: "Den", "Den", "Kitchen")
        XCTAssertNil(playing)
        XCTAssertEqual(home.layout, [["Den"], ["Kitchen"]])
    }

    func testARoomThatDoesNotAnswerKeepsNoOtherInTheGroup() async throws {
        let home = FixtureHousehold([["Den", "Kitchen", "Office"]])
        home["Den"].source = "x-sonos-htastream:\(home["Den"].id):spdif"
        home["Den"].state = "PLAYING"
        home["Den"].faulting = ["Pause", "Stop"]
        home["Kitchen"].losesRequests["BecomeCoordinatorOfStandaloneGroup"] = 100
        var playing = try await stillPlaying(home, askedOf: "Den", "Den", "Kitchen", "Office")
        // Nor is it known to be playing, as when it was switched off.
        XCTAssertEqual(playing?.rooms, [])
        XCTAssertEqual(home.layout, [["Den", "Kitchen"], ["Office"]])

        // Nor does it keep the leader from leaving the others.
        home.join("Office", to: "Den")
        playing = try await stillPlaying(home, askedOf: "Den", "Den", "Kitchen")
        XCTAssertEqual(playing?.rooms, [])
        XCTAssertEqual(home.layout, [["Den"], ["Kitchen", "Office"]])
    }

    func testRoomsLeaveALeaderThatDoesNotAnswer() async throws {
        let home = FixtureHousehold([["Den", "Kitchen"], ["Office"]])
        play(home["Den"])
        home["Den"].losesRequests = ["Pause": 100, "GetTransportInfo": 100]
        let playing = try await stillPlaying(home, askedOf: "Office", "Den", "Kitchen")
        XCTAssertEqual(playing?.rooms, [])
        XCTAssertNotNil(playing)
        XCTAssertEqual(home.layout, [["Den"], ["Kitchen"], ["Office"]])
    }

    func testMusicThatSonosHasNotGotToYetIsPaused() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        play(home["Kitchen"])
        home["Kitchen"].state = "STOPPED"
        home["Kitchen"].faultingOnce = ["Pause"]
        home["Kitchen"].afterAction = { player, action in if action == "GetTransportInfo" { player.state = "PLAYING" } }
        try await home.speaker("Kitchen").silence(ids(home, "Kitchen"))
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")
    }

    func testMusicThatEndsBeforeItCanBeStoppedIsQuiet() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        play(home["Kitchen"])
        home["Kitchen"].faulting = ["Pause"]
        home["Kitchen"].losesRequests["Stop"] = 1
        // The music ends on its own by the time Sonos is asked again.
        home["Kitchen"].afterAction = { player, action in if action == "GetMediaInfo" { player.state = "STOPPED" } }
        try await home.speaker("Kitchen").silence(ids(home, "Kitchen"))
    }

    func testPausedRoomsThatCannotComeApartAreQuietAllTheSame() async throws {
        let home = FixtureHousehold([["Kitchen", "Living Room"], ["Office"]])
        play(home["Kitchen"])
        play(home["Office"])
        home["Living Room"].faulting = ["BecomeCoordinatorOfStandaloneGroup"]
        let playing = try await stillPlaying(home, askedOf: "Kitchen", "Kitchen", "Living Room", "Office")
        XCTAssertNil(playing)
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")
        XCTAssertEqual(home["Office"].state, "PAUSED_PLAYBACK")
        // All the music stops before any room is asked to leave.
        let actions = home.requests.filter { $0 == "Pause" || $0 == "BecomeCoordinatorOfStandaloneGroup" }
        XCTAssertEqual(actions, ["Pause", "Pause", "BecomeCoordinatorOfStandaloneGroup"])
    }

    func testARoomThatCannotLeaveAQuietGroupIsQuiet() async throws {
        let home = FixtureHousehold([["Kitchen", "Office"]])
        home["Office"].faulting = ["BecomeCoordinatorOfStandaloneGroup"]
        var playing = try await stillPlaying(home, askedOf: "Kitchen", "Office")
        XCTAssertNil(playing)
        play(home["Kitchen"])
        playing = try await stillPlaying(home, askedOf: "Kitchen", "Office")
        XCTAssertEqual(playing?.rooms, ["Office"])
        // Kitchen was not to be silenced, so it is nobody's to control.
        XCTAssertNotNil(playing)
        XCTAssertNil(playing?.leader)
    }

    func testARoomThatLeftWithoutSonosSayingSoIsQuiet() async throws {
        let home = FixtureHousehold([["Den", "Kitchen"], ["Office", "Patio"]])
        play(home["Den"])
        let speaker = try await home.speaker("Den")
        // Once Kitchen has been asked to leave, Sonos leaves Office's group out of its readings.
        home["Kitchen"].afterAction = { player, action in
            if action == "BecomeCoordinatorOfStandaloneGroup" { player.household.incompleteReadingsAfter(0, count: 1_000) }
        }
        try await speaker.silence(ids(home, "Kitchen"))
        XCTAssertEqual(home["Den"].state, "PLAYING")
        XCTAssertEqual(home["Kitchen"].state, "STOPPED")
    }

    func testSilencingStopsTheRoomsItCanSeeWhenSonosLeavesOneOut() async throws {
        let home = FixtureHousehold([["Den"], ["Kitchen", "Living Room"]])
        play(home["Den"])
        let speaker = try await home.speaker("Den")
        home.incompleteReadingsAfter(0, count: 1_000)
        do {
            try await speaker.silence(ids(home, "Den", "Kitchen"))
            XCTFail("Expected an error")
        } catch let error as NotSilenced {
            XCTAssertEqual(error.playing, [])
        }
        XCTAssertEqual(home["Den"].state, "PAUSED_PLAYBACK")
    }

    func testTellsWhetherARoomHasMusicToHandOver() async throws {
        let home = FixtureHousehold([["Den", "Kitchen"], ["Office"]])
        let den = home["Den"], office = try await home.speaker("Office")
        /// Nil when Sonos does not say.
        func answer(_ room: String) async -> Bool? { try? await office.canHandOver(musicOf: home[room].id) }
        play(den)
        // Kitchen plays what its leader plays.
        for (room, expected) in [("Den", true), ("Kitchen", true), ("Office", false)] {
            let has = await answer(room)
            XCTAssertEqual(has, expected)
        }
        // A request that got lost is sent again, once.
        for action in ["GetTransportInfo", "GetMediaInfo", "describe"] {
            den.losesRequests[action] = 1
            var has = await answer("Den")
            XCTAssertEqual(has, true, action)
            den.losesRequests[action] = 2
            has = await answer("Den")
            XCTAssertNil(has, action)
        }
        // Sonos is still regrouping the rooms.
        home.incompleteReadingsAfter(0, count: 5)
        var has = await answer("Den")
        XCTAssertEqual(has, true)

        den.source = "x-sonos-htastream:\(den.id):spdif"
        has = await answer("Den")
        XCTAssertEqual(has, false)
    }

    func testRefusesARoomThatIsNotAvailable() async throws {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        do {
            _ = try await home.speaker("Kitchen").gather([home["Kitchen"].id, "RINCON_GONE"])
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Some of those rooms are not available right now.")
        }
        XCTAssertEqual(home.layout, [["Kitchen"], ["Office"]])
    }

    func testGroupingManyRoomsTakesFewRequests() async throws {
        let home = FixtureHousehold([["A"], ["B"], ["C"], ["D"], ["E"], ["F"]])
        let group = try await home.speaker("A").gather(ids(home, "A", "B", "C", "D", "E", "F"))
        XCTAssertEqual(group.rooms.count, 6)
        // One reading, the rooms' descriptions, who is playing, the joins, and one reading to confirm.
        XCTAssertEqual(home.requests.filter { $0 == "GetZoneGroupState" }.count, 2)
        XCTAssertEqual(home.requests.filter { $0 == "describe" }.count, 6)
        XCTAssertEqual(home.requests.filter { $0 == "SetAVTransportURI" }.count, 5)
    }

    func testMovingRoomsThatInheritMusicPassItOnToARoomThatStays() async throws {
        let home = FixtureHousehold([["Office"], ["Kitchen", "Living Room", "Den"]])
        play(home["Office"])
        play(home["Kitchen"])
        let group = try await home.speaker("Office").gather(ids(home, "Office", "Kitchen", "Living Room"), keeping: home["Office"].id)
        XCTAssertEqual(group.coordinator.name, "Office")
        // The rooms join at once, so they can be listed in either order.
        XCTAssertEqual(home.layout.map { [$0[0]] + $0.dropFirst().sorted() }, [["Den"], ["Office", "Kitchen", "Living Room"]])
        XCTAssertEqual(home["Den"].state, "PLAYING")
        XCTAssertEqual(home["Office"].state, "PLAYING")
    }

    func testLeaderLeavesAfterTheRoomsThatFollowIt() async throws {
        let home = FixtureHousehold([["Kitchen", "Living Room", "Office"]])
        play(home["Kitchen"])
        let group = try await home.speaker("Kitchen").gather(ids(home, "Office"), keeping: home["Kitchen"].id)
        XCTAssertEqual(group.coordinator.name, "Office")
        XCTAssertEqual(home["Office"].state, "PLAYING")
        XCTAssertEqual(home["Office"].queue, ["1", "2"])
        XCTAssertEqual(home.layout, [["Kitchen"], ["Living Room"], ["Office"]])
    }

    func testAlreadyGroupedRoomsNeedOneReading() async throws {
        let home = FixtureHousehold([["A", "B", "C"], ["D"]])
        let speaker = try await home.speaker("A")
        let before = home.requests.count
        let group = try await speaker.gather(ids(home, "A", "B", "C"), keeping: home["A"].id)
        XCTAssertEqual(group.rooms.count, 3)
        XCTAssertEqual(Array(home.requests.dropFirst(before)), ["GetZoneGroupState"])
    }

    func testGroupingWaitsOutAGroupReportedWithoutItsCoordinator() async throws {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        home.incompleteReadings = 2
        let group = try await home.speaker("Office").gather(ids(home, "Kitchen", "Office"))
        XCTAssertEqual(group.rooms.count, 2)
    }

    func testGroupingWaitsForAReadingThatListsEveryGroup() async throws {
        let home = FixtureHousehold([["Kitchen", "Living Room", "Office"]])
        play(home["Kitchen"])
        let speaker = try await home.speaker("Kitchen")
        let before = home.requests.count
        // Every reading after the first, until the room leaves, shows the group without its coordinator.
        home.incompleteReadingsAfter(1, count: 5)
        let group = try await speaker.gather(ids(home, "Living Room", "Office"), keeping: home["Kitchen"].id)
        XCTAssertEqual(group.coordinator.name, "Living Room")
        XCTAssertEqual(home["Living Room"].state, "PLAYING")
        XCTAssertGreaterThan(home.requests.dropFirst(before).filter { $0 == "GetZoneGroupState" }.count, 5)
    }

    func testTopologyStillIncompleteAfterRetriesIsAMissedReading() async throws {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        let speaker = try await home.speaker("Office")
        home.incompleteReadings = 10
        do {
            _ = try await speaker.groups()
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Sonos is still regrouping rooms. Try again in a moment.")
        }
        XCTAssertEqual(home.requests.filter { $0 == "GetZoneGroupState" }.count, 4)
    }

    func testTopologyLeavesOutAGroupWithoutItsCoordinator() throws {
        let xml = """
        <ZoneGroupState><ZoneGroups><ZoneGroup ID="g" Coordinator="RINCON_GONE">\
        <ZoneGroupMember UUID="RINCON_A" ZoneName="Den" Location="http://10.0.0.2:1400/xml/device_description.xml"/>\
        </ZoneGroup><ZoneGroup ID="h" Coordinator="RINCON_B">\
        <ZoneGroupMember UUID="RINCON_B" ZoneName="Hall" Location="http://10.0.0.3:1400/xml/device_description.xml"/>\
        </ZoneGroup></ZoneGroups></ZoneGroupState>
        """
        let reading = try Speaker.readGroups(xml)
        XCTAssertFalse(reading.complete)
        XCTAssertEqual(reading.groups.map(\.name), ["Hall"])
    }

    func testVolumeAndTransport() async throws {
        let home = FixtureHousehold([["Kitchen", "Office"]])
        let kitchen = try await home.speaker("Kitchen")
        try await home.speaker("Office").setVolume(35)
        XCTAssertEqual(home["Office"].volume, 35)
        let volume = try await home.speaker("Office").volume()
        XCTAssertEqual(volume, 35)
        for (change, level) in [(1, 36), (-6, 30), (-40, 0)] {
            let reached = try await home.speaker("Office").changeVolume(by: change)
            XCTAssertEqual(reached, level)
            XCTAssertEqual(home["Office"].volume, level)
        }
        try await kitchen.snapshotGroupVolume()
        try await kitchen.setGroupVolume(40)
        let groupVolume = try await kitchen.groupVolume()
        XCTAssertEqual(groupVolume, 40)
        for (change, level) in [(1, 41), (-6, 35), (-40, 0)] {
            let reached = try await kitchen.changeGroupVolume(by: change)
            XCTAssertEqual(reached, level)
            XCTAssertEqual(home["Kitchen"].groupVolume, level)
        }
        try await kitchen.control(.play)
        try await kitchen.control(.pause)
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")
        XCTAssertEqual(home["Kitchen"].log, ["SnapshotGroupVolume", "SetGroupVolume", "SetRelativeGroupVolume", "SetRelativeGroupVolume",
                                            "SetRelativeGroupVolume", "Play", "Pause"])
    }

    func testTopologyHidesBondedSpeakers() throws {
        let xml = """
        <ZoneGroupState><ZoneGroups><ZoneGroup ID="g" Coordinator="RINCON_A">\
        <ZoneGroupMember UUID="RINCON_A" ZoneName="Den" Location="http://10.0.0.2:1400/xml/device_description.xml"/>\
        <ZoneGroupMember UUID="RINCON_B" ZoneName="Den" Location="http://10.0.0.3:1400/xml/device_description.xml" Invisible="1"/>\
        </ZoneGroup></ZoneGroups></ZoneGroupState>
        """
        let groups = try Speaker.parseGroups(xml)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].members.count, 2)
        XCTAssertEqual(groups[0].rooms.map(\.id), ["RINCON_A"])
    }

    func testDiscoveryAcceptsOnlyAPlayersOwnAddress() throws {
        let packet = "HTTP/1.1 200 OK\r\nST: urn:schemas-upnp-org:device:ZonePlayer:1\r\nLOCATION: http://10.0.0.2:1400/xml/device_description.xml\r\n\r\n"
        XCTAssertEqual(Discovery.responseLocation(packet, sender: "10.0.0.2")?.host, "10.0.0.2")
        XCTAssertNil(Discovery.responseLocation(packet, sender: "10.0.0.9"))
        XCTAssertEqual(try Discovery.address(" 192.168.1.20 ").absoluteString, "http://192.168.1.20:1400/xml/device_description.xml")
        XCTAssertThrowsError(try Discovery.address("example.com"))
    }
}
