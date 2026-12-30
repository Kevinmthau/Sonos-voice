import XCTest
@testable import SonosLAN

private actor StationProgressLog {
    private(set) var entries: [StationQueue] = []
    func record(_ queue: StationQueue) { entries.append(queue) }
}

final class StationPlaybackTests: XCTestCase {
    private func songs(_ ids: [String]) -> [ApplePlaylistTrack] {
        ids.map { ApplePlaylistTrack(identifiers: [$0], title: "Song \($0)") }
    }

    private func start(_ speaker: Speaker, ids: [String]) async throws -> StationQueue {
        let log = StationProgressLog()
        let before = try await speaker.stationSnapshot(expectedRooms: [speaker.id])
        try await speaker.playStationTracks(songs(ids), replacing: before) { await log.record($0) }
        let last = await log.entries.last
        return try XCTUnwrap(last)
    }

    private func expectLostOwnership(_ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async throws {
        do {
            try await body()
            XCTFail("Acted on a queue we no longer own", file: file, line: line)
        } catch is CancellationError {}
    }

    func testImmediateOrderedStartAndProgressExcludeRefusalsAndCurrentSong() async throws {
        for fromQueue in [true, false] {
            let home = FixtureHousehold([["Kitchen", "Den"]])
            home.refusedSongs = ["11", "13"]
            let speaker = try await home.speaker("Kitchen")
            let player = home["Kitchen"]
            player.queue = ["10", "20", "30"]
            player.track = 1
            player.played = 75
            player.playMode = "SHUFFLE"
            player.source = fromQueue ? player.queueURI : "x-sonosapi-radio:radio%3ara.10?sid=204"
            player.state = "PLAYING"
            let snapshot = try await speaker.stationSnapshot(expectedRooms: Set(home.players.map(\.id)))
            XCTAssertEqual(snapshot.householdID, home.householdID)
            XCTAssertEqual(snapshot.playing.elapsed, 75)
            XCTAssertEqual(snapshot.playing.queueIndex, fromQueue ? 1 : nil)
            let log = StationProgressLog()
            let result = try await Speaker.$songRetryDelay.withValue(0) {
                let ids = fromQueue ? ["10", "11", "12", "13", "14", "15"] : ["11", "12", "13", "14", "15"]
                return try await speaker.playStationTracks(songs(ids), replacing: snapshot) { receipt in
                    XCTAssertEqual(player.queue, receipt.catalogIDs)
                    XCTAssertEqual(player.revision, receipt.revision)
                    XCTAssertEqual(player.state, "PLAYING")
                    await log.record(receipt)
                }
            }
            XCTAssertEqual(result.added, 3)
            XCTAssertEqual(result.skipped, fromQueue ? ["Song 10", "Song 11", "Song 13"] : ["Song 11", "Song 13"])
            let receipts = await log.entries
            XCTAssertEqual(receipts.map(\.catalogIDs), [["12"], ["12", "14"], ["12", "14", "15"]])
            XCTAssertEqual(player.queue, ["12", "14", "15"])
            XCTAssertEqual(player.track, 1)
            XCTAssertEqual(player.source, player.queueURI)
            XCTAssertEqual(player.playMode, "NORMAL")
            XCTAssertEqual(player.log.filter { $0 == "SetAVTransportURI" }.count, fromQueue ? 0 : 1)
            XCTAssertEqual(player.log.filter { $0 == "Play" }.count, 1)
            XCTAssertFalse(player.log.contains(where: { $0.contains("Volume") }))
            XCTAssertEqual(home["Den"].log, [])
        }
    }

    func testEmptyAndRefusedListsLeavePreviousMusicAlone() async throws {
        let home = FixtureHousehold([["Office"]])
        let player = home["Office"]
        player.queue = ["1"]
        player.source = "x-sonosapi-radio:radio%3ara.123?sid=204"
        player.state = "PLAYING"
        home.refusedSongs = ["2", "3"]
        let speaker = try await home.speaker("Office")
        let before = try await speaker.stationSnapshot(expectedRooms: [player.id])
        let empty = try await speaker.playStationTracks([], replacing: before)
        XCTAssertEqual(empty.added, 0)
        let refused = try await Speaker.$songRetryDelay.withValue(0) {
            try await speaker.playStationTracks(songs(["2", "3"]), replacing: before) { _ in XCTFail("Reported refused song") }
        }
        XCTAssertEqual(refused.added, 0)
        XCTAssertEqual(refused.skipped, ["Song 2", "Song 3"])
        home.refusedSongs = ["2", "3", "4", "5", "6"]
        do {
            try await Speaker.$songRetryDelay.withValue(0) {
                try await speaker.playStationTracks(songs(["2", "3", "4", "5", "6"]), replacing: before) { _ in XCTFail("Reported refused song") }
            }
            XCTFail("Five consecutive refusals should still stop a start")
        } catch is SonosError {}
        XCTAssertEqual(player.source, before.source)
        XCTAssertEqual(player.state, "PLAYING")
        XCTAssertEqual(player.queue, ["1"])
        XCTAssertEqual(player.log, [])
    }

    func testChangedSourceGroupHouseholdOrQueueWhilePlanningCancelsStart() async throws {
        for change in ["source", "rooms", "household", "revision", "coordinator"] {
            let home = FixtureHousehold([["Kitchen"], ["Den"]])
            let player = home["Kitchen"]
            player.queue = ["1", "2"]
            let speaker = try await home.speaker("Kitchen")
            let snapshot = try await speaker.stationSnapshot(expectedRooms: [player.id])
            switch change {
            case "source": player.source = "x-sonos-htastream:tv"
            case "rooms": home.join("Den", to: "Kitchen")
            case "household": home.householdID = "New"
            case "revision": player.queue = ["2", "1"]
            default: home.join("Kitchen", to: "Den")
            }
            try await expectLostOwnership {
                try await speaker.playStationTracks(songs(["3"]), replacing: snapshot)
            }
            XCTAssertEqual(player.log, [], change)
            XCTAssertEqual(home["Den"].log, [], change)
        }
    }

    func testMusicThatGoesOnOrEndsByItselfWhilePlanningDoesNotCancelTheStart() async throws {
        for end in ["next song", "end of the queue", "next song of a station"] {
            let home = FixtureHousehold([["Kitchen"]])
            let player = home["Kitchen"]
            player.queue = ["1", "2"]
            player.source = player.queueURI
            player.track = 1
            player.state = "PLAYING"
            if end == "next song of a station" {
                player.source = "x-sonosapi-radio:radio%3ara.10?sid=204"
                player.streamTrack = "x-sonosprog-http:song%3a10.mp4?sid=204"
            }
            let speaker = try await home.speaker("Kitchen")
            let snapshot = try await speaker.stationSnapshot(expectedRooms: [player.id])
            switch end {
            case "next song": player.track = 2
            case "end of the queue": player.state = "STOPPED"
            default: player.streamTrack = "x-sonosprog-http:song%3a11.mp4?sid=204"
            }
            let result = try await speaker.playStationTracks(songs(["3", "4"]), replacing: snapshot)
            XCTAssertEqual(result.added, 2, end)
            XCTAssertEqual(player.queue, ["3", "4"], end)
            XCTAssertEqual(player.state, "PLAYING", end)
            XCTAssertEqual(player.source, player.queueURI, end)
        }
    }

    func testMusicPausedOrStartedBySomeoneWhilePlanningCancelsTheStart() async throws {
        let station = "x-sonosapi-radio:radio%3ara.10?sid=204"
        for (source, before, after) in [(nil, "PLAYING", "PAUSED_PLAYBACK"), (nil, "PAUSED_PLAYBACK", "PLAYING"),
                                        // A station that is paused can say that it has stopped.
                                        (station, "PLAYING", "STOPPED")] {
            let home = FixtureHousehold([["Kitchen"]])
            let player = home["Kitchen"]
            player.queue = ["1", "2"]
            player.source = source ?? player.queueURI
            player.track = 1
            player.state = before
            let speaker = try await home.speaker("Kitchen")
            let snapshot = try await speaker.stationSnapshot(expectedRooms: [player.id])
            player.state = after
            try await expectLostOwnership {
                try await speaker.playStationTracks(songs(["3"]), replacing: snapshot)
            }
            XCTAssertEqual(player.log, [], "\(before) to \(after)")
            XCTAssertEqual(player.queue, ["1", "2"])
        }
    }

    func testOnlyAQueueThatStopsWhereItEndsCountsAsEnded() async throws {
        // A queue that has ended is at no song, back at its first or still at its last. Elsewhere someone has stopped it.
        for (track, hasEnded) in [(0, true), (1, true), (2, false), (3, true)] {
            let home = FixtureHousehold([["Kitchen"]])
            let player = home["Kitchen"]
            player.queue = ["1", "2", "3"]
            player.source = player.queueURI
            player.track = 2
            player.state = "PLAYING"
            let speaker = try await home.speaker("Kitchen")
            let snapshot = try await speaker.stationSnapshot(expectedRooms: [player.id])
            player.state = "STOPPED"
            player.track = track
            if hasEnded {
                try await speaker.playStationTracks(songs(["4"]), replacing: snapshot)
                XCTAssertEqual(player.queue, ["4"], "Track \(track)")
                XCTAssertEqual(player.state, "PLAYING", "Track \(track)")
            } else {
                try await expectLostOwnership {
                    try await speaker.playStationTracks(songs(["4"]), replacing: snapshot)
                }
                XCTAssertEqual(player.log, [], "Track \(track)")
                XCTAssertEqual(player.queue, ["1", "2", "3"], "Track \(track)")
                XCTAssertEqual(player.state, "STOPPED", "Track \(track)")
            }
        }
    }

    func testChangesDuringStartupNeverClearAnotherQueueOrSendPlay() async throws {
        for action in ["AddMultipleURIsToQueue", "SetAVTransportURI", "SetPlayMode", "RemoveTrackRangeFromQueue", "Seek"] {
            let home = FixtureHousehold([["Office"]])
            let player = home["Office"]
            let speaker = try await home.speaker("Office")
            player.queue = ["1", "2"]
            player.playMode = "SHUFFLE"
            player.afterAction = { player, step in
                if action == step { player.queue = ["41", "42", "43"] }
            }
            let snapshot = try await speaker.stationSnapshot(expectedRooms: [player.id])
            try await expectLostOwnership {
                try await speaker.playStationTracks(songs(["3", "4"]), replacing: snapshot)
            }
            XCTAssertEqual(player.log.last, action)
            XCTAssertEqual(player.queue, ["41", "42", "43"])
        }
    }

    func testLostRepliesAreReconciledBeforeRetrying() async throws {
        for after in [0, 2] {
            for lands in [true, false] {
                let home = FixtureHousehold([["Office"]])
                let player = home["Office"]
                player.queue = ["7", "8"]
                player.losesSongReplies = (after: after, count: 1, lands: lands)
                let speaker = try await home.speaker("Office")
                let receipt = try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
                    try await start(speaker, ids: ["1", "2", "3", "4"])
                }
                XCTAssertEqual(receipt.catalogIDs, ["1", "2", "3", "4"])
                XCTAssertEqual(player.queue, receipt.catalogIDs)
                XCTAssertEqual(player.songsAdded, 4)
                XCTAssertEqual(player.log.filter { $0 == "Play" }.count, 1)
            }
        }
    }

