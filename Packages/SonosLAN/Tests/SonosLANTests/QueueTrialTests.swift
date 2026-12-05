import XCTest
@testable import SonosLAN

final class QueueTrialTests: XCTestCase {
    var directory: URL!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private func setupTrial(_ fixture: SpeakerFixture) async throws -> (Speaker, URL) {
        let player = try await fixture.connect()
        let file = directory.appendingPathComponent("original.json")
        try TrialFile.save(try await player.snapshot(fixture.group), at: file)
        return (player, file)
    }

    func testReverseAndRestorePreserveDuplicateTracksOriginalModeAndPosition() async throws {
        let fixture = SpeakerFixture()
        let (player, file) = try await setupTrial(fixture)
        let original = try Data(contentsOf: file)
        try await player.reverse(file: file)
        XCTAssertEqual(fixture.titles, ["D", "A", "B", "A"])
        XCTAssertEqual(fixture.state, "PLAYING")
        XCTAssertEqual(fixture.mode, "NORMAL")
        XCTAssertEqual(fixture.track, 1)
        try await player.restore(file: file)
        XCTAssertEqual(fixture.titles, ["A", "B", "A", "D"])
        XCTAssertEqual(fixture.state, "STOPPED")
        XCTAssertEqual(fixture.track, 2)
        XCTAssertEqual(fixture.elapsed, "0:00:07")
        XCTAssertEqual(fixture.mode, "SHUFFLE")
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
    }

    func testLostMoveResponseCanBeRestoredAfterRestart() async throws {
        let fixture = SpeakerFixture()
        let (player, file) = try await setupTrial(fixture)
        fixture.loseResponseAfterMove = true
        do { try await player.reverse(file: file); XCTFail("Lost response reported as success") } catch {}
        XCTAssertEqual(fixture.mutations, ["ReorderTracksInQueue"])
        let restarted = try await fixture.connect()
        try await restarted.restore(file: file)
        XCTAssertEqual(fixture.titles, ["A", "B", "A", "D"])
        XCTAssertEqual(fixture.state, "STOPPED")
    }

    func testExternalEditOrRegroupBlocksMutationAndRecovery() async throws {
        let fixture = SpeakerFixture()
        let (player, file) = try await setupTrial(fixture)
        fixture.memberID = "OTHER"
        do { try await player.reverse(file: file); XCTFail("Moved a regrouped queue") } catch {}
        fixture.memberID = nil
        fixture.revision += 1
        do { try await player.reverse(file: file); XCTFail("Moved a stale queue") } catch {}
        XCTAssertTrue(fixture.mutations.isEmpty)
        fixture.revision -= 1
        try await player.reverse(file: file)
        fixture.titles.append("Someone else's song")
        fixture.revision += 1
        let count = fixture.mutations.count
        do { try await player.restore(file: file); XCTFail("Overwrote an external edit") } catch {}
        XCTAssertEqual(fixture.mutations.count, count)
    }

    func testFavoriteExpandsNativeMetadataAndOnlyItsRangeIsReversedAndRemoved() async throws {
        let fixture = SpeakerFixture()
        fixture.resourceSID["B"] = "9"
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        let favorite = try XCTUnwrap(favorites.first)
        try await player.playFavorite(favorite, reversed: true, file: file)
        XCTAssertEqual(fixture.titles, ["A", "B", "A", "D", "G", "F", "E"])
        XCTAssertEqual(fixture.track, 5)
        XCTAssertEqual(fixture.state, "PLAYING")
        XCTAssertTrue(TrialFile.needsRestore(file))
        try await player.restore(file: file)
        XCTAssertFalse(TrialFile.needsRestore(file))
        XCTAssertEqual(fixture.titles, ["A", "B", "A", "D"])
        XCTAssertEqual(fixture.track, 2)
        XCTAssertEqual(fixture.state, "STOPPED")
    }

