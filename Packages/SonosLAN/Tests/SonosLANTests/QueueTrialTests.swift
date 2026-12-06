import XCTest
@testable import SonosLAN

private actor ProgressRecorder {
    var added: [Int] = []
    var remaining: [Int] = []
    var initialStates: [String?] = []

    func record(_ count: Int, total: Int, playback: TransportState?) {
        added.append(count)
        remaining.append(total - count)
        initialStates.append(playback?.state)
    }
}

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

    func testSonosShuffleReplacesTheQueueAndPlaysFromARandomSong() async throws {
        let fixture = SpeakerFixture()
        fixture.source = "x-sonosapi-radio:previous"
        let player = try await fixture.connect()
        let snapshot = try await player.snapshot(fixture.group)
        let favorites = try await player.applePlaylistFavorites()
        let favorite = try XCTUnwrap(favorites.first)
        let shuffled = try await player.shuffleFavorite(favorite, snapshot: snapshot)
        let state = try XCTUnwrap(shuffled)
        // The earlier queue is removed so Sonos shuffles only the playlist, and nothing is reordered.
        XCTAssertEqual(fixture.titles, ["E", "F", "G"])
        XCTAssertEqual(fixture.source, "x-rincon-queue:\(fixture.playerID)#0")
        XCTAssertEqual(fixture.mode, "SHUFFLE_NOREPEAT")
        XCTAssertEqual(fixture.state, "PLAYING")
        XCTAssertTrue((1...3).contains(fixture.track))
        XCTAssertEqual(state.state, "PLAYING")
        XCTAssertFalse(fixture.mutations.contains("ReorderTracksInQueue"))
    }

    func testSonosShuffleLeavesTheQueueAloneWhenSonosRefusesThePlaylist() async throws {
        let fixture = SpeakerFixture()
        fixture.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        let player = try await fixture.connect()
        let snapshot = try await player.snapshot(fixture.group)
        let original = fixture.titles
        let favorites = try await player.applePlaylistFavorites()
        let favorite = try XCTUnwrap(favorites.first)
        let state = try await player.shuffleFavorite(favorite, snapshot: snapshot)
        XCTAssertNil(state)
        XCTAssertEqual(fixture.titles, original)
        XCTAssertFalse(fixture.mutations.contains("RemoveTrackRangeFromQueue"))
        XCTAssertFalse(fixture.mutations.contains("Play"))
    }

    func testSonosShuffleReturnsToTheRadioWhenSonosRefusesThePlaylist() async throws {
        let fixture = SpeakerFixture()
        fixture.source = "x-sonosapi-radio:previous"
        fixture.state = "PLAYING"
        fixture.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        let player = try await fixture.connect()
        let snapshot = try await player.snapshot(fixture.group)
        let original = fixture.titles
        let favorites = try await player.applePlaylistFavorites()
        let favorite = try XCTUnwrap(favorites.first)
        let state = try await player.shuffleFavorite(favorite, snapshot: snapshot)
        XCTAssertNil(state)
        XCTAssertEqual(fixture.titles, original)
        XCTAssertEqual(fixture.source, "x-sonosapi-radio:previous")
        XCTAssertEqual(fixture.state, "PLAYING")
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
        XCTAssertEqual(fixture.mode, snapshot.transport.playMode)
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

    func testEmptyExpansionRestoresTheOriginalInput() async throws {
        let fixture = SpeakerFixture()
        fixture.source = "x-sonosapi-radio:station"
        fixture.state = "PLAYING"
        fixture.expandedPlaylistTitles = []
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        do {
            try await player.playFavorite(try XCTUnwrap(favorites.first), order: .original, file: file)
            XCTFail("An empty playlist cannot play")
        } catch { XCTAssertTrue(error.localizedDescription.contains("empty Apple Music playlist")) }
        XCTAssertEqual(fixture.titles, ["A", "B", "A", "D"])
        XCTAssertEqual(fixture.source, "x-sonosapi-radio:station")
        XCTAssertEqual(fixture.state, "PLAYING")
        XCTAssertFalse(fixture.mutations.contains("RemoveTrackRangeFromQueue"))
        XCTAssertFalse(TrialFile.needsRestore(file))
    }

    func testEmptyExpansionFallsBackAndEmptyLaterBatchRollsBackTheAcceptedRange() async throws {
        let fixture = SpeakerFixture()
        fixture.expandedPlaylistTitles = []
        fixture.emptyTrackBatch = 2
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        do {
            try await player.playFavorite(try XCTUnwrap(favorites.first), order: .original, fallbackTracks: playlistTracks(), file: file)
            XCTFail("An incomplete batch cannot finish the playlist")
        } catch { XCTAssertTrue(error.localizedDescription.contains("no tracks from this batch")) }
        XCTAssertEqual(fixture.trackBatchSizes, [16, 2])
        XCTAssertEqual(fixture.titles, ["A", "B", "A", "D"])
        XCTAssertEqual(fixture.state, "STOPPED")
        XCTAssertEqual(fixture.track, 2)
        XCTAssertFalse(TrialFile.needsRestore(file))
    }

    func testInterruptedZeroCountReceiptRequiresTheExactQueueAndRevision() async throws {
        let fixture = SpeakerFixture()
        let (player, file) = try await setupTrial(fixture)
        let before = try TrialFile.load(file)
        let receipt = AppendReceipt(first: 0, count: 0, total: before.listing.items.count, revision: before.listing.updateID)
        let record = Recovery(captured: before.captured, coordinator: player.id, originalTransport: before.transport,
                              order: before.listing.identities, revision: before.listing.updateID,
                              awaitingAppend: true, receipt: receipt)
        try TrialFile.write(record, at: file.appendingPathExtension("recovery"), replace: false)
        fixture.revision += 1
        do { try await player.restore(file: file); XCTFail("Accepted an external revision") } catch {}
        XCTAssertTrue(TrialFile.needsRestore(file))
        fixture.revision = receipt.revision
        fixture.state = "PLAYING"
        try await player.restore(file: file)
        XCTAssertTrue(fixture.mutations.isEmpty)
        XCTAssertFalse(TrialFile.needsRestore(file))
    }

    func testRestoreAfterAnEmptyAppendWasAlreadyReconciledLeavesNewPlaybackAlone() async throws {
        let fixture = SpeakerFixture()
        let (player, file) = try await setupTrial(fixture)
        let before = try TrialFile.load(file)
        fixture.revision += 1
        let record = Recovery(captured: before.captured, coordinator: player.id, originalTransport: before.transport,
                              order: before.listing.identities, revision: fixture.revision, awaitingAppend: false)
        try TrialFile.write(record, at: file.appendingPathExtension("recovery"), replace: false)
        fixture.state = "PLAYING"
        fixture.track = 3
        fixture.elapsed = "0:01:23"
        fixture.source = "x-sonosapi-radio:new-station"
        try await player.restore(file: file)
        XCTAssertTrue(fixture.mutations.isEmpty)
        XCTAssertEqual(fixture.elapsed, "0:01:23")
        XCTAssertFalse(TrialFile.needsRestore(file))
    }

    func testPartiallyIdentifiedPreviewRefusesADifferentExpansion() async throws {
        // The requested reverse order is [3, unknown, 1].
        let preview = ["3", "", "1"].map {
            ApplePlaylistTrack(identifiers: $0.isEmpty ? [] : [$0], title: $0, artist: "")
        }
        for returned in [["1", "3"], ["4", "2", "3"], ["1", "2", "3"]] {
            let fixture = SpeakerFixture()
            fixture.expandedPlaylistTitles = returned
            let original = fixture.titles
            let player = try await fixture.connect()
            let file = directory.appendingPathComponent(UUID().uuidString)
            try TrialFile.save(try await player.snapshot(fixture.group), at: file)
            let favorites = try await player.applePlaylistFavorites()
            let favorite = try XCTUnwrap(favorites.first)
            if returned == ["1", "2", "3"] {
                try await player.playFavorite(favorite, order: .reverse, fallbackTracks: preview, file: file)
                XCTAssertEqual(fixture.titles, original + ["3", "2", "1"])
                XCTAssertEqual(fixture.state, "PLAYING")
            } else {
                // Sonos expanded a different playlist. Replacing it with only the identified songs
                // would drop the unidentified one, so the expansion is refused and the queue restored.
                do {
                    try await player.playFavorite(favorite, order: .reverse, fallbackTracks: preview, file: file)
                    XCTFail("Accepted a playlist that differs from the preview")
                } catch { XCTAssertTrue(error.localizedDescription.contains("differs"), error.localizedDescription) }
                XCTAssertEqual(fixture.titles, original)
                XCTAssertEqual(fixture.state, "STOPPED")
                XCTAssertFalse(TrialFile.needsRestore(file))
            }
        }
    }

    func testRestoreResumesSeekableAudioAtTheSavedPosition() async throws {
        let fixture = SpeakerFixture()
        fixture.source = "https://audio.example/episode.mp3"
        fixture.state = "PAUSED_PLAYBACK"
        fixture.elapsed = "0:01:42"
        let (player, file) = try await setupTrial(fixture)
        let before = try TrialFile.load(file)
        XCTAssertEqual(before.sourceCanSeek, true)
        let favorites = try await player.applePlaylistFavorites()
        try await player.playFavorite(try XCTUnwrap(favorites.first), reversed: true, file: file)
        let restarted = try await fixture.connect()
        try await restarted.restore(file: file)
        XCTAssertEqual(fixture.source, before.transport.source)
        XCTAssertEqual(fixture.state, "PAUSED_PLAYBACK")
        XCTAssertEqual(fixture.elapsed, "0:01:42")
        XCTAssertEqual(fixture.track, before.transport.track)
        XCTAssertFalse(TrialFile.needsRestore(file))
    }

    func testNativeShuffleMatchesPreviewWhenDirectTrackURIsAreUnavailable() async throws {
        let fixture = SpeakerFixture()
        let original = fixture.titles
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        let preview = ["G", "E", "F"].map { ApplePlaylistTrack(identifiers: [$0], title: $0, artist: "") }
        try await player.playFavorite(try XCTUnwrap(favorites.first), order: .shuffle, fallbackTracks: preview, file: file)
        XCTAssertEqual(fixture.titles, original + ["G", "E", "F"])
    }

    func testLegacySnapshotsCheckSeekSupportOnTheRestoredSource() async throws {
        for allowsSeek in [true, false] {
            let fixture = SpeakerFixture()
            fixture.source = "http://audio.example/stream"
            fixture.sourceAllowsSeek = allowsSeek
            fixture.state = "PAUSED_PLAYBACK"
            let player = try await fixture.connect()
            let file = directory.appendingPathComponent(UUID().uuidString)
            var before = try await player.snapshot(fixture.group)
            before.sourceCanSeek = nil
            try TrialFile.save(before, at: file)
            let favorites = try await player.applePlaylistFavorites()
            try await player.playFavorite(try XCTUnwrap(favorites.first), reversed: false, file: file)
            try removeSavedSeekCapability(from: file)
            fixture.seekUnits = []
            try await player.restore(file: file)
            XCTAssertEqual(fixture.seekUnits, allowsSeek ? ["TRACK_NR", "REL_TIME"] : [])
            XCTAssertEqual(fixture.state, "PAUSED_PLAYBACK")
            XCTAssertEqual(fixture.elapsed, allowsSeek ? before.transport.elapsed : "0:00:00")
        }
    }

    func testUnavailableSeekCapabilityProtectsNewTrialsAndAllowsLegacyRestore() async throws {
        let fixture = SpeakerFixture()
        fixture.source = "https://audio.example/episode.mp3"
        fixture.state = "PAUSED_PLAYBACK"
        fixture.transportActionsFault = "401"
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        let favorite = try XCTUnwrap(favorites.first)
        do {
            try await player.playFavorite(favorite, reversed: false, file: file)
            XCTFail("Switched away from an input with unknown seek support")
        } catch { XCTAssertTrue(error.localizedDescription.contains("playback position")) }
        XCTAssertEqual(fixture.mutations, [])
        XCTAssertFalse(TrialFile.needsRestore(file))

        fixture.transportActionsFault = nil
        try await player.playFavorite(favorite, reversed: false, file: file)
        try removeSavedSeekCapability(from: file)
        fixture.transportActionsFault = "501"
        do {
            try await player.restore(file: file)
            XCTFail("Closed legacy recovery after a temporary action failure")
        } catch { XCTAssertTrue(TrialFile.needsRestore(file)) }
        fixture.transportActionsFault = "401"
        try await player.restore(file: file)
        XCTAssertEqual(fixture.source, "https://audio.example/episode.mp3")
        XCTAssertEqual(fixture.state, "PAUSED_PLAYBACK")
        XCTAssertFalse(TrialFile.needsRestore(file))
    }

    private func removeSavedSeekCapability(from file: URL) throws {
        let journal = file.appendingPathExtension("recovery")
        var record = try JSONDecoder().decode(Recovery.self, from: Data(contentsOf: journal))
        record.originalSourceCanSeek = nil
        try TrialFile.write(record, at: journal, replace: true)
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
        XCTAssertEqual(fixture.appendRequests, ["AddURI"])
        XCTAssertEqual(fixture.titles, ["A", "B", "A", "D", "E", "F", "G"])
    }

    func testPausedStationUsesTheCoordinatorQueueAndFallsBackAfterVerifiedRejection() async throws {
        let fixture = SpeakerFixture()
        fixture.source = "x-sonosapi-radio:station"
        fixture.state = "PAUSED_PLAYBACK"
        fixture.rejectedAppends = ["AddURI"]
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        try await player.playFavorite(try XCTUnwrap(favorites.first), reversed: true, file: file)
        XCTAssertEqual(fixture.appendRequests, ["AddURI", "AddMultipleURIsToQueue"])
        XCTAssertEqual(fixture.mutations.prefix(2), ["SetAVTransportURI", "AddMultipleURIsToQueue"])
        XCTAssertEqual(fixture.titles, ["A", "B", "A", "D", "G", "F", "E"])
        XCTAssertEqual(fixture.state, "PLAYING")
        try await player.restore(file: file)
        XCTAssertEqual(fixture.source, "x-sonosapi-radio:station")
        XCTAssertEqual(fixture.state, "PAUSED_PLAYBACK")
        XCTAssertEqual(fixture.titles, ["A", "B", "A", "D"])
    }

    func testDefiniteRejectionRestoresTheStationAndClosesTheJournal() async throws {
        let fixture = SpeakerFixture()
        fixture.source = "x-sonosapi-radio:station"
        fixture.state = "PAUSED_PLAYBACK"
        fixture.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        do {
            try await player.playFavorite(try XCTUnwrap(favorites.first), reversed: true, file: file)
            XCTFail("Rejected playlist reported as playing")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("linked account"))
            // The app explains a refused playlist without a song list differently from other failures.
            let rejection = try XCTUnwrap(error as? PlaylistRejectedError)
            XCTAssertEqual(rejection.code, "800")
            XCTAssertEqual(rejection.songCount, 0)
            XCTAssertEqual(rejection.reason, .noSongList)
        }
        XCTAssertEqual(fixture.source, "x-sonosapi-radio:station")
        XCTAssertEqual(fixture.state, "PAUSED_PLAYBACK")
        XCTAssertEqual(fixture.titles, ["A", "B", "A", "D"])
        XCTAssertFalse(TrialFile.needsRestore(file))
    }

    func testAnEditDuringRejectedAppendBlocksCompatibilityRetry() async throws {
        let fixture = SpeakerFixture()
        fixture.rejectedAppends = ["AddURI"]
        fixture.editOnRejection = true
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        do {
            try await player.playFavorite(try XCTUnwrap(favorites.first), reversed: true, file: file)
            XCTFail("Retried across someone else's edit")
        } catch { XCTAssertTrue(error.localizedDescription.contains("ownership is uncertain")) }
        XCTAssertEqual(fixture.appendRequests, ["AddURI"])
        XCTAssertTrue(fixture.mutations.isEmpty)
        XCTAssertEqual(fixture.titles.last, "Outside edit")
    }

    private func playlistTracks() -> [ApplePlaylistTrack] {
        // Include both provider ID forms and a repeat spanning the first batch boundary.
        let identifiers = (1...16).map(String.init) + ["1", "i.personal"]
        return identifiers.map { ApplePlaylistTrack(identifiers: [$0], title: "Music & friends", artist: "An artist") }
    }

    func testTrackBatchesPreserveOccurrenceOrderAndRestoreAfterRelaunch() async throws {
        let fixture = SpeakerFixture()
        fixture.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        fixture.listenerPauseDuringSecondBatch = true
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        let tracks = playlistTracks()
        let original = fixture.titles
        let recorder = ProgressRecorder()
        try await player.playFavorite(try XCTUnwrap(favorites.first), order: .reverse, fallbackTracks: tracks, file: file) { added, total, initial in
            await recorder.record(added, total: total, playback: initial)
        }
        let added = await recorder.added
        let remaining = await recorder.remaining
        let states = await recorder.initialStates
        XCTAssertEqual(added, [16, 18])
        XCTAssertEqual(remaining, [2, 0])
        XCTAssertEqual(states, ["PLAYING", nil])
        XCTAssertEqual(fixture.trackBatchSizes, [16, 2])
        XCTAssertEqual(fixture.titles, original + tracks.map { $0.identifiers.first! })
        XCTAssertEqual(fixture.track, original.count + 2)
        XCTAssertEqual(fixture.state, "PAUSED_PLAYBACK")
        XCTAssertEqual(fixture.elapsed, "0:00:11")
        XCTAssertEqual(fixture.mutations.filter { $0 == "Play" }.count, 1)
        XCTAssertFalse(fixture.mutations.contains("ReorderTracksInQueue"))
        let restarted = try await fixture.connect()
        try await restarted.restore(file: file)
        XCTAssertEqual(fixture.titles, original)
    }

    func testTruncatedSuccessfulContainerUsesCompleteOrderedTrackList() async throws {
        let fixture = SpeakerFixture()
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        let tracks = playlistTracks()
        // The native container succeeds but expands to just three other Apple Music tracks.
        let original = fixture.titles
        try await player.playFavorite(try XCTUnwrap(favorites.first), order: .reverse, fallbackTracks: tracks, file: file)
        XCTAssertEqual(fixture.mutations.prefix(3), ["AddURI", "RemoveTrackRangeFromQueue", "AddMultipleURIsToQueue"])
        XCTAssertEqual(fixture.trackBatchSizes, [16, 2])
        XCTAssertEqual(fixture.titles, original + tracks.map { $0.identifiers.first! })
        try await player.restore(file: file)
        XCTAssertEqual(fixture.titles, original)
    }

    func testMismatchedLaterBatchRemovesOnlyAcceptedAppend() async throws {
        let fixture = SpeakerFixture()
        fixture.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        fixture.substituteTrackInBatch = 2
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        do {
            try await player.playFavorite(try XCTUnwrap(favorites.first), order: .reverse, fallbackTracks: playlistTracks(), file: file)
            XCTFail("Played a different song")
        } catch {}
        XCTAssertEqual(fixture.trackBatchSizes, [16, 2])
        XCTAssertEqual(fixture.titles, ["A", "B", "A", "D"])
        XCTAssertEqual(fixture.state, "STOPPED")
        XCTAssertEqual(fixture.track, 2)
        XCTAssertEqual(fixture.elapsed, "0:00:07")
        XCTAssertEqual(fixture.mode, "SHUFFLE")
        XCTAssertFalse(TrialFile.needsRestore(file))
    }

    func testSongsSonosKeepsRefusingAreSkippedAndPlaybackContinues() async throws {
        let fixture = SpeakerFixture()
        fixture.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        fixture.rejectTrackBatch = 2
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        let tracks = playlistTracks()
        let original = fixture.titles
        let result = try await SongRefusal.$retryDelays.withValue([0, 0, 0]) {
            try await player.playFavorite(try XCTUnwrap(favorites.first), order: .reverse, fallbackTracks: tracks, file: file)
        }
        // Each refused song is tried alone through both services. The first is retried three times
        // before it is left out; once one song is left out, the next is retried only once.
        XCTAssertEqual(fixture.trackBatchSizes, [16, 2, 1, 1, 1, 1, 1, 1, 1])
        XCTAssertEqual(result, PlaylistLoadResult(skipped: tracks.suffix(2).map(\.title)))
        XCTAssertEqual(fixture.titles, original + tracks.prefix(16).map { $0.identifiers.first! })
        XCTAssertEqual(fixture.state, "PLAYING")
        XCTAssertEqual(fixture.track, original.count + 1)
        try await player.restore(file: file)
        XCTAssertEqual(fixture.titles, original)
        XCTAssertEqual(fixture.state, "STOPPED")
        XCTAssertEqual(fixture.track, 2)
        XCTAssertFalse(TrialFile.needsRestore(file))
    }

    func testLongPlaylistInAnotherOrderIsAddedSongBySongWithoutReordering() async throws {
        let fixture = SpeakerFixture()
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        // The preview is already in the chosen (reverse) order.
        let tracks = (1...120).reversed().map { ApplePlaylistTrack(identifiers: [String($0)], title: "Song \($0)", artist: "An artist") }
        let original = fixture.titles
        let result = try await player.playFavorite(try XCTUnwrap(favorites.first), order: .reverse, fallbackTracks: tracks, file: file)
        XCTAssertTrue(result.isComplete)
        // Sonos is never asked to expand the playlist, so no queue reorder is needed.
        XCTAssertTrue(fixture.appendRequests.isEmpty)
        XCTAssertFalse(fixture.mutations.contains("ReorderTracksInQueue"))
        XCTAssertEqual(fixture.trackBatchSizes.first, 16)
        // The load stops after the first window of 100 songs and leaves the rest for later.
        XCTAssertEqual(fixture.titles, original + tracks.prefix(100).map { $0.identifiers.first! })
        let next = try XCTUnwrap(result.continuation)
        XCTAssertEqual(next.remaining, 20)
        XCTAssertEqual(next.added, 100)
        XCTAssertEqual(next.total, 120)
        XCTAssertEqual(next.queueLength, original.count + 100)
        XCTAssertEqual(fixture.state, "PLAYING")
        XCTAssertEqual(fixture.track, original.count + 1)
        let recorder = ProgressRecorder()
        let rest = try await player.continuePlaylist(next) { added, total, initial in
            await recorder.record(added, total: total, playback: initial)
        }
        XCTAssertTrue(rest.isComplete)
        XCTAssertNil(rest.continuation)
        let added = await recorder.added
        XCTAssertEqual(added, [116, 120])
        XCTAssertEqual(fixture.titles, original + tracks.map { $0.identifiers.first! })
        // Adding later songs leaves playback where the listener is.
        XCTAssertEqual(fixture.state, "PLAYING")
        XCTAssertEqual(fixture.track, original.count + 1)
        XCTAssertEqual(fixture.mutations.filter { $0 == "Play" }.count, 1)
        // One restore removes every window.
        try await player.restore(file: file)
        XCTAssertEqual(fixture.titles, original)
        XCTAssertFalse(TrialFile.needsRestore(file))
    }

    func testLaterWindowIsNotAddedAfterTheQueueChanged() async throws {
        let fixture = SpeakerFixture()
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        let tracks = (1...120).reversed().map { ApplePlaylistTrack(identifiers: [String($0)], title: "Song \($0)", artist: "An artist") }
        let result = try await player.playFavorite(try XCTUnwrap(favorites.first), order: .reverse, fallbackTracks: tracks, file: file)
        let next = try XCTUnwrap(result.continuation)
        fixture.titles.append("Someone else's song")
        fixture.revision += 1
        let edited = fixture.titles
        let count = fixture.mutations.count
        do { _ = try await player.continuePlaylist(next); XCTFail("Added songs after an external edit") } catch {}
        XCTAssertEqual(fixture.titles, edited)
        XCTAssertEqual(fixture.mutations.count, count)
    }

    func testLongPlaylistStillAsksSonosFirstInItsOwnOrderOrWhenASongIsUnaddressable() {
        let tracks = (1...120).map { ApplePlaylistTrack(identifiers: [String($0)], title: "Song \($0)", artist: "") }
        let resource = PlaylistResource(uri: "x-rincon-cpcontainer:saved%3aplaylist?sid=412&flags=7&sn=household",
                                        metadata: "<DIDL-Lite><item><desc>account</desc></item></DIDL-Lite>", serviceID: "412")
        let complete = try! XCTUnwrap(resource.tracks(tracks))
        XCTAssertTrue(DirectLoad.applies(order: .reverse, preview: tracks, tracks: complete))
        XCTAssertFalse(DirectLoad.applies(order: .original, preview: tracks, tracks: complete))
        let short = Array(tracks.prefix(DirectLoad.minimumSongs))
        XCTAssertFalse(DirectLoad.applies(order: .reverse, preview: short, tracks: try! XCTUnwrap(resource.tracks(short))))
        var partial = tracks
        partial[5] = ApplePlaylistTrack(identifiers: [], title: "Unknown", artist: "")
        XCTAssertFalse(DirectLoad.applies(order: .reverse, preview: partial, tracks: try! XCTUnwrap(resource.tracks(partial))))
    }

    func testManyRefusedSongsInARowAfterPlaybackStartsKeepTheQueuedSongsPlaying() async throws {
        let fixture = SpeakerFixture()
        fixture.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        fixture.rejectTrackBatch = 2
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        let tracks = (1...22).map { ApplePlaylistTrack(identifiers: [String($0)], title: "Song \($0)", artist: "An artist") }
        let original = fixture.titles
        let result = try await SongRefusal.$retryDelays.withValue([0, 0, 0]) {
            try await player.playFavorite(try XCTUnwrap(favorites.first), order: .original, fallbackTracks: tracks, file: file)
        }
        // Songs 17-21 are refused in a row. The first 16 keep playing. Song 22 was never sent,
        // so it is reported apart from the refused songs.
        XCTAssertEqual(result.skipped, tracks[16..<21].map(\.title))
        XCTAssertEqual(result.notAttempted, ["Song 22"])
        XCTAssertEqual(PlaylistLoadResult.stopLimit, 5)
        XCTAssertEqual(fixture.titles, original + tracks.prefix(16).map { $0.identifiers.first! })
        XCTAssertEqual(fixture.state, "PLAYING")
        XCTAssertEqual(fixture.track, original.count + 1)
        XCTAssertFalse(fixture.mutations.contains("RemoveTrackRangeFromQueue"))
        try await player.restore(file: file)
        XCTAssertEqual(fixture.titles, original)
        XCTAssertFalse(TrialFile.needsRestore(file))
    }

    func testManyRefusedSongsInARowStopAndRestoreTheQueue() async throws {
        let fixture = SpeakerFixture()
        fixture.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        fixture.rejectTrackBatch = 1
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        do {
            _ = try await SongRefusal.$retryDelays.withValue([0, 0, 0]) {
                try await player.playFavorite(try XCTUnwrap(favorites.first), order: .original, fallbackTracks: playlistTracks(), file: file)
            }
            XCTFail("Kept skipping after every song was refused")
        } catch { XCTAssertTrue(error.localizedDescription.contains("refused 5 songs in a row"), error.localizedDescription) }
        // AVTransport narrows the first batch from 16 songs to 1 (5 requests). The first song then goes
        // alone through the Queue service and is retried 3 times (4 requests). The next 4 are retried once.
        XCTAssertEqual(fixture.trackBatchSizes.count, 5 + 4 + 2 * 4)
        XCTAssertEqual(fixture.titles, ["A", "B", "A", "D"])
        XCTAssertEqual(fixture.state, "STOPPED")
        XCTAssertTrue(fixture.mutations.isEmpty)
        XCTAssertFalse(TrialFile.needsRestore(file))
    }

    func testTrackBatchesAdaptToSizeAndUseRevisionGuardedSingletons() async throws {
        for maximum in [4, 0] {
            let fixture = SpeakerFixture()
            fixture.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
            fixture.maximumTrackBatchSize = maximum
            let player = try await fixture.connect()
            let file = directory.appendingPathComponent(UUID().uuidString + ".json")
            try TrialFile.save(try await player.snapshot(fixture.group), at: file)
            let favorites = try await player.applePlaylistFavorites()
            try await player.playFavorite(try XCTUnwrap(favorites.first), order: .reverse, fallbackTracks: playlistTracks(), file: file)
            if maximum == 4 { XCTAssertEqual(fixture.trackBatchSizes, [16, 8, 4, 4, 4, 4, 2]) }
            else { XCTAssertEqual(fixture.mutations.filter { $0 == "AddURI" }.count, 18) }
            XCTAssertEqual(fixture.titles.count, 22)
            try await player.restore(file: file)
            XCTAssertEqual(fixture.titles.count, 4)
        }
    }

    func testTrackBatchesGrowAgainAfterOneLargeRequestWasRejected() async throws {
        let fixture = SpeakerFixture()
        fixture.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        fixture.rejectFirstTrackBatch = true
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        let tracks = (1...80).map { ApplePlaylistTrack(identifiers: [String($0)], title: "Song", artist: "Artist") }
        try await player.playFavorite(try XCTUnwrap(favorites.first), order: .reverse, fallbackTracks: tracks, file: file)
        XCTAssertEqual(fixture.trackBatchSizes, [16, 8, 8, 8, 8, 16, 16, 16])
        XCTAssertEqual(fixture.titles.count, 84)
        try await player.restore(file: file)
    }

    func testTransientRejectedSongIsRetriedOnlyIfStillUnchangedAfterDelay() async throws {
        for externalEdit in [false, true] {
            let fixture = SpeakerFixture()
            fixture.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
            fixture.maximumTrackBatchSize = 0
            fixture.temporaryQueueSongRejections = 1
            fixture.editAfterCheckingRejectedSong = externalEdit
            let player = try await fixture.connect()
            let file = directory.appendingPathComponent(UUID().uuidString + ".json")
            try TrialFile.save(try await player.snapshot(fixture.group), at: file)
            let favorites = try await player.applePlaylistFavorites()
            let favorite = try XCTUnwrap(favorites.first)
            let tracks = [ApplePlaylistTrack(identifiers: ["101"], title: "Song", artist: "Artist")]
            if externalEdit {
                do {
                    try await player.playFavorite(favorite, order: .original, fallbackTracks: tracks, file: file)
                    XCTFail("Retried after an edit during backoff")
                } catch {}
                XCTAssertEqual(fixture.trackBatchSizes, [1, 1])
                XCTAssertTrue(fixture.mutations.isEmpty)
                XCTAssertEqual(fixture.titles.last, "Outside edit")
            } else {
                try await player.playFavorite(favorite, order: .original, fallbackTracks: tracks, file: file)
                XCTAssertEqual(fixture.trackBatchSizes, [1, 1, 1])
                XCTAssertEqual(fixture.titles, ["A", "B", "A", "D", "101"])
                try await player.restore(file: file)
            }
        }
    }

    func testCancellationBetweenVerifiedBatchesRestoresOriginalPausedQueue() async throws {
        let fixture = SpeakerFixture()
        fixture.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        fixture.state = "PAUSED_PLAYBACK"
        fixture.stopWhenRemovingCurrentTrack = true
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        let favorite = try XCTUnwrap(favorites.first)
        let tracks = playlistTracks()
        let run = Task {
            try await player.playFavorite(favorite, order: .reverse, fallbackTracks: tracks, file: file) { _, _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { _ = try await run.value; XCTFail("Expected cancellation") } catch is CancellationError {}
        XCTAssertEqual(fixture.trackBatchSizes, [16])
        XCTAssertEqual(fixture.titles, ["A", "B", "A", "D"])
        XCTAssertEqual(fixture.state, "PAUSED_PLAYBACK")
        XCTAssertEqual(fixture.track, 2)
        XCTAssertEqual(fixture.elapsed, "0:00:07")
        XCTAssertEqual(fixture.mutations.suffix(2), ["Play", "Pause"])
        XCTAssertFalse(TrialFile.needsRestore(file))
    }

    func testLostLaterBatchResponsePreservesUnverifiedRange() async throws {
        let fixture = SpeakerFixture()
        fixture.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        fixture.loseTrackBatchReply = 2
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        do {
            try await player.playFavorite(try XCTUnwrap(favorites.first), order: .original, fallbackTracks: playlistTracks(), file: file)
            XCTFail("Ignored a lost response")
        } catch {}
        do { try await player.restore(file: file); XCTFail("Removed an unknown batch") } catch {}
        XCTAssertEqual(fixture.titles.count, 22)
        XCTAssertFalse(fixture.mutations.contains("RemoveTrackRangeFromQueue"))
        XCTAssertTrue(TrialFile.needsRestore(file))
    }

    func testSongsWithoutAnIdentifierAreSkippedInOrder() async throws {
        let fixture = SpeakerFixture()
        fixture.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        let addressable = playlistTracks()
        var tracks = addressable
        tracks.insert(ApplePlaylistTrack(identifiers: ["local-file"], title: "Local", artist: "Unknown"), at: 3)
        let original = fixture.titles
        let result = try await player.playFavorite(try XCTUnwrap(favorites.first), order: .original, fallbackTracks: tracks, file: file)
        XCTAssertEqual(result, PlaylistLoadResult(skipped: ["Local"]))
        XCTAssertEqual(fixture.trackBatchSizes, [16, 2])
        XCTAssertEqual(fixture.titles, original + addressable.map { $0.identifiers.first! })
        try await player.restore(file: file)
        XCTAssertEqual(fixture.titles, original)
    }

    func testPlaylistWithNoAddressableSongIsRefusedWithoutChanges() async throws {
        let fixture = SpeakerFixture()
        fixture.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        let tracks = [ApplePlaylistTrack(identifiers: ["local-file"], title: "Local", artist: "Unknown"),
                      ApplePlaylistTrack(identifiers: [], title: "Unmatched", artist: "Unknown")]
        do {
            try await player.playFavorite(try XCTUnwrap(favorites.first), order: .original, fallbackTracks: tracks, file: file)
            XCTFail("Played a playlist with no addressable song")
        } catch {
            let rejection = try XCTUnwrap(error as? PlaylistRejectedError)
            XCTAssertEqual(rejection.songCount, tracks.count)
            XCTAssertEqual(rejection.reason, .noAddressableSongs)
        }
        XCTAssertTrue(fixture.trackBatchSizes.isEmpty)
        XCTAssertTrue(fixture.mutations.isEmpty)
        XCTAssertFalse(TrialFile.needsRestore(file))
    }

    func testFavoriteWithoutAnAccountDescriptorIsRefusedForThatReason() async throws {
        let fixture = SpeakerFixture()
        fixture.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        fixture.favoriteDescriptor = ""
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        let tracks = playlistTracks()
        do {
            try await player.playFavorite(try XCTUnwrap(favorites.first), order: .original, fallbackTracks: tracks, file: file)
            XCTFail("Played a playlist whose favorite cannot address its songs")
        } catch {
            // Every song is addressable, so the message must not blame Apple Music's song IDs.
            let rejection = try XCTUnwrap(error as? PlaylistRejectedError)
            XCTAssertEqual(rejection.songCount, tracks.count)
            XCTAssertEqual(rejection.reason, .unusableReference)
        }
        XCTAssertTrue(fixture.trackBatchSizes.isEmpty)
        XCTAssertFalse(TrialFile.needsRestore(file))
    }

    func testAddressableSongsMatchTheSongsLoadedOneAtATime() {
        func track(_ ids: Set<String>) -> ApplePlaylistTrack { ApplePlaylistTrack(identifiers: ids, title: "", artist: "") }
        XCTAssertTrue(track(["1440833098"]).isAddressable)
        XCTAssertTrue(track(["i.AbC-12_x"]).isAddressable)
        XCTAssertTrue(track(["1440833098", "i.A", "i.B"]).isAddressable)
        XCTAssertFalse(track([]).isAddressable)
        XCTAssertFalse(track(["local-file"]).isAddressable)
        XCTAssertFalse(track(["0123"]).isAddressable)
        XCTAssertFalse(track(["1", "2"]).isAddressable)
        XCTAssertFalse(track(["i.A", "i.B"]).isAddressable)
        XCTAssertFalse(track(["i.", "i.a b"]).isAddressable)
    }

    func testAVTransportOnlyAppendKeepsRestoreEvidence() async throws {
        let fixture = SpeakerFixture()
        fixture.supportsQueueAppend = false
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        try await player.playFavorite(try XCTUnwrap(favorites.first), reversed: false, file: file)
        XCTAssertEqual(fixture.appendRequests, ["AddMultipleURIsToQueue"])
        try await player.restore(file: file)
        XCTAssertEqual(fixture.titles, ["A", "B", "A", "D"])
    }

    func testRestoringOlderRejectedAppendLeavesSubsequentPlaybackAlone() async throws {
        let fixture = SpeakerFixture()
        let (player, file) = try await setupTrial(fixture)
        let before = try TrialFile.load(file)
        let rejected = Recovery(captured: before.captured, coordinator: player.id, originalTransport: before.transport,
                                order: before.listing.identities, revision: before.listing.updateID, awaitingAppend: true)
        try TrialFile.write(rejected, at: file.appendingPathExtension("recovery"), replace: false)
        fixture.state = "PLAYING"
        fixture.track = 3
        try await player.restore(file: file)
        XCTAssertTrue(fixture.mutations.isEmpty)
        XCTAssertEqual(fixture.state, "PLAYING")
        XCTAssertEqual(fixture.track, 3)
        XCTAssertFalse(TrialFile.needsRestore(file))
    }

    func testRestoringPausedRadioChecksTheModeAfterReselectingTheStation() async throws {
        let fixture = SpeakerFixture()
        let station = "x-sonosapi-radio:station"
        fixture.source = station
        fixture.state = "PAUSED_PLAYBACK"
        fixture.mode = "NORMAL"
        fixture.modeOnSelectingSource[station] = "REPEAT_ALL"
        let (player, file) = try await setupTrial(fixture)
        let favorites = try await player.applePlaylistFavorites()
        try await player.playFavorite(try XCTUnwrap(favorites.first), reversed: true, file: file)
        try await player.restore(file: file)
        XCTAssertEqual(fixture.source, station)
        XCTAssertEqual(fixture.mode, "NORMAL")
        XCTAssertEqual(fixture.state, "PAUSED_PLAYBACK")
        XCTAssertFalse(TrialFile.needsRestore(file))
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