    func testReturnAndRefillAreIdempotentWithoutRestarting() async throws {
        let home = FixtureHousehold([["Office"]])
        let player = home["Office"]
        let speaker = try await home.speaker("Office")
        let original = try await start(speaker, ids: ["1", "2", "3"])
        let persisted = try JSONEncoder().encode(original)
        player.track = 3
        player.played = 35
        player.log = []
        let returned = try await home.speaker("Office")
        let restored = try JSONDecoder().decode(StationQueue.self, from: persisted)
        let verified = try await returned.verifyStationQueue(restored)
        XCTAssertEqual(verified.queueIndex, 3)
        XCTAssertEqual(verified.elapsed, 35)
        let log = StationProgressLog()
        let added = try await returned.appendStationTracks(songs(["2", "4", "4", "5"]), to: restored) { await log.record($0) }
        XCTAssertEqual(added.added, 2)
        XCTAssertEqual(player.queue, ["1", "2", "3", "4", "5"])
        XCTAssertEqual(player.track, 3)
        XCTAssertEqual(player.played, 35)
        try await expectLostOwnership {
            try await returned.appendStationTracks(songs(["4", "5"]), to: restored)
        }
        let entries = await log.entries
        let latest = try XCTUnwrap(entries.last)
        XCTAssertEqual(latest.catalogIDs, player.queue)
        let retried = try await returned.appendStationTracks(songs(["4", "5"]), to: latest)
        XCTAssertEqual(retried.added, 0)
        XCTAssertEqual(player.log, ["AddMultipleURIsToQueue", "AddMultipleURIsToQueue"])
        player.state = "STOPPED"
        player.track = 0
        let ended = try await returned.verifyStationQueue(latest)
        XCTAssertNil(ended.queueIndex)
        do {
            try await returned.appendStationTracks(songs(["6"]), to: latest)
            XCTFail("Added to a stopped queue")
        } catch is StationEnded {}
        XCTAssertEqual(player.state, "STOPPED")
        XCTAssertEqual(player.queue, latest.catalogIDs)
        XCTAssertTrue(player.log.allSatisfy { $0 == "AddMultipleURIsToQueue" })
    }

