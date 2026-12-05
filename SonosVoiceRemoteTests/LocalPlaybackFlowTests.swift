import SonosLAN
import XCTest
@testable import SonosVoiceRemote

@MainActor
final class LocalPlaybackFlowTests: XCTestCase {
    func testSelectingAGroupedRoomPlaysAnUnfavoritedLibraryPlaylistAndRestoresItsIdleGroup() async throws {
        let kitchen = SpeakerFixture(playerID: "RINCON_KITCHEN", name: "Kitchen")
        let study = SpeakerFixture(playerID: "RINCON_STUDY", name: "Study")
        let office = SpeakerFixture(playerID: "RINCON_OFFICE", name: "Office")
        _ = FixtureHousehold([[kitchen], [study, office]])
        study.providesFavorite = false
        study.expectedAppleID = "p.library123"
        study.titles = []
        study.state = "NO_MEDIA_PRESENT"
        study.source = ""
        study.track = 0
        study.revision = 0
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(kitchen.host, forKey: "localSonos.seed")
        let history = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: history)
        }
        let system = LocalSystem(defaults: defaults, session: kitchen.session(), backupDirectory: history)
        await system.discover()
        XCTAssertEqual(system.selectedMember?.name, "Kitchen")
        system.selectRoom(office.playerID)
        XCTAssertEqual(system.selectedMember?.name, "Office")
        XCTAssertEqual(system.selected?.coordinator.id, study.playerID)
        await system.preparePlaylist(title: "My playlist", musicID: "p.library123", playlistIDs: ["p.library123"], entries: [["i.one"], ["i.two"], ["i.three"]],
                                     positions: [2, 1, 0], order: .reverse)
        let request = try XCTUnwrap(system.confirmation, system.notice ?? "Missing playback confirmation")
        XCTAssertEqual(request.button, "Play Playlist")
        XCTAssertTrue(request.message.contains("Office") && request.message.contains("Study"))
        XCTAssertFalse(request.message.contains("Kitchen"))
        XCTAssertTrue(study.mutations.isEmpty)
        system.confirmation = nil
        await system.execute(request)
        XCTAssertNil(system.notice)
        XCTAssertEqual(system.transport?.state, "PLAYING")
        XCTAssertEqual(study.titles, ["G", "F", "E"])
        XCTAssertEqual(system.selectedMember?.name, "Office")
        XCTAssertTrue(kitchen.mutations.isEmpty && office.mutations.isEmpty)
        let restarted = LocalSystem(defaults: defaults, session: kitchen.session(), backupDirectory: history)
        await restarted.discover()
        XCTAssertEqual(restarted.selectedMember?.name, "Office")
        let native = try XCTUnwrap(ApplePlaylistID("p.library123"))
        _ = try await restarted.appleVoicePlaylist("drive in original order", roomID: office.playerID) {
            [.library(native, title: "Evening Drive Mix", musicID: native.value)]
        }
        let voiceRequest = try XCTUnwrap(restarted.confirmation)
        XCTAssertEqual(voiceRequest.group.coordinator.id, study.playerID)
        XCTAssertTrue(voiceRequest.message.contains("original order"))
        restarted.confirmation = nil
        do {
            _ = try await restarted.appleVoicePlaylist("drive", roomID: office.playerID) {
                [.library(native, title: "Morning Drive", musicID: native.value), .library(native, title: "Evening Drive", musicID: native.value)]
            }
            XCTFail("Accepted an ambiguous playlist name")
        } catch { XCTAssertNil(restarted.confirmation) }
        let recovery = try XCTUnwrap(restarted.recoveries.first)
        await restarted.execute(.restore(recovery))
        XCTAssertNil(restarted.notice)
        XCTAssertTrue(restarted.recoveries.isEmpty && study.titles.isEmpty)
        XCTAssertEqual(study.source, "")
        XCTAssertEqual(study.state, "STOPPED")
    }

    func testMonitorUpdatesOtherRoomsAndRetainsASeparateHouseholdAndChosenMember() async throws {
        let study = SpeakerFixture(playerID: "RINCON_STUDY", name: "Study")
        let office = SpeakerFixture(playerID: "RINCON_OFFICE", name: "Office")
        let den = SpeakerFixture(playerID: "RINCON_DEN", name: "Den")
        let kitchen = SpeakerFixture(playerID: "RINCON_KITCHEN", name: "Kitchen")
        let cabin = SpeakerFixture(playerID: "RINCON_CABIN", name: "Cabin")
        let home = FixtureHousehold([[study, office], [den], [kitchen]])
        _ = FixtureHousehold([[cabin]])
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(study.host, forKey: "localSonos.seed")
        defaults.set(study.playerID, forKey: "localSonos.lastCoordinator")
        let system = LocalSystem(defaults: defaults, session: study.session(),
                                 backupDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(suite))
        await system.discover()
        let first = try await study.connect().groups()
        let second = try await cabin.connect().groups()
        await system.applyTopology([first, second])
        system.selectRoom(office.playerID)
        try home.move(den.playerID, to: kitchen.playerID)
        // Transport readback uses the same topology update as events and foreground polling.
        await system.send(.pause)
        XCTAssertEqual(system.groups.first { $0.coordinator.id == kitchen.playerID }?.roomNames, ["Den", "Kitchen"])
        XCTAssertTrue(system.groups.contains { $0.coordinator.id == cabin.playerID })
        XCTAssertEqual(system.selectedMember?.id, office.playerID)
        try home.move(office.playerID, to: kitchen.playerID)
        await system.send(.play)
        XCTAssertEqual(system.selected?.coordinator.id, kitchen.playerID)
        XCTAssertEqual(system.selectedMember?.id, office.playerID)
    }
}
