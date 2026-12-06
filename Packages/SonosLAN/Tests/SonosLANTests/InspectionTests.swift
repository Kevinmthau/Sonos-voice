import XCTest
@testable import SonosLAN

final class InspectionTests: XCTestCase {
    func testAppleFavoritesRecognizePlaylistViewMetadataAndExcludeOtherContainers() async throws {
        let fixture = SpeakerFixture()
        let player = try await fixture.connect()
        fixture.favoriteClass = "object.container.playlistContainer.#PlaylistView"
        let playlists = try await player.applePlaylistFavorites()
        XCTAssertEqual(playlists.first?.resourceMetadata, fixture.favoriteMetadata)
        fixture.favoriteClass = "object.container.album.musicAlbum"
        let albums = try await player.applePlaylistFavorites()
        XCTAssertTrue(albums.isEmpty)
    }

    func testPagedInspectionKeepsDIDLResourcesAndDuplicateOccurrences() async throws {
        let fixture = SpeakerFixture()
        let player = try await fixture.connect()
        let snapshot = try await player.snapshot(fixture.group, pageSize: 10)
        XCTAssertEqual(fixture.readOffsets, [0, 2])
        XCTAssertEqual(snapshot.appleTracks, 4)
        XCTAssertEqual(snapshot.listing.items.map(\.title), ["A", "B", "A", "D"])
        XCTAssertEqual(snapshot.listing.items[0].identity, snapshot.listing.items[2].identity)
        XCTAssertEqual(snapshot.listing.items[0].uri, fixture.uri("A"))
        XCTAssertTrue(snapshot.listing.didlPages.allSatisfy { $0.contains("<r:opaque extra=\"x\">a&amp;b</r:opaque>") })
        XCTAssertNil(snapshot.reverseUnavailable)
        XCTAssertTrue(fixture.mutations.isEmpty)
    }

    func testPagingRejectsConcurrentEditsMissingItemsAndZeroProgress() async throws {
        let fixture = SpeakerFixture()
        let player = try await fixture.connect()
        fixture.changeRevisionOnPage = true
        do { _ = try await player.directory("Q:0"); XCTFail("Accepted revision change") } catch {}
        fixture.changeRevisionOnPage = false
        fixture.reportedCount = 5
        do { _ = try await player.directory("Q:0"); XCTFail("Accepted truncated data") } catch {}
        fixture.reportedCount = nil
        fixture.responseLimit = 0
        do { _ = try await player.directory("Q:0"); XCTFail("Accepted a stalled page") } catch {}
    }

    func testDormantAndMixedQueuesAreInspectableButIneligible() async throws {
        let fixture = SpeakerFixture()
        let player = try await fixture.connect()
        fixture.source = "x-sonos-htastream:tv"
        let dormant = try await player.snapshot(fixture.group)
        XCTAssertEqual(dormant.appleTracks, 4)
        XCTAssertFalse(dormant.hasSelectedQueue)
        XCTAssertNotNil(dormant.reverseUnavailable)
        fixture.source = "x-rincon-queue:\(fixture.playerID)#0"
        fixture.resourceSID["B"] = "9"
        let mixed = try await player.snapshot(fixture.group)
        XCTAssertEqual(mixed.appleTracks, 3)
        XCTAssertNotNil(mixed.reverseUnavailable)
        fixture.titles = []
        let empty = try await player.snapshot(fixture.group)
        XCTAssertEqual(empty.listing.items.count, 0)
        XCTAssertNotNil(empty.reverseUnavailable)
    }

    func testRoomAndGroupVolumeAreIndependentAndRegroupInvalidatesControls() async throws {
        let fixture = SpeakerFixture()
        let player = try await fixture.connect()
        let group = fixture.group
        try await player.changeVolume(10)
        try await player.changeVolume(30, group: group)
        let single = try await player.volume()
        let grouped = try await player.volume(group: true)
        XCTAssertEqual(single, 10)
        XCTAssertEqual(grouped, 30)
        fixture.memberID = "RINCON_CHANGED"
        do { try await player.changeVolume(31, group: group); XCTFail("Changed a stale group") } catch {}
        do { try await player.changeVolume(101); XCTFail("Sent invalid volume") } catch {}
        XCTAssertEqual(fixture.mutations, ["SetVolume", "SetGroupVolume"])
    }