    func testLostPlayReplyAndStopMidRefillDoNotSendAnotherPlay() async throws {
        let home = FixtureHousehold([["Office"]])
        let player = home["Office"]
        let speaker = try await home.speaker("Office")
        player.losesPlayReplies = (count: 1, lands: true)
        let original = try await start(speaker, ids: ["1", "2"])
        player.afterAction = { player, action in
            if action == "AddMultipleURIsToQueue" { player.state = "STOPPED" }
        }
        do {
            try await speaker.appendStationTracks(songs(["3", "4", "5"]), to: original)
            XCTFail("Continued filling a stopped queue")
        } catch is StationEnded {}
        XCTAssertEqual(player.queue, ["1", "2", "3"])
        XCTAssertEqual(player.log.filter { $0 == "Play" }.count, 1)
        XCTAssertEqual(player.state, "STOPPED")
    }

    func testSkipDoesNotAdvanceAgainAfterTrackChangesDuringVerification() async throws {
        let home = FixtureHousehold([["Office"]])
        let player = home["Office"]
        let speaker = try await home.speaker("Office")
        let queue = try await start(speaker, ids: ["1", "2", "3"])
        for _ in 0..<2 { _ = try await speaker.nowPlaying() }
        player.log = []
        player.afterAction = { player, action in
            if action == "GetPositionInfo" { player.track = 2 }
        }
        try await speaker.skipStationTrack(in: queue, at: 1)
        XCTAssertEqual(player.track, 2)
        XCTAssertEqual(player.log, [])
    }

