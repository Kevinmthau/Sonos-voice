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

    func testPrefersAPausedRoomAsLeaderOverOneWithNothingToPlay() async throws {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        play(home["Office"])
        home["Office"].state = "PAUSED_PLAYBACK"
        let group = try await home.speaker("Kitchen").gather(ids(home, "Kitchen", "Office"))
        XCTAssertEqual(group.coordinator.name, "Office")
        XCTAssertEqual(home["Office"].queue, ["1", "2"])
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

    func testSilencingSaysWhenTheMusicGoesOnAndStillStopsTheOtherRooms() async throws {
        let home = FixtureHousehold([["Den"], ["Kitchen"], ["Office"]])
        for player in home.players { play(player) }
        home["Den"].faulting = ["Pause"]
        do {
            try await home.speaker("Office").silence(ids(home, "Den", "Kitchen", "Office"))
            XCTFail("Expected an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("701"))
        }
        XCTAssertEqual(home["Den"].state, "PLAYING")
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")
        XCTAssertEqual(home["Office"].state, "PAUSED_PLAYBACK")
    }

    func testARefusedPauseDoesNotMatterWithoutMusic() async throws {
        let home = FixtureHousehold([["Den"], ["Kitchen"]])
        home["Kitchen"].faulting = ["Pause"]
        home["Den"].faulting = ["Pause"]
        home["Den"].source = "x-sonos-htastream:\(home["Den"].id):spdif"
        home["Den"].state = "PLAYING"
        try await home.speaker("Den").silence(ids(home, "Den", "Kitchen"))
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
        try await kitchen.snapshotGroupVolume()
        try await kitchen.setGroupVolume(40)
        let groupVolume = try await kitchen.groupVolume()
        XCTAssertEqual(groupVolume, 40)
        try await kitchen.control(.play)
        try await kitchen.control(.pause)
        XCTAssertEqual(home["Kitchen"].state, "PAUSED_PLAYBACK")
        XCTAssertEqual(home["Kitchen"].log, ["SnapshotGroupVolume", "SetGroupVolume", "Play", "Pause"])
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