    func testFavoriteStartsAndRestoresAnEmptyStoppedRoomWithoutSeekingTrackZero() async throws {
        let fixture = SpeakerFixture()
        fixture.titles = []
        fixture.revision = 0
        fixture.source = ""
        fixture.track = 0
        fixture.elapsed = "0:00:00"
        let (player, file) = try await setupTrial(fixture)
        let snapshot = try TrialFile.load(file)
        XCTAssertNil(snapshot.playlistTrialUnavailable)
        XCTAssertNotNil(snapshot.reverseUnavailable)
        let favorites = try await player.applePlaylistFavorites()
        let favorite = try XCTUnwrap(favorites.first)
        try await player.playFavorite(favorite, reversed: true, file: file)
        XCTAssertEqual(fixture.titles, ["G", "F", "E"])
        XCTAssertEqual(fixture.source, "x-rincon-queue:\(fixture.playerID)#0")
        try await player.restore(file: file)
        XCTAssertTrue(fixture.titles.isEmpty)
        XCTAssertEqual(fixture.state, "STOPPED")
        XCTAssertEqual(fixture.source, "")
    }

    func testMismatchedLibraryPlaylistRollsBackOnlyTheNewRange() async throws {
        let fixture = SpeakerFixture()
        fixture.state = "PLAYING"
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        let favorite = try XCTUnwrap(favorites.first)
        let plan = NativePlaylistOrder.matchedEntries(identifiers: [["E"], ["F"], ["different"]], positions: [2, 1, 0])
        do { try await player.playFavorite(favorite, order: plan, file: file); XCTFail("Played a mismatched edition") } catch {}
        XCTAssertEqual(fixture.mutations, ["AddURI", "RemoveTrackRangeFromQueue"])
        XCTAssertEqual(fixture.titles, ["A", "B", "A", "D"])
        XCTAssertEqual(fixture.state, "PLAYING")
        XCTAssertEqual(fixture.elapsed, "0:00:07")
        XCTAssertFalse(TrialFile.needsRestore(file))
    }

    func testLostAppendReceiptDoesNotDeleteUnownedTracks() async throws {
        let fixture = SpeakerFixture()
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        let favorite = try XCTUnwrap(favorites.first)
        fixture.loseAppendResponse = true
        do { try await player.playFavorite(favorite, reversed: false, file: file); XCTFail("Lost response") } catch {}
        do { try await player.restore(file: file); XCTFail("Deleted unverified tracks") } catch {}
        XCTAssertEqual(fixture.mutations, ["AddURI"])
        XCTAssertEqual(fixture.titles, ["A", "B", "A", "D", "E", "F", "G"])
    }

    func testUnfavoritedMusicKitPlaylistUsesEachNativeQueueOccurrenceOnce() async throws {
        let fixture = SpeakerFixture()
        let (player, file) = try await setupTrial(fixture)
        let snapshot = try TrialFile.load(file)
        XCTAssertNil(snapshot.observedSlots(for: [["A"], ["A"], ["A"]]))
        try await player.playObservedPlaylist(identifiers: [["A"], ["A"], ["D"]], positions: [2, 1, 0], file: file)
        XCTAssertEqual(fixture.titles, ["B", "D", "A", "A"])
        XCTAssertEqual(fixture.track, 2)
        XCTAssertFalse(fixture.mutations.contains("AddURI"))
        try await player.restore(file: file)
        XCTAssertEqual(fixture.titles, ["A", "B", "A", "D"])
    }

    func testPreviewFileCannotBeOverwrittenAndZeroRevisionCannotMove() async throws {
        let fixture = SpeakerFixture()
        fixture.revision = 0
        let (player, file) = try await setupTrial(fixture)
        let copy = try TrialFile.load(file)
        XCTAssertThrowsError(try TrialFile.save(copy, at: file))
        do { try await player.reverse(file: file); XCTFail("Used wildcard update ID") } catch {}
        XCTAssertTrue(fixture.mutations.isEmpty)
    }
}