    func testExternalChangesCancelRefillAndSkipEvenWithTheSameLastSong() async throws {
        for change in ["queue", "mode", "source", "group", "household"] {
            let home = FixtureHousehold([["Office"], ["Den"]])
            let player = home["Office"]
            let speaker = try await home.speaker("Office")
            let original = try await start(speaker, ids: ["1", "2", "3"])
            player.log = []
            player.afterAction = { player, action in
                guard action == "AddMultipleURIsToQueue" else { return }
                switch change {
                case "queue": player.queue = ["1", "8", "3", "4"]
                case "mode": player.playMode = "REPEAT_ALL"
                case "source": player.source = "x-sonos-htastream:tv"
                case "group": player.household.join("Den", to: "Office")
                default: player.household.householdID = "Other"
                }
            }
            let log = StationProgressLog()
            try await expectLostOwnership {
                try await speaker.appendStationTracks(songs(["4", "5", "6"]), to: original) { await log.record($0) }
            }
            let entries = await log.entries
            let latest = try XCTUnwrap(entries.last)
            try await expectLostOwnership {
                try await speaker.skipStationTrack(in: latest, at: 1)
            }
            XCTAssertEqual(player.log, ["AddMultipleURIsToQueue"], change)
            XCTAssertEqual(home["Den"].log, [])
        }
    }