    func testSSDPAndTopologyUseAdvertisedSonosIdentity() throws {
        let packet = "HTTP/1.1 200 OK\r\nsT: urn:schemas-upnp-org:device:ZonePlayer:1\r\nLOCATION: http://192.168.1.7:1400/xml/device_description.xml\r\n"
        XCTAssertNotNil(Discovery.responseLocation(packet, sender: "192.168.1.7"))
        XCTAssertNil(Discovery.responseLocation(packet, sender: "192.168.1.8"))
        XCTAssertNil(Discovery.responseLocation(packet.replacingOccurrences(of: "ZonePlayer", with: "MediaRenderer"), sender: "192.168.1.7"))
        XCTAssertThrowsError(try Discovery.address("https://music.example/song"))
        let fixture = SpeakerFixture()
        fixture.memberID = "RINCON_OTHER"
        XCTAssertEqual(fixture.group.roomNames, ["Office", "Study"])
        XCTAssertEqual(fixture.group.coordinator.name, "Study")
    }
}

extension InspectionTests {
    func testSavedFollowerBecomesLeaderAndFormerGroupsKeepTheirOtherRooms() async throws {
        let study = SpeakerFixture(playerID: "RINCON_STUDY", name: "Study")
        let office = SpeakerFixture(playerID: "RINCON_OFFICE", name: "Office")
        let kitchen = SpeakerFixture(playerID: "RINCON_KITCHEN", name: "Kitchen")
        let den = SpeakerFixture(playerID: "RINCON_DEN", name: "Den")
        _ = FixtureHousehold([[study, office], [kitchen, den]])
        let player = try await office.connect()
        let plan = try await GroupConfiguration(groups: player.groups(), coordinator: office.playerID, members: [office.playerID, kitchen.playerID])
        XCTAssertEqual(plan.memberNames, ["Kitchen", "Office"])
        XCTAssertEqual(plan.affected.count, 2)
        try await player.apply(plan)
        let groups = try await player.groups()
        XCTAssertEqual(groups.first { $0.coordinator.id == office.playerID }?.roomNames, ["Kitchen", "Office"])
        XCTAssertEqual(groups.first { $0.coordinator.id == den.playerID }?.roomNames, ["Den"])
        XCTAssertEqual(groups.first { $0.coordinator.id == study.playerID }?.roomNames, ["Study"])
        XCTAssertTrue(den.mutations.isEmpty && study.mutations.isEmpty)
    }

    func testChangedPresetPreviewRefusesBeforeWritingToAnyRoom() async throws {
        let study = SpeakerFixture(playerID: "RINCON_STUDY", name: "Study")
        let office = SpeakerFixture(playerID: "RINCON_OFFICE", name: "Office")
        let extra = SpeakerFixture(playerID: "RINCON_DEN", name: "Den")
        let home = FixtureHousehold([[study, office], [extra]])
        let player = try await office.connect()
        let plan = try await GroupConfiguration(groups: player.groups(), coordinator: office.playerID, members: [office.playerID])
        try home.move(extra.playerID, to: study.playerID)
        do { try await player.apply(plan); XCTFail("Applied a stale preview") } catch {}
        XCTAssertTrue(office.mutations.isEmpty && study.mutations.isEmpty && extra.mutations.isEmpty)
    }

    func testRemovingATrackChecksTheQueueRevisionFirst() async throws {
        let fixture = SpeakerFixture()
        let player = try await fixture.connect()
        let snapshot = try await player.snapshot(fixture.group)
        let last = snapshot.listing.items.count
        fixture.revision += 1
        do {
            try await player.removeTrack(last, from: snapshot)
            XCTFail("A changed queue must not be edited")
        } catch {}
        XCTAssertTrue(fixture.mutations.isEmpty)
        let fresh = try await player.snapshot(fixture.group)
        let revision = try await player.removeTrack(last, from: fresh)
        XCTAssertEqual(fixture.mutations, ["RemoveTrackRangeFromQueue"])
        XCTAssertEqual(revision, fresh.listing.updateID + 1)
        let after = try await player.snapshot(fixture.group)
        XCTAssertEqual(after.listing.items.map(\.title), Array(fresh.listing.items.map(\.title).dropLast()))
    }
}