extension QueueTrialTests {
    func testRestoringLaterTrialsLetsTheOriginalQueueBeRestoredAfterRelaunch() async throws {
        let fixture = SpeakerFixture()
        let original = fixture.titles
        let (player, first) = try await setupTrial(fixture)
        try await player.reverse(file: first)
        let afterFirst = fixture.titles

        for index in 0..<2 {
            let later = directory.appendingPathComponent("later-\(index).json")
            try TrialFile.save(try await player.snapshot(fixture.group), at: later)
            try await player.reverse(file: later)
            try await player.restore(file: later)
            XCTAssertEqual(fixture.titles, afterFirst)
        }
        let relaunched = try await fixture.connect()
        try await relaunched.restore(file: first)
        XCTAssertEqual(fixture.titles, original)
        XCTAssertEqual(fixture.state, "STOPPED")
        XCTAssertFalse(TrialFile.needsRestore(first))
    }

    func testIdenticalContentsWithoutACompleteRevisionHistoryCannotAuthorizeRestore() async throws {
        let fixture = SpeakerFixture()
        let (player, first) = try await setupTrial(fixture)
        try await player.reverse(file: first)
        fixture.revision += 1
        let later = directory.appendingPathComponent("later.json")
        try TrialFile.save(try await player.snapshot(fixture.group), at: later)
        try await player.reverse(file: later)
        try await player.restore(file: later)
        let mutations = fixture.mutations
        do {
            try await player.restore(file: first)
            XCTFail("Restored across an unaccounted-for revision")
        } catch let error as ProbeError {
            XCTAssertTrue(error.localizedDescription.contains("outside this trial"))
        }
        XCTAssertEqual(fixture.mutations, mutations)
        XCTAssertTrue(TrialFile.needsRestore(first))
    }
}

extension QueueTrialTests {
    func testReceiptedReverseReadsGrowLinearlyAtFortyAndEightyTracks() async throws {
        for length in [40, 80] {
            let fixture = SpeakerFixture()
            fixture.supportsMoveReceipts = true
            fixture.responseLimit = 100
            let original = (0..<length).map { "Track\($0)" }
            fixture.titles = original
            let player = try await fixture.connect()
            let file = directory.appendingPathComponent("reverse-\(length).json")
            try TrialFile.save(try await player.snapshot(fixture.group), at: file)
            fixture.entriesRead = 0
            try await player.reverse(file: file)
            XCTAssertEqual(fixture.titles, Array(original.reversed()))
            XCTAssertEqual(fixture.mutations.filter { $0 == "ReorderTracks" }.count, length - 1)
            XCTAssertLessThanOrEqual(fixture.entriesRead, 5 * length)
            print("Reversed \(length) tracks with \(fixture.entriesRead) queue entries read after inspection")
        }
    }

    func testContiguousRangesMoveTogetherOnBothServices() async throws {
        for receipts in [false, true] {
            let fixture = SpeakerFixture()
            fixture.supportsMoveReceipts = receipts
            fixture.titles = ["A", "B", "C", "D", "E", "F"]
            let player = try await fixture.connect()
            let file = directory.appendingPathComponent("block-\(receipts).json")
            try TrialFile.save(try await player.snapshot(fixture.group), at: file)
            try await player.rearrange(file: file, positions: [3, 4, 5, 0, 1, 2])
            XCTAssertEqual(fixture.titles, ["D", "E", "F", "A", "B", "C"])
            XCTAssertEqual(fixture.mutations, [receipts ? "ReorderTracks" : "ReorderTracksInQueue"])
        }
    }

    func testExternalRevisionAfterMoveReceiptBlocksFurtherWritesAndRecovery() async throws {
        let fixture = SpeakerFixture()
        fixture.supportsMoveReceipts = true
        fixture.editAfterReceiptedMove = true
        let (player, file) = try await setupTrial(fixture)
        do { try await player.reverse(file: file); XCTFail("Continued after an external edit") } catch {}
        do { try await player.restore(file: file); XCTFail("Accepted the external revision") } catch {}
        XCTAssertEqual(fixture.mutations, ["ReorderTracks"])
        XCTAssertTrue(TrialFile.needsRestore(file))
    }