    func testIdenticalRevisionsCannotHideAChangedSongOnALaterPage() async throws {
        let home = FixtureHousehold([["Office"]])
        let speaker = try await home.speaker("Office")
        let ids = (1...105).map(String.init)
        let queue = try await start(speaker, ids: ids)
        _ = try await speaker.verifyStationQueue(queue)
        // A reboot may reuse the same revision. Simulate a new speaker process with the same identity,
        // count, current song and tail, but a different song in the second page.
        let restarted = FixtureHousehold([["Office"]])
        let replacement = try await restarted.speaker("Office")
        var other = ids
        other[101] = "999"
        let after = try await start(replacement, ids: other)
        XCTAssertEqual(queue.revision, after.revision)
        restarted["Office"].log = []
        try await expectLostOwnership {
            try await replacement.appendStationTracks(songs(["106"]), to: queue)
        }
        XCTAssertEqual(restarted["Office"].log, [])
    }

    func testCancelledLoadAndLostConnectionOnlyResumeFromVerifiedReceipt() async throws {
        let home = FixtureHousehold([["Office"]])
        let player = home["Office"]
        let speaker = try await home.speaker("Office")
        let log = StationProgressLog()
        let snapshot = try await speaker.stationSnapshot(expectedRooms: [player.id])
        let task = Task {
            try await speaker.playStationTracks(songs(["1", "2", "3"]), replacing: snapshot) { receipt in
                await log.record(receipt)
                if receipt.catalogIDs.count == 2 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        try await expectLostOwnership { _ = try await task.value }
        XCTAssertEqual(player.queue, ["1", "2"])
        let entries = await log.entries
        let latest = try XCTUnwrap(entries.last)
        player.log = []
        player.losesRequests["GetHouseholdID"] = 1
        do {
            try await speaker.appendStationTracks(songs(["3"]), to: latest)
            XCTFail("Sent additions to an unverified speaker")
        } catch is URLError {}
        XCTAssertEqual(player.log, [])
        try await speaker.appendStationTracks(songs(["2", "3"]), to: latest)
        XCTAssertEqual(player.queue, ["1", "2", "3"])
        XCTAssertEqual(player.log, ["AddMultipleURIsToQueue"])
    }

    func testSkipChecksCurrentTrackAndPausesOnLastSong() async throws {
        let home = FixtureHousehold([["Office"]])
        let player = home["Office"]
        let speaker = try await home.speaker("Office")
        let receipt = try await start(speaker, ids: ["1", "2"])
        player.log = []
        for _ in 0..<2 { _ = try await speaker.nowPlaying() }
        try await speaker.skipStationTrack(in: receipt, at: 1)
        try await speaker.skipStationTrack(in: receipt, at: 1)
        XCTAssertEqual(player.track, 2)
        try await speaker.skipStationTrack(in: receipt, at: 2)
        try await speaker.skipStationTrack(in: receipt, at: 2)
        XCTAssertEqual(player.log, ["Next", "Pause"])
    }
}