    func testRetentionPreservesNestedRestoreProofAndRetiresOldFiles() async throws {
        let fixture = SpeakerFixture()
        let player = try await fixture.connect()
        func save() async throws -> URL {
            let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("json")
            try TrialFile.save(try await player.snapshot(fixture.group), at: url)
            return url
        }
        let parent = try await save()
        try await player.reverse(file: parent)
        let nested = try await save()
        try await player.reverse(file: nested)
        try await player.restore(file: nested)
        let orphan = try await save()
        let userNamed = directory.appendingPathComponent("manual.json")
        try TrialFile.save(try TrialFile.load(orphan), at: userNamed)
        try TrialFile.pruneCompleted(in: directory, before: Date.distantPast)
        XCTAssertTrue(FileManager.default.fileExists(atPath: nested.path))
        try TrialFile.pruneCompleted(in: directory, before: Date.distantFuture)
        XCTAssertTrue(TrialFile.needsRestore(parent))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        for path in [nested, nested.appendingPathExtension("recovery"), nested.appendingPathExtension("lock")] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        }
        let proof = nested.appendingPathExtension("restored")
        XCTAssertTrue(FileManager.default.fileExists(atPath: proof.path))
        try await player.restore(file: parent)
        XCTAssertEqual(fixture.titles, ["A", "B", "A", "D"])
        try TrialFile.pruneCompleted(in: directory, before: Date.distantFuture)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [userNamed.lastPathComponent])
    }

    func testRetentionLeavesBusyAndUnreadableHistoryAvailable() async throws {
        let fixture = SpeakerFixture()
        let player = try await fixture.connect()
        let orphan = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("json")
        try TrialFile.save(try await player.snapshot(fixture.group), at: orphan)
        try await TrialFile.exclusively(at: orphan) {
            try TrialFile.pruneCompleted(in: directory, before: Date.distantFuture)
            XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
        }
        try Data("incomplete".utf8).write(to: orphan.appendingPathExtension("recovery"))
        XCTAssertThrowsError(try TrialFile.pruneCompleted(in: directory, before: Date.distantFuture))
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
    }

    func testNativeLibraryAndCatalogPlaylistsCanStartOutsideTheQueueAndRestoreTheInput() async throws {
        for (id, hasAccount, originalState) in [("p.private1", true, "PLAYING"), ("pl.example", false, "STOPPED"), ("pl-u-example", false, "NO_MEDIA_PRESENT")] {
            let fixture = SpeakerFixture()
            fixture.providesFavorite = hasAccount
            fixture.expectedAppleID = id
            fixture.source = originalState == "NO_MEDIA_PRESENT" ? "" : "x-sonos-htastream:\(fixture.playerID):spdif"
            fixture.state = originalState
            fixture.track = 0
            fixture.elapsed = "NOT_IMPLEMENTED"
            let originalSource = fixture.source
            let originalQueue = fixture.titles
            let player = try await fixture.connect()
            let file = directory.appendingPathComponent("\(id).json")
            try TrialFile.save(try await player.snapshot(fixture.group), at: file)
            try await player.playApplePlaylist(try XCTUnwrap(ApplePlaylistID(id)), order: .reverse, file: file)
            XCTAssertEqual(fixture.state, "PLAYING")
            XCTAssertEqual(fixture.titles, originalQueue + ["G", "F", "E"])
            XCTAssertEqual(fixture.track, originalQueue.count + 1)
            if originalState == "STOPPED" { fixture.state = "PAUSED_PLAYBACK" }
            try await player.restore(file: file)
            XCTAssertEqual(fixture.source, originalSource)
            XCTAssertEqual(fixture.titles, originalQueue)
            XCTAssertEqual(fixture.state, originalState == "NO_MEDIA_PRESENT" ? "STOPPED" : originalState)
            XCTAssertFalse(TrialFile.needsRestore(file))
        }
        for invalid in ["p.", "pl.", "https://example.com/music", "p.abc?sn=other"] { XCTAssertNil(ApplePlaylistID(invalid)) }
    }
}
