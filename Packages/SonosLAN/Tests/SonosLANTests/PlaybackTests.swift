import XCTest
@testable import SonosLAN

final class PlaybackTests: XCTestCase {
    private let catalog = ApplePlaylistID("pl.abc123")!
    private let personal = ApplePlaylistID("p.XyZ789")!

    private func songs(_ ids: [String]) -> @Sendable () async throws -> [ApplePlaylistTrack] {
        { ids.map { ApplePlaylistTrack(identifiers: [$0], title: "Song \($0)") } }
    }

    func testPlaylistReplacesTheQueueAndPlays() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["pl.abc123"] = ["10", "11", "12", "13"]
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2", "3"]
        kitchen.playMode = "SHUFFLE"

        let result = try await home.speaker("Kitchen").playApplePlaylist([catalog], title: "Dinner & Jazz")

        XCTAssertEqual(result, PlaylistResult(added: 4, skipped: []))
        XCTAssertEqual(kitchen.queue, ["10", "11", "12", "13"])
        XCTAssertEqual(kitchen.source, kitchen.queueURI)
        XCTAssertEqual(kitchen.state, "PLAYING")
        XCTAssertEqual(kitchen.track, 1)
        XCTAssertEqual(kitchen.playMode, "NORMAL")
        // With no account on record, Sonos is addressed with the service's generic token.
        XCTAssertEqual(kitchen.requested.first?.uri, "x-rincon-cpcontainer:1006206cplaylist%3apl.abc123")
        let didl = try Element.parse(kitchen.requested[0].metadata)
        XCTAssertEqual(didl.descendants("desc").first?.text, "SA_RINCON52231_X_#Svc52231-0-Token")
        XCTAssertEqual(didl.descendants("title").first?.text, "Dinner & Jazz")
        XCTAssertEqual(didl.descendants("item").first?.attributes["id"], "1006206cplaylist%3apl.abc123")
    }

    func testPlaylistUsesTheAccountSonosFavoritesName() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["pl.abc123"] = ["10"]
        home.playlists["p.XyZ789"] = ["20"]
        let saved = "<DIDL-Lite xmlns:upnp=\"urn:upnp\"><item><upnp:class>object.container.playlistContainer</upnp:class><desc>SA_RINCON52231_X_#Svc52231-9f8e-Token</desc></item></DIDL-Lite>"
        home.favorites = [("Mine", "x-rincon-cpcontainer:1006206clibraryplaylist%3ap.XyZ789?sid=204&flags=8300&sn=7", saved)]
        let kitchen = home["Kitchen"]

        // A playlist that is itself a favorite is asked for exactly as the favorite names it.
        try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine")
        XCTAssertEqual(kitchen.requested.last?.uri, "x-rincon-cpcontainer:1006206clibraryplaylist%3ap.XyZ789?sid=204&flags=8300&sn=7")
        XCTAssertEqual(kitchen.requested.last?.metadata, saved)

        // Any other playlist borrows that favorite's account.
        try await home.speaker("Kitchen").playApplePlaylist([catalog], title: "Jazz")
        XCTAssertEqual(kitchen.requested.last?.uri, "x-rincon-cpcontainer:1006206cplaylist%3apl.abc123?sid=204&flags=8300&sn=7")
        XCTAssertEqual(try Element.parse(kitchen.requested.last!.metadata).descendants("desc").first?.text, "SA_RINCON52231_X_#Svc52231-9f8e-Token")
        XCTAssertEqual(kitchen.queue, ["10"])
    }

    func testPlaylistSavedAsAFavoritePlaysWhenSeveralAccountsAreLinked() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["p.XyZ789"] = ["20"]
        home.playlists["pl.abc123"] = ["10"]
        func didl(_ token: String) -> String {
            "<DIDL-Lite xmlns:upnp=\"urn:upnp\"><item><upnp:class>object.container.playlistContainer</upnp:class><desc>\(token)</desc></item></DIDL-Lite>"
        }
        home.favorites = [
            ("Mine", "x-rincon-cpcontainer:1006206clibraryplaylist%3ap.XyZ789?sid=204&flags=8300&sn=7", didl("SA_RINCON52231_X_#Svc52231-aaaa-Token")),
            ("Other", "x-rincon-cpcontainer:1006206cplaylist%3apl.other1?sid=204&flags=8300&sn=9", didl("SA_RINCON52231_X_#Svc52231-bbbb-Token"))
        ]

        let result = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine")
        XCTAssertEqual(result.added, 1)
        XCTAssertEqual(home["Kitchen"].requested.last?.uri, "x-rincon-cpcontainer:1006206clibraryplaylist%3ap.XyZ789?sid=204&flags=8300&sn=7")

        // A playlist with no favorite of its own still needs the account to be chosen.
        do {
            try await home.speaker("Kitchen").playApplePlaylist([catalog], title: "Jazz")
            XCTFail("Played with an ambiguous account")
        } catch {
            XCTAssertTrue(error.localizedDescription.hasPrefix("Several Apple Music accounts"))
        }
    }

    func testAFailedStartIsNotTakenForARefusedPlaylist() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["pl.abc123"] = ["10", "11"]
        home.playlists["p.XyZ789"] = ["20"]
        let kitchen = home["Kitchen"]
        kitchen.faulting = ["Seek"]
        do {
            try await home.speaker("Kitchen").playApplePlaylist([catalog, personal], title: "Jazz", songs: songs(["30"]))
            XCTFail("Started without seeking")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Sonos added “Jazz” to the queue but could not start it (error 701). Try playing it again.")
        }
        // The other ID and the songs were not tried, so the playlist was added once.
        XCTAssertEqual(kitchen.queue, ["10", "11"])
        XCTAssertEqual(kitchen.log.filter { $0.hasPrefix("Add") }, ["AddURIToQueue"])
    }

    /// The rooms are looked at again right before Sonos is asked for the playlist.
    func testRoomsThatCannotBeConfirmedAreNotTakenForARefusedPlaylist() async throws {
        for regrouping in [true, false] {
            let home = FixtureHousehold([["Kitchen", "Den"]])
            home.playlists["pl.abc123"] = ["10", "11"]
            let kitchen = home["Kitchen"]
            let speaker = try await home.speaker("Kitchen")
            if regrouping {
                home.incompleteReadingsAfter(1, count: 4)
            } else {
                kitchen.afterAction = { kitchen, action in if action == "GetZoneGroupState" { kitchen.losesRequests[action] = 1 } }
            }
            do {
                try await speaker.playApplePlaylist([catalog, personal], title: "Jazz", expectedRooms: Set(home.players.map(\.id)), songs: songs(["30"]))
                XCTFail("Played in rooms that were not confirmed")
            } catch {
                if regrouping {
                    XCTAssertEqual(error.localizedDescription, "Sonos is still regrouping rooms. Try again in a moment.")
                } else {
                    XCTAssertEqual(error.localizedDescription, "Sonos did not answer, so “Jazz” was not added. Try playing it again.")
                }
            }
            XCTAssertFalse(kitchen.wasAsked)
            XCTAssertEqual(kitchen.log, [])
        }
    }

    func testTriesThePlaylistsOtherIDWhenSonosRefusesTheFirst() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["p.XyZ789"] = ["20", "21"]
        let result = try await home.speaker("Kitchen").playApplePlaylist([catalog, personal], title: "Mine")
        XCTAssertEqual(result.added, 2)
        XCTAssertEqual(home["Kitchen"].queue, ["20", "21"])
    }

    func testShuffleStartsOnARandomSong() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["pl.abc123"] = ["10", "11", "12"]
        let kitchen = home["Kitchen"]
        var opened: Set<String> = []
        for _ in 0..<40 {
            try await home.speaker("Kitchen").playApplePlaylist([catalog], title: "Jazz", order: .shuffled)
            XCTAssertEqual(kitchen.playMode, "SHUFFLE_NOREPEAT")
            XCTAssertEqual(kitchen.state, "PLAYING")
            // Whichever song it starts on, all the others follow.
            XCTAssertEqual(kitchen.upNext.count, 2)
            opened.formUnion(Set(kitchen.queue).subtracting(kitchen.upNext))
        }
        XCTAssertEqual(opened, ["10", "11", "12"])
    }

    func testAQueueLeftOnShuffleMakesWayForTheNextPlaylist() async throws {
        // With shuffle on, Sonos numbers the songs in another order than the one they were added in. A station can be
        // playing meanwhile.
        for station in [false, true] {
            for (order, list) in [(PlaylistOrder.original, 5), (.reversed, 5), (.shuffled, 5), (.original, long.count), (.reversed, long.count)] {
                let home = FixtureHousehold([["Kitchen"]])
                let kitchen = home["Kitchen"]
                let ids = Array(long.prefix(list))
                home.playlists["p.XyZ789"] = ids
                kitchen.queue = ["1", "2", "3", "4", "5", "6"]
                kitchen.source = kitchen.queueURI
                kitchen.track = 3
                kitchen.playMode = "SHUFFLE_NOREPEAT"
                if station { kitchen.source = "x-sonosapi-radio:radio%3ara.1?sid=204" }

                try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", order: order, songs: songs(ids))

                let what = "\(order), \(list) songs, station: \(station)"
                if order == .reversed { XCTAssertEqual(kitchen.queue, ids.reversed(), what) } else { XCTAssertEqual(kitchen.queue, ids, what) }
                XCTAssertEqual(kitchen.upNext.count, ids.count - 1, what)
                XCTAssertEqual(kitchen.playMode, order == .shuffled ? "SHUFFLE_NOREPEAT" : "NORMAL", what)
                XCTAssertEqual(kitchen.state, "PLAYING", what)
            }
        }
    }

    func testReversePlaysTheLastSongAndTurnsTheQueueAroundBehindIt() async throws {
        for count in [1, 2, 5] {
            let home = FixtureHousehold([["Kitchen"]])
            let ids = (10..<(10 + count)).map(String.init)
            home.playlists["pl.abc123"] = ids
            let kitchen = home["Kitchen"]
            kitchen.queue = ["1", "2", "3"]
            kitchen.playMode = "SHUFFLE"

            let result = try await home.speaker("Kitchen").playApplePlaylist([catalog], title: "Jazz", order: .reversed)

            XCTAssertEqual(result, PlaylistResult(added: count, skipped: []))
            XCTAssertEqual(kitchen.queue, ids.reversed())
            // The last song went on playing, and now leads the queue.
            XCTAssertEqual(kitchen.track, 1)
            XCTAssertEqual(kitchen.state, "PLAYING")
            XCTAssertEqual(kitchen.playMode, "NORMAL")
            // The music does not wait for the songs to change places.
            XCTAssertEqual(kitchen.log.prefix(6), ["AddURIToQueue", "SetAVTransportURI", "SetPlayMode", "RemoveTrackRangeFromQueue", "Seek", "Play"])
            XCTAssertEqual(kitchen.log.dropFirst(6), ArraySlice(Array(repeating: "ReorderTracks", count: count - 1)))
        }
    }

    func testReverseGoesOnWhenSonosCannotPlayTheLastSong() async throws {
        // The last song is alone at the end of the queue when it is asked for, so there is none to go on to yet.
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["pl.abc123"] = ["10", "11", "12", "13"]
        home.unplayableSongs = ["13"]
        let kitchen = home["Kitchen"]
        let result = try await Speaker.$playCheckInterval.withValue(.milliseconds(1)) {
            try await home.speaker("Kitchen").playApplePlaylist([catalog], title: "Jazz", order: .reversed)
        }
        XCTAssertEqual(result.added, 4)
        XCTAssertEqual(kitchen.queue, ["13", "12", "11", "10"])
        XCTAssertEqual(kitchen.state, "PLAYING")
        XCTAssertEqual(kitchen.upNext, ["11", "10"])
    }

    func testReverseGoesOnWhenSonosRefusesToPlayTheLastSong() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["pl.abc123"] = ["10", "11", "12", "13"]
        let kitchen = home["Kitchen"]
        // Paused before, the speaker may still say so when it has refused to play.
        kitchen.state = "PAUSED_PLAYBACK"
        kitchen.faultingOnce = ["Play"]
        let progress = Progress()
        let result = try await home.speaker("Kitchen").playApplePlaylist([catalog], title: "Jazz", order: .reversed, progress: { await progress.record($0, $1) })
        XCTAssertEqual(result.added, 4)
        XCTAssertEqual(kitchen.queue, ["13", "12", "11", "10"])
        XCTAssertEqual(kitchen.state, "PLAYING")
        XCTAssertEqual(kitchen.upNext, ["11", "10"])
        // Nothing played while the queue was turned around, so nothing was reported as playing.
        let steps = await progress.steps
        XCTAssertEqual(steps, [])
    }

    func testReversePlaysWhenSonosRefusesToPlayTheLastSongOverOtherMusic() async throws {
        // Sonos goes on by itself with the song it was sent to, as music was playing. A station stops instead.
        for isStation in [false, true] {
            let home = FixtureHousehold([["Kitchen"]])
            home.playlists["pl.abc123"] = ["10", "11", "12", "13"]
            let kitchen = home["Kitchen"]
            kitchen.queue = ["1", "2"]
            kitchen.track = 2
            kitchen.source = isStation ? "x-sonosapi-stream:station" : kitchen.queueURI
            kitchen.state = "PLAYING"
            kitchen.faultingOnce = ["Play"]
            try await Speaker.$playCheckInterval.withValue(.milliseconds(1)) {
                _ = try await home.speaker("Kitchen").playApplePlaylist([catalog], title: "Jazz", order: .reversed)
            }
            XCTAssertEqual(kitchen.queue, ["13", "12", "11", "10"], "station: \(isStation)")
            XCTAssertEqual(kitchen.state, "PLAYING", "station: \(isStation)")
            XCTAssertEqual(kitchen.track, isStation ? 2 : 1, "station: \(isStation)")
        }
    }

    func testSaysWhenTheLastSongIsRefusedAndTheQueueHasChanged() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["pl.abc123"] = ["10", "11", "12", "13"]
        let kitchen = home["Kitchen"]
        kitchen.faultingOnce = ["Play"]
        kitchen.afterAction = { player, action in
            if action == "Seek" { player.queue.append("7") }
        }
        do {
            try await home.speaker("Kitchen").playApplePlaylist([catalog], title: "Jazz", order: .reversed)
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Sonos added “Jazz” to the queue but could not start it (error 701). Try playing it again.")
        }
        XCTAssertEqual(kitchen.queue, ["10", "11", "12", "13", "7"])
    }

    func testLeavesASongSomeoneStartsWhileARefusedPlaylistIsTurnedAround() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["pl.abc123"] = ["10", "11", "12", "13"]
        let kitchen = home["Kitchen"]
        kitchen.faultingOnce = ["Play"]
        // Someone plays song 10 from the Sonos app, which comes last in the end.
        kitchen.afterAction = { player, action in
            if action == "ReorderTracks", player.state != "PLAYING" {
                player.track = 1
                player.state = "PLAYING"
            }
        }
        try await home.speaker("Kitchen").playApplePlaylist([catalog], title: "Jazz", order: .reversed)
        XCTAssertEqual(kitchen.queue, ["13", "12", "11", "10"])
        XCTAssertEqual(kitchen.track, 4)
        XCTAssertEqual(kitchen.log.filter { $0 == "Play" }, [])
    }

    func testSaysWhenSonosPlaysNeitherEndOfAReversedPlaylist() async throws {
        for failing in [["Play"], ["Play", "ReorderTracks"]] {
            let home = FixtureHousehold([["Kitchen"]])
            home.playlists["pl.abc123"] = ["10", "11", "12", "13"]
            home["Kitchen"].faulting = Set(failing)
            do {
                try await home.speaker("Kitchen").playApplePlaylist([catalog], title: "Jazz", order: .reversed)
                XCTFail("Expected an error")
            } catch {
                XCTAssertEqual(error.localizedDescription, "Sonos added “Jazz” to the queue but could not start it (error 701). Try playing it again.")
            }
        }
    }

    func testLeavesAQueueSomeoneElseMadeWhileItWasTurnedAround() async throws {
        // Before the first song has moved, or after a few have.
        let theirs = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"]
        for (action, count, queue) in [("Play", 1, Array(theirs.prefix(4))), ("ReorderTracks", 3, theirs)] {
            let home = FixtureHousehold([["Kitchen"]])
            home.playlists["pl.abc123"] = (10..<20).map(String.init)
            let kitchen = home["Kitchen"]
            var seen = 0
            kitchen.afterAction = { player, done in
                guard done == action else { return }
                seen += 1
                if seen == count { player.queue = queue }
            }
            do {
                try await home.speaker("Kitchen").playApplePlaylist([catalog], title: "Jazz", order: .reversed)
                XCTFail("Moved songs in a queue it did not make")
            } catch {
                XCTAssertTrue(error is CancellationError, error.localizedDescription)
            }
            XCTAssertEqual(kitchen.queue, queue)
        }
    }

    func testSaysWhenAChangedQueueIsNotTurnedAround() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["pl.abc123"] = (10..<20).map(String.init)
        let kitchen = home["Kitchen"]
        var moves = 0
        kitchen.afterAction = { player, action in
            guard action == "ReorderTracks" else { return }
            moves += 1
            if moves == 3 { player.queue.removeFirst() }
        }
        do {
            try await home.speaker("Kitchen").playApplePlaylist([catalog], title: "Jazz", order: .reversed)
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "“Jazz” is playing from its last song, but Sonos did not put all the others in reverse order. Try playing it again.")
        }
    }

    func testAddsSongsOneAtATimeWhenSonosRefusesThePlaylist() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2"]
        let ids = (100..<105).map(String.init)
        let progress = Progress()

        let result = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids)) { ready, total in
            await progress.record(ready, total)
        }

        XCTAssertEqual(result, PlaylistResult(added: 5, skipped: []))
        XCTAssertEqual(kitchen.queue, ids)
        XCTAssertEqual(kitchen.batchSizes, [1, 1, 1, 1, 1])
        XCTAssertEqual(kitchen.state, "PLAYING")
        XCTAssertEqual(kitchen.track, 1)
        // Playback starts with the first song, before the rest is added.
        XCTAssertEqual(kitchen.log, ["AddMultipleURIsToQueue", "SetAVTransportURI", "SetPlayMode", "RemoveTrackRangeFromQueue", "Seek", "Play"]
            + Array(repeating: "AddMultipleURIsToQueue", count: 4))
        XCTAssertEqual(kitchen.requested[1].uri, "x-sonos-http:song%3a100.mp4?sid=204&flags=8232")
        let steps = await progress.steps
        XCTAssertEqual(steps, ["1/5", "2/5", "3/5", "4/5", "5/5"])
    }

    // MARK: Long playlists

    /// More songs than Sonos is asked to add in one request, as the speaker answers nothing until it has added them.
    private let long = (1000..<(1010 + Speaker.wholePlaylistLimit)).map(String.init)

    func testALongPlaylistPlaysItsFirstSongAtOnceAndLeavesTheSpeakerFreeToAnswer() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["p.XyZ789"] = long
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2"]
        kitchen.playMode = "SHUFFLE"
        // Sonos would add the playlist by itself, but the speaker would be deaf for as long as this.
        kitchen.delays = ["AddURIToQueue": 30, "AddMultipleURIsToQueue": 0.003]
        let speaker = try await home.speaker("Kitchen")
        let progress = Progress()

        let playing = Task { try await speaker.playApplePlaylist([personal], title: "Mine", songs: songs(long)) { await progress.record($0, $1) } }
        while await progress.steps.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        // A change of volume goes through while songs are still being added.
        try await speaker.setVolume(5)
        XCTAssertEqual(kitchen.update { $0.volume }, 5)
        XCTAssertEqual(kitchen.update { $0.state }, "PLAYING")
        XCTAssertLessThan(kitchen.update { $0.queue.count }, long.count)
        let result = try await playing.value

        XCTAssertEqual(result, PlaylistResult(added: long.count, skipped: []))
        XCTAssertEqual(kitchen.queue, long)
        XCTAssertEqual(kitchen.track, 1)
        XCTAssertEqual(kitchen.playMode, "NORMAL")
        XCTAssertFalse(kitchen.log.contains("AddURIToQueue"))
        XCTAssertEqual(kitchen.log.filter { $0 == "Play" }.count, 1)
        let steps = await progress.steps
        XCTAssertEqual(steps.first, "1/\(long.count)")
        XCTAssertEqual(steps.last, "\(long.count)/\(long.count)")
    }

    func testALongPlaylistPlaysInReverseOrShuffled() async throws {
        for order in [PlaylistOrder.reversed, .shuffled] {
            let home = FixtureHousehold([["Kitchen"]])
            let kitchen = home["Kitchen"]
            let progress = Progress()

            let result = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", order: order, songs: songs(long)) { ready, _ in
                // The music starts with the first song in that order.
                if ready == 1 { await progress.note(kitchen.update { $0.queue }) }
            }

            XCTAssertEqual(result.added, long.count)
            if order == .reversed { XCTAssertEqual(kitchen.queue, long.reversed()) }
            if order == .shuffled {
                XCTAssertNotEqual(kitchen.queue, long)
                XCTAssertEqual(kitchen.queue.sorted(), long.sorted())
            }
            let first = await progress.noted
            XCTAssertEqual(first, [kitchen.queue[0]])
            XCTAssertEqual(kitchen.track, 1)
            XCTAssertEqual(kitchen.state, "PLAYING")
            // The songs are in their order already, so Sonos does not shuffle them again.
            XCTAssertEqual(kitchen.playMode, "NORMAL")
        }
    }

    func testALongPlaylistSavedAsAFavoriteUsesItsAccountWhenSeveralAreLinked() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        func didl(_ token: String) -> String {
            "<DIDL-Lite xmlns:upnp=\"urn:upnp\"><item><upnp:class>object.container.playlistContainer</upnp:class><desc>\(token)</desc></item></DIDL-Lite>"
        }
        home.favorites = [
            ("Mine", "x-rincon-cpcontainer:1006206clibraryplaylist%3ap.XyZ789?sid=204&flags=8300&sn=7", didl("current")),
            ("Other", "x-rincon-cpcontainer:1006206cplaylist%3apl.other1?sid=204&flags=8300&sn=9", didl("earlier"))
        ]
        let kitchen = home["Kitchen"]
        _ = try await home.speaker("Kitchen").playApplePlaylist([catalog, personal], title: "Mine", songs: songs(long))
        XCTAssertEqual(kitchen.queue, long)
        XCTAssertFalse(kitchen.log.contains("AddURIToQueue"))
        XCTAssertEqual(kitchen.requested.first?.uri, "x-sonos-http:song%3a1000.mp4?sid=204&flags=8232&sn=7")
    }

    func testAShortPlaylistIsLeftToSonos() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let ids = Array(long.prefix(Speaker.wholePlaylistLimit))
        home.playlists["p.XyZ789"] = ids
        let result = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids))
        XCTAssertEqual(result.added, ids.count)
        XCTAssertEqual(home["Kitchen"].log, ["AddURIToQueue", "SetAVTransportURI", "SetPlayMode", "Seek", "Play"])
    }

    func testAPlaylistKnownToBeShortIsNotReadUnlessSonosRefusesIt() async throws {
        for refused in [false, true] {
            let home = FixtureHousehold([["Kitchen"]])
            if !refused { home.playlists["p.XyZ789"] = ["10", "11"] }
            let progress = Progress()
            let read: @Sendable () async throws -> [ApplePlaylistTrack] = {
                await progress.record(0, 0)
                return ["10", "11"].map { ApplePlaylistTrack(identifiers: [$0], title: "Song \($0)") }
            }
            _ = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", expectedLength: 2, songs: read)
            XCTAssertEqual(home["Kitchen"].queue, ["10", "11"])
            let reads = await progress.steps
            XCTAssertEqual(reads.count, refused ? 1 : 0)
        }
    }

    func testSongsThatArriveLateLeaveThePlaylistToSonos() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["p.XyZ789"] = long
        let slow: @Sendable () async throws -> [ApplePlaylistTrack] = {
            try await Task.sleep(for: .seconds(20))
            return []
        }
        let started = ContinuousClock.now
        let result = try await Speaker.$listingPatience.withValue(.milliseconds(50)) {
            try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: slow)
        }
        XCTAssertEqual(result.added, long.count)
        XCTAssertEqual(home["Kitchen"].log, ["AddURIToQueue", "SetAVTransportURI", "SetPlayMode", "Seek", "Play"])
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
    }

    func testALongPlaylistWhoseSongsSonosRefusesIsLeftToSonos() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["p.XyZ789"] = long
        home.refusedSongs = Set(long)
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2"]

        let result = try await Speaker.$songRetryDelay.withValue(0) {
            try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
        }

        XCTAssertEqual(result, PlaylistResult(added: long.count, skipped: []))
        XCTAssertEqual(kitchen.queue, long)
        XCTAssertEqual(kitchen.state, "PLAYING")
    }

    func testWhatPlaysGoesOnWhenSonosTakesNeitherTheSongsNorThePlaylist() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.refusedSongs = Set(long)
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2", "3"]
        kitchen.source = kitchen.queueURI
        kitchen.track = 2
        kitchen.state = "PLAYING"
        do {
            try await Speaker.$songRetryDelay.withValue(0) {
                _ = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
            }
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Sonos could not open “Mine” (error 800). It also refused the playlist's songs one at a time (error 800). Check that Apple Music plays in the Sonos app.")
        }
        XCTAssertEqual(kitchen.queue, ["1", "2", "3"])
        XCTAssertEqual(kitchen.track, 2)
        XCTAssertEqual(kitchen.state, "PLAYING")
        XCTAssertEqual(kitchen.log, [])
    }

    func testASongWhoseAnswerIsLostIsInTheQueueOnce() async throws {
        // The app can be put to sleep while a request is open: the song may have been added by then, or not.
        for lands in [true, false] {
            let home = FixtureHousehold([["Kitchen"]])
            let kitchen = home["Kitchen"]
            kitchen.losesSongReplies = (after: 3, count: 2, lands: lands)
            let result = try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
                try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
            }
            XCTAssertEqual(result, PlaylistResult(added: long.count, skipped: []), "lands: \(lands)")
            XCTAssertEqual(kitchen.queue, long, "lands: \(lands)")
        }
    }

    func testAFirstSongWhoseAnswerIsLostIsSentAgain() async throws {
        for shuffled in [false, true] {
            for lands in [true, false] {
                let home = FixtureHousehold([["Kitchen"]])
                let kitchen = home["Kitchen"]
                kitchen.queue = ["1", "2", "3"]
                kitchen.source = kitchen.queueURI
                kitchen.track = 2
                if shuffled { kitchen.playMode = "SHUFFLE_NOREPEAT" }
                kitchen.losesSongReplies = (after: 0, count: 1, lands: lands)
                let result = try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
                    try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
                }
                let what = "shuffled: \(shuffled), lands: \(lands)"
                XCTAssertEqual(result, PlaylistResult(added: long.count, skipped: []), what)
                // One that landed all the same has gone with the earlier queue.
                XCTAssertEqual(kitchen.queue, long, what)
                XCTAssertEqual(kitchen.track, 1, what)
                XCTAssertEqual(kitchen.state, "PLAYING", what)
            }
        }
    }

    func testSaysWhenTheSpeakerNeverAnswersForTheFirstSong() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2"]
        kitchen.losesSongReplies = (after: 0, count: 1000, lands: false)
        do {
            try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
                _ = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
            }
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Sonos did not answer when asked to add the first song of “Mine”. Try playing it again.")
        }
        // No one is kept waiting for long.
        XCTAssertEqual(kitchen.batchSizes.count, 3)
        XCTAssertEqual(kitchen.queue, ["1", "2"])
        XCTAssertEqual(kitchen.log, [])
    }

    func testDoesNotSayItPlaysWhenTheSpeakerIsGoneBeforeTheMusic() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.losesRequests["Seek"] = 1
        kitchen.losesSongReplies = (after: 1, count: 1000, lands: false)
        do {
            try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
                _ = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
            }
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Sonos stopped answering before “Mine” could start. Try playing it again.")
        }
    }

    func testReportsProgressWhenMusicPlaysAlthoughTheSongCouldNotBeChosen() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2"]
        kitchen.source = kitchen.queueURI
        kitchen.state = "PLAYING"
        kitchen.losesRequests["Seek"] = 1
        let progress = Progress()
        _ = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long)) { await progress.record($0, $1) }
        let steps = await progress.steps
        // Sonos takes a moment to get the first song.
        XCTAssertEqual(steps.first, "4/\(long.count)")
        XCTAssertEqual(steps.last, "\(long.count)/\(long.count)")
    }

    func testAFirstSongThatTimesOutIsNotWaitedForAgain() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.losesSongReplies = (after: 0, count: 1, lands: false)
        kitchen.lostReplyError = .timedOut
        do {
            _ = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Sonos did not answer when asked to add the first song of “Mine”. Try playing it again.")
        }
        XCTAssertEqual(kitchen.batchSizes.count, 1)
    }

    func testAFirstSongThatLandedIsNotSentAgain() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2"]
        kitchen.losesSongReplies = (after: 0, count: 1, lands: true)
        var copies = 0
        kitchen.afterAction = { player, _ in copies = max(copies, player.queue.filter { $0 == "1000" }.count) }
        let result = try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
            try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
        }
        XCTAssertEqual(result.added, long.count)
        XCTAssertEqual(kitchen.queue, long)
        XCTAssertEqual(copies, 1)
    }

    func testAFirstSongThatLandsLateIsFoundAfterItsRequestTimedOut() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2"]
        kitchen.losesSongReplies = (after: 0, count: 1, lands: true)
        kitchen.lostReplyError = .timedOut
        let result = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
        XCTAssertEqual(result.added, long.count)
        XCTAssertEqual(kitchen.queue, long)
        XCTAssertEqual(kitchen.state, "PLAYING")
        XCTAssertEqual(kitchen.batchSizes.count, long.count)
    }

    func testTheSameSongInTheEarlierQueueIsNotTakenForTheFirstOne() async throws {
        // The request for the first song never arrives, and the earlier queue ends with that song: as it is, or as
        // shuffle happens to list it.
        for isShuffled in [false, true] {
            let home = FixtureHousehold([["Kitchen"]])
            let kitchen = home["Kitchen"]
            kitchen.queue = isShuffled ? [long[0], "1", "2"] : ["1", "2", long[0]]
            kitchen.source = kitchen.queueURI
            kitchen.track = isShuffled ? 3 : 1
            if isShuffled { kitchen.playMode = "SHUFFLE_NOREPEAT" }
            kitchen.losesSongReplies = (after: 0, count: 1, lands: false)
            let result = try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
                try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
            }
            XCTAssertEqual(result.added, long.count, "shuffled: \(isShuffled)")
            XCTAssertEqual(kitchen.queue, long, "shuffled: \(isShuffled)")
            XCTAssertEqual(kitchen.state, "PLAYING", "shuffled: \(isShuffled)")
        }
    }

    func testSaysHowFarItGotWhenTheSpeakerStopsAnswering() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.losesSongReplies = (after: 3, count: 1000, lands: false)
        do {
            try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
                _ = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
            }
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "“Mine” is playing, but Sonos stopped answering after 3 of its \(long.count) songs were added.")
        }
        XCTAssertEqual(kitchen.queue, Array(long.prefix(3)))
        XCTAssertEqual(kitchen.state, "PLAYING")
    }

    func testASongWhoseAnswerIsLostWithShuffleOnIsInTheQueueOnce() async throws {
        // With shuffle on, Sonos lists a new song among the others and not at the end.
        for lands in [true, false] {
            let home = FixtureHousehold([["Kitchen"]])
            let kitchen = home["Kitchen"]
            kitchen.losesSongReplies = (after: 7, count: 1, lands: lands)
            kitchen.afterAction = { player, action in
                if action == "AddMultipleURIsToQueue", player.songsAdded == 5 { player.playMode = "SHUFFLE_NOREPEAT" }
            }
            let result = try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
                try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
            }
            XCTAssertEqual(result.added, long.count, "lands: \(lands)")
            XCTAssertEqual(kitchen.queue, long, "lands: \(lands)")
        }
    }

    func testASongListedTwiceInARowIsInTheQueueTwice() async throws {
        let twice = [long[0]] + long.prefix(6) + long.dropFirst(5)
        for (after, lands) in [(1000, true), (1, true), (1, false), (6, true), (6, false)] {
            let home = FixtureHousehold([["Kitchen"]])
            let kitchen = home["Kitchen"]
            kitchen.queue = ["1", "2"]
            kitchen.losesSongReplies = (after: after, count: 1, lands: lands)
            let result = try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
                try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(twice))
            }
            XCTAssertEqual(result.added, twice.count, "after \(after), lands: \(lands)")
            XCTAssertEqual(kitchen.queue, twice, "after \(after), lands: \(lands)")
        }
    }

    func testALongPlaylistWithManyUnidentifiedSongsIsLeftToSonos() async throws {
        // Such as songs the listener uploaded, which Sonos finds in the playlist and Apple Music gives no ID for.
        for refused in [false, true] {
            let home = FixtureHousehold([["Kitchen"]])
            if !refused { home.playlists["p.XyZ789"] = long }
            let entries: @Sendable () async throws -> [ApplePlaylistTrack] = { [long] in
                long.enumerated().map { ApplePlaylistTrack(identifiers: $0.offset.isMultiple(of: 3) ? [] : [$0.element], title: $0.element) }
            }
            let result = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: entries)
            let known = long.enumerated().filter { !$0.offset.isMultiple(of: 3) }.map(\.element)
            XCTAssertEqual(home["Kitchen"].queue, refused ? known : long)
            XCTAssertEqual(result.added, refused ? known.count : long.count)
            XCTAssertEqual(result.skipped.count, refused ? long.count - known.count : 0)
        }
    }

    func testSongsAreReadAgainWhenTheFirstReadingFailed() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let progress = Progress()
        let flaky: @Sendable () async throws -> [ApplePlaylistTrack] = {
            await progress.record(0, 0)
            if await progress.steps.count == 1 { throw URLError(.networkConnectionLost) }
            return ["10", "11"].map { ApplePlaylistTrack(identifiers: [$0], title: "Song \($0)") }
        }
        let result = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: flaky)
        XCTAssertEqual(result.added, 2)
        XCTAssertEqual(home["Kitchen"].queue, ["10", "11"])
    }

    func testGoesOnAddingWhenTheAnswerToPlayIsLost() async throws {
        for ids in [long, ["10"]] {
            for lands in [true, false] {
                let home = FixtureHousehold([["Kitchen"]])
                let kitchen = home["Kitchen"]
                kitchen.losesPlayReplies = (count: 1, lands: lands)
                let result = try await Speaker.$playCheckInterval.withValue(.milliseconds(1)) {
                    try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids))
                }
                let what = "\(ids.count) songs, lands: \(lands)"
                XCTAssertEqual(result.added, ids.count, what)
                XCTAssertEqual(kitchen.queue, ids, what)
                XCTAssertEqual(kitchen.state, "PLAYING", what)
                // The first song is asked for again, not passed over.
                XCTAssertEqual(kitchen.track, 1, what)
                XCTAssertEqual(kitchen.log.filter { $0 == "Play" }.count, 1, what)
            }
        }
    }

    func testMusicThatStartsLateIsNotReportedAsAFailure() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.losesPlayReplies = (count: 1, lands: false)
        // Sonos is still opening the song while the first ones are added.
        kitchen.afterAction = { player, action in
            if action == "AddMultipleURIsToQueue" { player.state = player.songsAdded < 100 ? "TRANSITIONING" : "PLAYING" }
        }
        let result = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
        XCTAssertEqual(result.added, long.count)
        XCTAssertEqual(kitchen.state, "PLAYING")
    }

    func testGivesUpWhenSonosNeverAnswersPlay() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home["Kitchen"].losesPlayReplies = (count: 1000, lands: false)
        do {
            _ = try await Speaker.$playCheckInterval.withValue(.milliseconds(1)) {
                try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(["10", "11"]))
            }
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Sonos added “Mine” to the queue but could not play its first songs. Check that Apple Music plays in the Sonos app.")
        }
    }

    func testAShortPlaylistGoesOnPastAFirstSongSonosCannotPlay() async throws {
        // Both songs are in the queue before the music can be seen to have stopped.
        let home = FixtureHousehold([["Kitchen"]])
        home.unplayableSongs = ["10"]
        let kitchen = home["Kitchen"]
        let result = try await Speaker.$playCheckInterval.withValue(.milliseconds(1)) {
            try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(["10", "11"]))
        }
        XCTAssertEqual(result.added, 2)
        XCTAssertEqual(kitchen.state, "PLAYING")
        XCTAssertEqual(kitchen.track, 2)
    }

    func testGoesOnPastNeighboringSongsSonosRefuses() async throws {
        // Such as an album that has left Apple Music.
        let home = FixtureHousehold([["Kitchen"]])
        let gone = long[50..<62]
        home.refusedSongs = Set(gone)
        let result = try await Speaker.$songRetryDelay.withValue(0) {
            try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
        }
        XCTAssertEqual(result, PlaylistResult(added: long.count - gone.count, skipped: gone.map { "Song \($0)" }))
        XCTAssertEqual(home["Kitchen"].queue, long.filter { !gone.contains($0) })
    }

    func testTheMusicGoesOnPastFirstSongsSonosCannotPlay() async throws {
        // Sonos passes over a song it cannot play, but there is none to go on to while the first is alone in the queue.
        for (unplayable, faults) in [(1, false), (2, false), (1, true)] {
            let home = FixtureHousehold([["Kitchen"]])
            let kitchen = home["Kitchen"]
            if faults { kitchen.faultingOnce = ["Play"] } else { home.unplayableSongs = Set(long.prefix(unplayable)) }
            let result = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
            XCTAssertEqual(result.added, long.count)
            XCTAssertEqual(kitchen.state, "PLAYING", "\(unplayable) unplayable, faults: \(faults)")
            XCTAssertEqual(kitchen.upNext.first, long[unplayable + 1], "\(unplayable) unplayable, faults: \(faults)")
        }
    }

    func testTheMusicGoesOnWhenAPausedSpeakerRefusesTheFirstSong() async throws {
        // Paused before, the speaker may still say so when it has not played. No listener paused this music.
        for ids in [long, ["10", "11"]] {
            for isLost in [false, true] {
                let home = FixtureHousehold([["Kitchen"]])
                let kitchen = home["Kitchen"]
                kitchen.state = "PAUSED_PLAYBACK"
                if isLost { kitchen.losesPlayReplies = (count: 1, lands: false) } else { kitchen.faultingOnce = ["Play"] }
                let result = try await Speaker.$playCheckInterval.withValue(.milliseconds(1)) {
                    try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids))
                }
                let what = "\(ids.count) songs, lost: \(isLost)"
                XCTAssertEqual(result.added, ids.count, what)
                XCTAssertEqual(kitchen.state, "PLAYING", what)
                XCTAssertEqual(kitchen.track, isLost ? 1 : 2, what)
            }
        }
    }

    func testTheMusicGoesOnWhenARoomJoinsBeforeASongPlays() async throws {
        // The app lets the listener choose other rooms as soon as the first song is in, playable or not.
        for (ids, order) in [(long, PlaylistOrder.original), (["10", "11", "12"], .reversed)] {
            let home = FixtureHousehold([["Kitchen"], ["Office"]])
            let kitchen = home["Kitchen"], office = home["Office"]
            if order == .reversed { home.playlists["p.XyZ789"] = ids }
            home.unplayableSongs = [order == .reversed ? ids.last! : ids[0]]
            let other = try await home.speaker("Office")
            let rooms: Set = [kitchen.id, office.id], leader = kitchen.id
            let result = try await Speaker.$playCheckInterval.withValue(.milliseconds(1)) {
                try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", order: order, expectedRooms: [leader], songs: songs(ids)) { ready, _ in
                    if ready == 1 { _ = try? await other.gather(rooms, keeping: leader) }
                }
            }
            XCTAssertEqual(home.layout, [["Kitchen", "Office"]])
            XCTAssertEqual(result.added, ids.count)
            XCTAssertEqual(kitchen.state, "PLAYING")
            XCTAssertEqual(kitchen.track, 2)
        }
    }

    func testDoesNotPlayInARoomAddedBeforeTheMusicWasAskedFor() async throws {
        // The first request to choose the song, or to read the rooms before it plays, is lost. The listener has not been
        // told of any music yet, so a room that joins now was added by someone else.
        for (lost, after) in [("Seek", 2), ("GetZoneGroupState", 2)] {
            let home = FixtureHousehold([["Kitchen"], ["Office"]])
            let kitchen = home["Kitchen"]
            let speaker = try await home.speaker("Kitchen")
            if lost == "Seek" { kitchen.losesRequests[lost] = 1 }
            kitchen.afterAction = { player, action in
                if lost == "GetZoneGroupState", action == "Seek", player.songsAdded == 1 { player.losesRequests[lost] = 1 }
                if action == "AddMultipleURIsToQueue", player.songsAdded == after { home.join("Office", to: "Kitchen") }
            }
            let progress = Progress()
            do {
                _ = try await speaker.playApplePlaylist([personal], title: "Mine", expectedRooms: [kitchen.id], songs: songs(long)) {
                    await progress.record($0, $1)
                }
                XCTFail("Played in a room that was not chosen, \(lost)")
            } catch {
                XCTAssertEqual(error.localizedDescription, "The Sonos group changed. Check the rooms and try again.", lost)
            }
            XCTAssertFalse(kitchen.log.contains("Play"), lost)
            let steps = await progress.steps
            XCTAssertEqual(steps, [], lost)
        }
    }

    func testDoesNotPlayOnceTheSpeakerHasJoinedAnotherGroup() async throws {
        let home = FixtureHousehold([["Kitchen"], ["Office"]])
        let kitchen = home["Kitchen"], office = home["Office"]
        home.unplayableSongs = [long[0]]
        let speaker = try await home.speaker("Kitchen")
        let rooms: Set = [kitchen.id, office.id], leader = office.id
        do {
            _ = try await speaker.playApplePlaylist([personal], title: "Mine", expectedRooms: [kitchen.id], songs: songs(long)) { ready, _ in
                if ready == 1 { _ = try? await speaker.gather(rooms, keeping: leader) }
            }
            XCTFail("Played in a group that another room leads")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The Sonos group changed. Check the rooms and try again.")
        }
        XCTAssertEqual(home.layout, [["Office", "Kitchen"]])
        XCTAssertEqual(kitchen.log.filter { $0 == "Play" }.count, 1)
    }

    func testSaysWhenSonosPlaysNoneOfTheFirstSongs() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.unplayableSongs = Set(long)
        do {
            _ = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Sonos added “Mine” to the queue but could not play its first songs. Check that Apple Music plays in the Sonos app.")
        }
        // A playlist too short to try another song from.
        let other = FixtureHousehold([["Kitchen"]])
        other["Kitchen"].faulting = ["Play"]
        do {
            _ = try await other.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(["10"]))
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Sonos added “Mine” to the queue but could not start it (error 701). Try playing it again.")
        }
    }

    func testLeavesAListenersPauseAlone() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.afterAction = { player, action in
            if action == "AddMultipleURIsToQueue", player.songsAdded == 3 { player.state = "PAUSED_PLAYBACK" }
        }
        _ = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
        XCTAssertEqual(kitchen.state, "PAUSED_PLAYBACK")
        XCTAssertEqual(kitchen.track, 1)
        XCTAssertEqual(kitchen.queue, long)
    }

    func testLeavesAListenersPauseAloneWhenTheAnswerToPlayWasLost() async throws {
        // The listener pauses the music before the app has seen it play: after a while, when the answer took long to be
        // given up on, or just as it starts. The app may have looked at the speaker since, or only added a song.
        for ids in [long, ["10", "11"]] {
            for (moment, played) in [("Play", 4), ("GetTransportInfo", 0), ("AddMultipleURIsToQueue", 0)] {
                let home = FixtureHousehold([["Kitchen"]])
                let kitchen = home["Kitchen"]
                kitchen.state = "PAUSED_PLAYBACK"
                kitchen.losesPlayReplies = (count: 1, lands: true)
                var isDone = false
                kitchen.afterAction = { player, action in
                    guard !isDone, player.log.contains("Play"), action == moment else { return }
                    isDone = true
                    player.state = "PAUSED_PLAYBACK"
                    player.played = played
                }
                let what = "\(ids.count) songs, at \(moment)"
                do {
                    let result = try await Speaker.$playCheckInterval.withValue(.milliseconds(1)) {
                        try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids))
                    }
                    XCTAssertEqual(result.added, ids.count, what)
                } catch {
                    XCTFail("\(what): \(error.localizedDescription)")
                }
                XCTAssertTrue(isDone, what)
                XCTAssertEqual(kitchen.state, "PAUSED_PLAYBACK", what)
                XCTAssertEqual(kitchen.log.filter { $0 == "Play" }.count, 1, what)
                XCTAssertEqual(kitchen.queue, ids, what)
            }
        }
    }

    func testPlaysWhenPlayNeverArrivesAndThePositionCannotBeRead() async throws {
        // The speaker was paused before and still says so. Without the position, that is not taken for the listener's pause.
        for ids in [long, ["10", "11"]] {
            let home = FixtureHousehold([["Kitchen"]])
            let kitchen = home["Kitchen"]
            kitchen.state = "PAUSED_PLAYBACK"
            kitchen.losesPlayReplies = (count: 1, lands: false)
            var isDone = false
            kitchen.afterAction = { player, action in
                guard !isDone, action == "Seek" else { return }
                isDone = true
                player.losesRequests["GetPositionInfo"] = 1
            }
            let result = try await Speaker.$playCheckInterval.withValue(.milliseconds(1)) {
                try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids))
            }
            XCTAssertEqual(kitchen.losesRequests["GetPositionInfo"], 0, "\(ids.count) songs")
            XCTAssertEqual(result.added, ids.count)
            XCTAssertEqual(kitchen.state, "PLAYING", "\(ids.count) songs")
            XCTAssertEqual(kitchen.queue, ids)
        }
    }

    func testSaysHowFarItGotWhenSonosStopsTakingSongs() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.refusedSongs = Set(long.dropFirst(4))
        do {
            try await Speaker.$songRetryDelay.withValue(0) {
                _ = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
            }
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "“Mine” is playing, but Sonos stopped taking its songs after 4 of \(long.count) (error 800).")
        }
        XCTAssertEqual(home["Kitchen"].queue, Array(long.prefix(4)))
    }

    func testStopsAddingOnceSomeoneElseReplacesTheQueue() async throws {
        // With other music, or with the same playlist, played whole from another app.
        for theirs in [["7", "8"], long] {
            let home = FixtureHousehold([["Kitchen"]])
            let kitchen = home["Kitchen"]
            kitchen.afterAction = { player, action in
                if action == "AddMultipleURIsToQueue", player.songsAdded == 5 { player.queue = theirs }
            }
            do {
                _ = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
                XCTFail("Added songs to a queue it did not make")
            } catch {
                XCTAssertTrue(error is CancellationError, error.localizedDescription)
            }
            XCTAssertEqual(kitchen.songsAdded, 5)
            XCTAssertEqual(kitchen.queue, theirs)
        }
    }

    func testGoesOnAddingWhenSomeoneChangesTheQueueALittle() async throws {
        let rest = Array(long.dropFirst(5))
        let changes: [(String, (FixturePlayer) -> Void, [String])] = [
            ("takes a song out", { $0.queue.remove(at: 1) }, [long[0]] + long[2..<5] + rest),
            ("puts songs behind", { $0.queue += ["7", "8"] }, long.prefix(5) + ["7", "8"] + rest),
            ("puts a playlist behind", { $0.queue += (1...60).map(String.init) }, long.prefix(5) + (1...60).map(String.init) + rest),
            ("moves the last song", { $0.queue.insert($0.queue.removeLast(), at: 1) }, [long[0], long[4]] + long[1..<4] + rest),
            ("turns shuffle on", { $0.playMode = "SHUFFLE_NOREPEAT" }, long)
        ]
        for (what, change, expected) in changes {
            let home = FixtureHousehold([["Kitchen"]])
            let kitchen = home["Kitchen"]
            kitchen.queue = ["1", "2"]
            kitchen.afterAction = { player, action in
                if action == "AddMultipleURIsToQueue", player.songsAdded == 5 { change(player) }
            }
            let result = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
            XCTAssertEqual(result.added, long.count, what)
            XCTAssertEqual(kitchen.queue, expected, what)
            XCTAssertEqual(kitchen.upNext.count, expected.count - 1, what)
        }
    }

    func testGoesOnBehindAPlaylistThatSharesSongsWithTheRest() async throws {
        // Someone puts 81 songs behind, a few of which are about to be added. They may come just as an answer is lost.
        let theirs = (1...78).map(String.init) + long[7..<10]
        for lost in [nil, true, false] as [Bool?] {
            let home = FixtureHousehold([["Kitchen"]])
            let kitchen = home["Kitchen"]
            if let lost { kitchen.losesSongReplies = (after: 5, count: 1, lands: lost) }
            var isDone = false
            kitchen.afterAction = { player, action in
                guard !isDone, lost == false ? action == "LostSong" : action == "AddMultipleURIsToQueue" && player.songsAdded == 6 else { return }
                isDone = true
                player.queue += theirs
            }
            let result = try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
                try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(long))
            }
            let ahead = lost == false ? 5 : 6
            XCTAssertEqual(result.added, long.count, "lost: \(String(describing: lost))")
            XCTAssertEqual(kitchen.queue, long.prefix(ahead) + theirs + long.dropFirst(ahead), "lost: \(String(describing: lost))")
        }
    }

    func testASongListedAgainLaterIsNotTakenForItsFirstCopy() async throws {
        // The second copy never arrives, and someone puts songs behind just then.
        let ids = long.prefix(8) + [long[0]] + long.dropFirst(8)
        for extra in [2, 60] {
            let theirs = (1...extra).map(String.init)
            for lands in [false, true] {
                let home = FixtureHousehold([["Kitchen"]])
                let kitchen = home["Kitchen"]
                kitchen.losesSongReplies = (after: 8, count: 1, lands: lands)
                var isDone = false
                kitchen.afterAction = { player, action in
                    guard !isDone, lands ? player.songsAdded == 9 : action == "LostSong" else { return }
                    isDone = true
                    player.queue += theirs
                }
                let result = try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
                    try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(Array(ids)))
                }
                let ahead = lands ? 9 : 8
                XCTAssertEqual(result.added, ids.count, "\(extra) behind, lands: \(lands)")
                XCTAssertEqual(kitchen.queue, ids.prefix(ahead) + theirs + ids.dropFirst(ahead), "\(extra) behind, lands: \(lands)")
            }
        }
    }

    func testASongListedAgainIsAddedOnceWhenItsFirstCopyIsTakenOut() async throws {
        // Someone takes the first copy out just as the answer for the second one is lost.
        let ids = Array(long.prefix(8) + [long[0]] + long.dropFirst(8))
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.losesSongReplies = (after: 8, count: 1, lands: true)
        kitchen.afterAction = { player, action in
            if action == "AddMultipleURIsToQueue", player.songsAdded == 9, player.queue.count == 9 { player.queue.removeFirst() }
        }
        let result = try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
            try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids))
        }
        XCTAssertEqual(result.added, ids.count)
        XCTAssertEqual(kitchen.queue, Array(ids.dropFirst()))
    }

    func testASongListedAgainIsAddedWhenShufflePutsItsFirstCopyLast() async throws {
        // The request for the second copy never arrives, and someone turns shuffle on, which lists the first copy last.
        let ids = Array(long.prefix(8) + [long[1]] + long.dropFirst(8))
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.losesSongReplies = (after: 8, count: 1, lands: false)
        kitchen.afterAction = { player, action in
            if action == "LostSong" { player.playMode = "SHUFFLE_NOREPEAT" }
        }
        let result = try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
            try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids))
        }
        XCTAssertEqual(result.added, ids.count)
        XCTAssertEqual(kitchen.queue, ids)
    }

    func testANewStartKeepsNoneOfTheSongsAnEarlierOneWasAdding() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["p.Other1"] = ["7", "8"]
        let kitchen = home["Kitchen"]
        kitchen.delays["AddMultipleURIsToQueue"] = 0.02
        let speaker = try await home.speaker("Kitchen")

        let earlier = Task { try await speaker.playApplePlaylist([personal], title: "Mine", songs: songs(long)) }
        while kitchen.update({ $0.songsAdded }) < 3 { try await Task.sleep(for: .milliseconds(1)) }
        earlier.cancel()
        // The song asked for last is still on its way into the queue.
        _ = try await speaker.playApplePlaylist([ApplePlaylistID("p.Other1")!], title: "Other")
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(kitchen.queue, ["7", "8"])
        XCTAssertEqual(kitchen.track, 1)
        XCTAssertEqual(kitchen.state, "PLAYING")
    }

    // MARK: Playlists Sonos is slow to add

    func testAPlaylistThatOutlastsItsRequestIsFoundInTheQueue() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let ids = (100..<160).map(String.init)
        home.playlists["p.XyZ789"] = ids
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1"]
        kitchen.losesPlaylistReply = true

        let result = try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
            try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids))
        }

        XCTAssertEqual(result.added, 60)
        XCTAssertEqual(kitchen.queue, ids)
        XCTAssertEqual(kitchen.state, "PLAYING")
        XCTAssertEqual(kitchen.log.filter { $0 == "AddURIToQueue" }.count, 1)
    }

    func testAPlaylistThatTimesOutUnseenIsNotSentAgain() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let ids = (100..<160).map(String.init)
        home.playlists["p.XyZ789"] = ids
        let kitchen = home["Kitchen"]
        kitchen.timesOutPlaylistAdd = true

        do {
            _ = try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
                try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids))
            }
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Sonos did not answer while adding “Mine”. It may still appear in the queue.")
        }
        // Sonos may still be adding the playlist, so neither a second request nor its songs follow.
        XCTAssertEqual(kitchen.requested.count, 1)
        XCTAssertEqual(kitchen.batchSizes, [])
    }

    func testAPlaylistSonosFailsToAddQuicklyGoesOnSongBySong() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let ids = (100..<160).map(String.init)
        home.playlists["p.XyZ789"] = ids
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2"]
        kitchen.failsPlaylistAdd = true

        let result = try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
            try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids))
        }

        XCTAssertEqual(result, PlaylistResult(added: 60, skipped: []))
        XCTAssertEqual(kitchen.queue, ids)
        XCTAssertEqual(kitchen.track, 1)
        XCTAssertEqual(kitchen.state, "PLAYING")
    }

    func testANewStartWaitsForThePlaylistAnEarlierOneLeftSonosAdding() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["p.XyZ789"] = (100..<160).map(String.init)
        home.playlists["p.Other1"] = ["7", "8"]
        let kitchen = home["Kitchen"]
        kitchen.delays["AddURIToQueue"] = 0.3
        let speaker = try await home.speaker("Kitchen")

        let earlier = Task { try await speaker.playApplePlaylist([personal], title: "Mine") }
        try await Task.sleep(for: .milliseconds(100))
        earlier.cancel()
        kitchen.setDelay(0.05, for: "AddURIToQueue")
        _ = try await speaker.playApplePlaylist([ApplePlaylistID("p.Other1")!], title: "Other")
        try await Task.sleep(for: .milliseconds(400))

        // The earlier playlist landed first, and went with the old queue.
        XCTAssertEqual(kitchen.log.filter { $0 == "AddURIToQueue" }.count, 2)
        XCTAssertEqual(kitchen.queue, ["7", "8"])
        XCTAssertEqual(kitchen.state, "PLAYING")
    }

    func testLeavesOutSongsSonosRefusesAndSongsAppleMusicCannotIdentify() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.refusedSongs = ["103"]
        let entries: @Sendable () async throws -> [ApplePlaylistTrack] = {
            (100..<106).map { ApplePlaylistTrack(identifiers: [String($0)], title: "Song \($0)") } +
                [ApplePlaylistTrack(identifiers: [], title: "Gone"), ApplePlaylistTrack(identifiers: ["i.AbC-1_2"], title: "Uploaded")]
        }
        let result = try await Speaker.$songRetryDelay.withValue(0) {
            try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: entries)
        }
        XCTAssertEqual(result.added, 6)
        XCTAssertEqual(result.skipped, ["Gone", "Song 103"])
        XCTAssertEqual(home["Kitchen"].queue, ["100", "101", "102", "104", "105", "i.AbC-1_2"])
        XCTAssertTrue(home["Kitchen"].requested.contains { $0.uri == "x-sonos-http:librarytrack%3ai.AbC-1_2.mp4?sid=204&flags=8232" })
    }

    func testKeepsTheQueueWhenThePlaylistCannotBeLoaded() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2"]
        home.refusedSongs = Set((100..<110).map(String.init))

        func message(_ songs: (@Sendable () async throws -> [ApplePlaylistTrack])?) async -> String {
            do {
                _ = try await Speaker.$songRetryDelay.withValue(0) {
                    try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs)
                }
                return "played"
            } catch { return error.localizedDescription }
        }

        let alone = await message(nil)
        XCTAssertEqual(alone, "Sonos could not open “Mine” (error 800). Check that the playlist plays in the Sonos app.")
        let refused = await message(songs((100..<110).map(String.init)))
        XCTAssertEqual(refused, "Sonos could not open “Mine” (error 800). The app then tried to add its songs one at a time, and Sonos refused those too (error 800). Check that Apple Music plays in the Sonos app.")
        let unidentified = await message { [ApplePlaylistTrack(identifiers: [], title: "Gone")] }
        XCTAssertEqual(unidentified, "Sonos could not open “Mine” (error 800). The app then tried to add its songs one at a time, but Apple Music could not identify any of them.")
        XCTAssertEqual(kitchen.queue, ["1", "2"])
        XCTAssertEqual(kitchen.state, "STOPPED")
    }

    func testAFavoriteIsKnownByItsPlaylistHoweverSonosAddressesIt() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["pl.u-abc"] = ["10"]
        let saved = "<DIDL-Lite xmlns:upnp=\"urn:upnp\"><item><desc>SA_RINCON52231_X_#Svc52231-9f8e-Token</desc></item></DIDL-Lite>"
        let address = "x-rincon-cpcontainer:1006206clibraryplaylist%3apl.u-abc?sid=204&flags=8300&sn=7"
        home.favorites = [("Mine", address, saved)]
        try await home.speaker("Kitchen").playApplePlaylist([ApplePlaylistID("pl.u-abc")!], title: "Mine")
        XCTAssertEqual(home["Kitchen"].requested.last?.uri, address)
        XCTAssertEqual(home["Kitchen"].requested.last?.metadata, saved)
    }

    // MARK: Albums and single songs

    func testAlbumReplacesTheQueueAndPlays() async throws {
        // Verified on a real speaker: Sonos adds a catalog album by this address, in order. The library album's is not verified.
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["268443092"] = ["10", "11", "12"]
        home.playlists["l.AbC12"] = ["20", "21"]
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2"]

        let result = try await home.speaker("Kitchen").playAppleAlbum([AppleAlbumID("268443092")!], title: "Kind of Blue", songs: {
            XCTFail("The songs of an album Sonos can open are not needed")
            return []
        })

        XCTAssertEqual(result, PlaylistResult(added: 3, skipped: []))
        XCTAssertEqual(kitchen.queue, ["10", "11", "12"])
        XCTAssertEqual(kitchen.state, "PLAYING")
        XCTAssertEqual(kitchen.track, 1)
        XCTAssertEqual(kitchen.requested[0].uri, "x-rincon-cpcontainer:1004206calbum%3a268443092")
        let didl = try Element.parse(kitchen.requested[0].metadata)
        XCTAssertEqual(didl.descendants("class").first?.text, "object.container.album.musicAlbum")
        XCTAssertEqual(didl.descendants("item").first?.attributes["id"], "1004206calbum%3a268443092")

        try await home.speaker("Kitchen").playAppleAlbum([AppleAlbumID("l.AbC12")!], title: "Mine", order: .reversed)
        XCTAssertEqual(kitchen.requested[1].uri, "x-rincon-cpcontainer:1004206clibraryalbum%3al.AbC12")
        XCTAssertEqual(kitchen.queue, ["21", "20"])
    }

    func testAlbumSavedAsAFavoriteIsAskedForAsTheFavoriteNamesIt() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["268443092"] = ["10"]
        home.playlists["300865222"] = ["20"]
        let saved = "<DIDL-Lite xmlns:upnp=\"urn:upnp\"><item><upnp:class>object.container.album.musicAlbum</upnp:class><desc>SA_RINCON52231_X_#Svc52231-9f8e-Token</desc></item></DIDL-Lite>"
        home.favorites = [("Kind of Blue", "x-rincon-cpcontainer:1004206calbum%3a268443092?sid=204&flags=108&sn=7", saved)]
        let kitchen = home["Kitchen"]

        try await home.speaker("Kitchen").playAppleAlbum([AppleAlbumID("268443092")!], title: "Kind of Blue")
        XCTAssertEqual(kitchen.requested.last?.uri, "x-rincon-cpcontainer:1004206calbum%3a268443092?sid=204&flags=108&sn=7")
        XCTAssertEqual(kitchen.requested.last?.metadata, saved)

        // Another album borrows its account.
        try await home.speaker("Kitchen").playAppleAlbum([AppleAlbumID("300865222")!], title: "Blue Train")
        XCTAssertEqual(kitchen.requested.last?.uri, "x-rincon-cpcontainer:1004206calbum%3a300865222?sid=204&sn=7")
        XCTAssertEqual(try Element.parse(kitchen.requested.last!.metadata).descendants("desc").first?.text, "SA_RINCON52231_X_#Svc52231-9f8e-Token")
    }

    func testAnAlbumSonosCannotOpenPlaysSongBySong() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        let ids = (100..<104).map(String.init)

        // Apple Music can name no ID for an album in the library. Its songs have one.
        let unnamed = try await home.speaker("Kitchen").playAppleAlbum([], title: "Mine", songs: songs(ids))
        XCTAssertEqual(unnamed, PlaylistResult(added: 4, skipped: []))
        XCTAssertEqual(kitchen.queue, ids)
        XCTAssertFalse(kitchen.log.contains("AddURIToQueue"))

        kitchen.queue = ["1"]
        let refused = try await home.speaker("Kitchen").playAppleAlbum([AppleAlbumID("268443092")!], title: "Mine", order: .reversed, songs: songs(ids))
        XCTAssertEqual(refused.added, 4)
        XCTAssertEqual(kitchen.queue, ids.reversed())
        XCTAssertEqual(kitchen.state, "PLAYING")
    }

    func testSaysWhyAnAlbumDoesNotPlay() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2"]
        func message(_ ids: [AppleAlbumID], _ songs: (@Sendable () async throws -> [ApplePlaylistTrack])?) async -> String {
            do {
                _ = try await home.speaker("Kitchen").playAppleAlbum(ids, title: "Mine", songs: songs)
                return "played"
            } catch { return error.localizedDescription }
        }
        let alone = await message([AppleAlbumID("268443092")!], nil)
        XCTAssertEqual(alone, "Sonos could not open “Mine” (error 800). Check that the album plays in the Sonos app.")
        let unreadable = await message([]) { throw SonosError("Apple Music no longer has this album.") }
        XCTAssertEqual(unreadable, "Apple Music names no ID for “Mine”. The app then tried to add its songs one at a time, which also failed: Apple Music no longer has this album.")
        let nothing = await message([], nil)
        XCTAssertEqual(nothing, "“Mine” has no Apple Music album ID.")
        XCTAssertEqual(kitchen.queue, ["1", "2"])
    }

    func testASongReplacesTheQueueAndPlays() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2"]
        kitchen.playMode = "SHUFFLE"
        try await home.speaker("Kitchen").playAppleSong(ApplePlaylistTrack(identifiers: ["268443131", "i.AbC"], title: "Blue in Green"), expectedRooms: [kitchen.id])
        XCTAssertEqual(kitchen.queue, ["268443131"])
        XCTAssertEqual(kitchen.state, "PLAYING")
        XCTAssertEqual(kitchen.track, 1)
        XCTAssertEqual(kitchen.playMode, "NORMAL")
        XCTAssertEqual(kitchen.requested[0].uri, "x-sonos-http:song%3a268443131.mp4?sid=204&flags=8232")
    }

    func testASongGoneFromTheCatalogPlaysFromTheLibrary() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.refusedSongs = ["268443131"]
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1"]
        try await Speaker.$songRetryDelay.withValue(0) {
            try await home.speaker("Kitchen").playAppleSong(ApplePlaylistTrack(identifiers: ["268443131", "i.AbC"], title: "Blue in Green"))
        }
        XCTAssertEqual(kitchen.queue, ["i.AbC"])
        XCTAssertEqual(kitchen.state, "PLAYING")
    }

    func testSaysWhyASongDoesNotPlay() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.refusedSongs = ["100"]
        home.unplayableSongs = ["101"]
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2"]
        func message(_ ids: Set<String>) async -> String {
            do {
                try await Speaker.$songRetryDelay.withValue(0) {
                    try await Speaker.$playCheckInterval.withValue(.milliseconds(1)) {
                        try await home.speaker("Kitchen").playAppleSong(ApplePlaylistTrack(identifiers: ids, title: "Mine"))
                    }
                }
                return "played"
            } catch { return error.localizedDescription }
        }
        let refused = await message(["100"])
        XCTAssertEqual(refused, "Sonos could not open “Mine” (error 800). Check that the song plays in the Sonos app.")
        let unnamed = await message([])
        XCTAssertEqual(unnamed, "“Mine” has no Apple Music song ID.")
        XCTAssertEqual(kitchen.queue, ["1", "2"])
        let unplayable = await message(["101"])
        XCTAssertEqual(unplayable, "Sonos added “Mine” to the queue but could not play it. Check that Apple Music plays in the Sonos app.")
    }

    func testStationReplacesWhatPlays() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2"]
        try await home.speaker("Kitchen").playAppleStation(AppleStationID("ra.978194965")!, title: "Chill Station")
        XCTAssertEqual(kitchen.source, "x-sonosapi-radio:radio%3ara.978194965?sid=204&flags=8300")
        XCTAssertEqual(kitchen.state, "PLAYING")
        XCTAssertEqual(kitchen.queue, ["1", "2"])
        let didl = try Element.parse(kitchen.requested[0].metadata)
        XCTAssertEqual(didl.descendants("class").first?.text, "object.item.audioItem.audioBroadcast")
        XCTAssertEqual(didl.descendants("item").first?.attributes["id"], "100c706cradio%3ara.978194965")

        let playing = try await home.speaker("Kitchen").nowPlaying()
        XCTAssertEqual(playing.title, "Chill Station")
        XCTAssertTrue(playing.isStation)
        XCTAssertTrue(playing.isPlaying)
    }

    func testSongStationPlaysByItsSongSeededID() async throws {
        // Verified on real speakers: Sonos plays ra.<song catalog ID> with the address and metadata of any station.
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        let speaker = try await home.speaker("Kitchen")
        try await speaker.playAppleStation(AppleStationID("ra.268443131")!, title: "Blue In Green Station", expectedRooms: [kitchen.id])
        XCTAssertEqual(kitchen.source, "x-sonosapi-radio:radio%3ara.268443131?sid=204&flags=8300")
        XCTAssertEqual(kitchen.state, "PLAYING")
        let didl = try Element.parse(kitchen.requested[0].metadata)
        XCTAssertEqual(didl.descendants("title").first?.text, "Blue In Green Station")
        XCTAssertEqual(didl.descendants("item").first?.attributes["id"], "100c706cradio%3ara.268443131")
    }

    func testAStationAppleMusicLacksPutsBackWhatWasThere() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        home.missingStations = ["ra.999"]
        kitchen.queue = ["1", "2"]
        kitchen.source = kitchen.queueURI
        kitchen.state = "PAUSED_PLAYBACK"
        let speaker = try await home.speaker("Kitchen")
        do {
            try await speaker.playAppleStation(AppleStationID("ra.999")!, title: "Gone Station")
            XCTFail("A missing station should not play")
        } catch {
            XCTAssertTrue(error.localizedDescription.hasPrefix("Sonos could not play “Gone Station” (error 701)."), error.localizedDescription)
        }
        XCTAssertEqual(kitchen.source, kitchen.queueURI)
        XCTAssertEqual(kitchen.queue, ["1", "2"])
        XCTAssertNotEqual(kitchen.state, "PLAYING")
    }

    func testAStationAppleMusicLacksResumesWhatWasPlaying() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        home.missingStations = ["ra.999"]
        kitchen.queue = ["1", "2"]
        kitchen.source = kitchen.queueURI
        kitchen.state = "PLAYING"
        let speaker = try await home.speaker("Kitchen")
        do {
            try await speaker.playAppleStation(AppleStationID("ra.999")!, title: "Gone Station")
            XCTFail("A missing station should not play")
        } catch {}
        XCTAssertEqual(kitchen.source, kitchen.queueURI)
        XCTAssertEqual(kitchen.state, "PLAYING")
    }

    func testAStationAppleMusicLacksLeavesTheQueueWhereItWas() async throws {
        // A song that is only starting counts as playing.
        for (state, after) in [("PLAYING", "PLAYING"), ("TRANSITIONING", "PLAYING"), ("PAUSED_PLAYBACK", "STOPPED")] {
            let home = FixtureHousehold([["Kitchen"]])
            let kitchen = home["Kitchen"]
            home.missingStations = ["ra.999"]
            kitchen.queue = ["1", "2", "3"]
            kitchen.source = kitchen.queueURI
            kitchen.track = 3
            kitchen.played = 75
            kitchen.state = state
            do {
                try await home.speaker("Kitchen").playAppleStation(AppleStationID("ra.999")!, title: "Gone Station")
                XCTFail("A missing station should not play")
            } catch {}
            XCTAssertEqual(kitchen.state, after, state)
            XCTAssertEqual(kitchen.track, 3, state)
            XCTAssertEqual(kitchen.played, 75, state)
        }
    }

    func testAStationDoesNotStartWhenTheGroupChanged() async throws {
        let home = FixtureHousehold([["Kitchen", "Den"]])
        let speaker = try await home.speaker("Kitchen")
        do {
            try await speaker.playAppleStation(AppleStationID("ra.268443131")!, title: "Blue In Green Station", expectedRooms: [home["Kitchen"].id])
            XCTFail("The station should not play in rooms that were not chosen")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The Sonos group changed. Check the rooms and try again.")
        }
        XCTAssertEqual(home["Kitchen"].state, "STOPPED")
        XCTAssertTrue(home["Kitchen"].requested.isEmpty)
    }

    func testReadsTheAppleMusicSongPlayingNow() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        let speaker = try await home.speaker("Kitchen")
        // A station names its songs with this address, as seen on real speakers.
        kitchen.streamTrack = "x-sonosprog-http:song%3a1440950520.mp4?sid=204&flags=8232&sn=18"
        let playing = try await speaker.nowPlaying()
        XCTAssertEqual(playing.appleSong, .catalog("1440950520"))
        let fromStation = try await speaker.appleSong(trackURI: playing.track)
        XCTAssertEqual(fromStation, .catalog("1440950520"))
        let fromLibrary = try await speaker.appleSong(trackURI: "x-sonos-http:librarytrack%3ai.V7BazdZFVoN4MR.mp4?sid=204&flags=8232&sn=18")
        XCTAssertEqual(fromLibrary, .library("i.V7BazdZFVoN4MR"))
        // Another service's song is not taken for an Apple Music one.
        let other = try await speaker.appleSong(trackURI: "x-sonos-http:song%3a1440950520.mp4?sid=9&flags=8232")
        XCTAssertNil(other)
        let broadcast = try await speaker.appleSong(trackURI: "x-sonosapi-stream:station%3aFIP?sid=585&flags=8232")
        XCTAssertNil(broadcast)
    }

    func testAppleSongReference() {
        // As Sonos lists songs added one at a time, seen on real speakers.
        XCTAssertEqual(AppleSongReference(trackURI: "x-sonosapi-hls-static:song%3a268443131?sid=204&flags=8232&sn=1", serviceID: "204"), .catalog("268443131"))
        XCTAssertEqual(AppleSongReference(trackURI: "x-sonosapi-hls-static:librarytrack%3ai.AbC123dEf456?sid=204&flags=8232&sn=1"), .library("i.AbC123dEf456"))
        XCTAssertNil(AppleSongReference(trackURI: "x-sonosapi-hls-static:song%3a42?sid=204", serviceID: "9"))
        XCTAssertEqual(AppleSongReference(trackURI: "x-sonos-http:song%3A42.mp4?sid=204"), .catalog("42"))
        XCTAssertEqual(AppleSongReference(trackURI: "x-sonos-http:song%3a42.mp4?sid=204", serviceID: "204"), .catalog("42"))
        XCTAssertNil(AppleSongReference(trackURI: "x-sonos-http:song%3a42.mp4?sid=204", serviceID: "52231"))
        XCTAssertNil(AppleSongReference(trackURI: "x-sonos-http:song%3a42.mp4"))
        XCTAssertNil(AppleSongReference(trackURI: "x-sonos-http:song%3a042.mp4?sid=204"))
        XCTAssertNil(AppleSongReference(trackURI: "x-sonos-http:song%3a4x2.mp4?sid=204"))
        XCTAssertNil(AppleSongReference(trackURI: "x-sonos-http:librarytrack%3ai..mp4?sid=204"))
        XCTAssertNil(AppleSongReference(trackURI: "x-sonos-spotify:spotify%3atrack%3a1?sid=9"))
        XCTAssertNil(AppleSongReference(trackURI: ""))
    }

    func testTransportSourceRoundTrips() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        let speaker = try await home.speaker("Kitchen")
        kitchen.source = kitchen.queueURI
        let saved = try await speaker.transportSource()
        try await speaker.playAppleStation(AppleStationID("ra.268443131")!, title: "Blue In Green Station")
        try await speaker.restore(saved)
        XCTAssertEqual(kitchen.source, kitchen.queueURI)
        try await speaker.setGroupMuted(true)
        let muted = try await speaker.groupMuted()
        XCTAssertTrue(muted)
    }

    func testNowPlayingReadsTheTrackAndItsArtwork() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        home.playlists["pl.abc123"] = ["10", "11"]
        let speaker = try await home.speaker("Kitchen")
        try await speaker.playApplePlaylist([catalog], title: "Jazz")
        let playing = try await speaker.nowPlaying()
        XCTAssertEqual(playing.title, "Song 10")
        XCTAssertEqual(playing.artist, "Artist 10")
        XCTAssertEqual(playing.artwork?.absoluteString, "http://\(home["Kitchen"].host):1400/getaa?u=10")
        XCTAssertFalse(playing.isStation)
    }

    func testNowPlayingNamesABroadcastByItsStation() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.source = "x-sonosapi-stream:station%3aFIP?sid=585&flags=8232"
        kitchen.requested = [(kitchen.source, "<DIDL-Lite xmlns:dc=\"urn:dc\"><item><dc:title>FIP</dc:title></item></DIDL-Lite>")]
        kitchen.streamMetadata = "<DIDL-Lite xmlns:dc=\"urn:dc\" xmlns:r=\"urn:sonos\"><item><dc:title>fip-hifi.aac?id=radio</dc:title><r:streamContent>Nina Simone - Sinnerman</r:streamContent></item></DIDL-Lite>"
        let playing = try await home.speaker("Kitchen").nowPlaying()
        XCTAssertEqual(playing.title, "FIP")
        XCTAssertEqual(playing.artist, "Nina Simone - Sinnerman")
        XCTAssertTrue(playing.isStation)
        XCTAssertFalse(playing.isPlaying)
    }

    func testIdentifiers() {
        XCTAssertNotNil(ApplePlaylistID("pl.u-abc_DEF"))
        XCTAssertNotNil(ApplePlaylistID("p.abc"))
        XCTAssertNil(ApplePlaylistID("p."))
        XCTAssertNil(ApplePlaylistID("pl.abc?sid=1"))
        XCTAssertNil(ApplePlaylistID("1234"))
        XCTAssertNotNil(AppleAlbumID("268443092"))
        XCTAssertNotNil(AppleAlbumID("l.AbC-1_2"))
        XCTAssertNil(AppleAlbumID("l."))
        XCTAssertNil(AppleAlbumID("0"))
        XCTAssertNil(AppleAlbumID("-42"))
        XCTAssertNil(AppleAlbumID("pl.abc"))
        XCTAssertNil(AppleAlbumID("library:123"))
        XCTAssertNotNil(AppleStationID("ra.u-abc"))
        XCTAssertNil(AppleStationID("pl.abc"))
        XCTAssertEqual(ApplePlaylistTrack(identifiers: ["i.abc", "123"], title: "").sonosKey, "song%3a123")
        XCTAssertEqual(ApplePlaylistTrack(identifiers: ["i.abc"], title: "").sonosKey, "librarytrack%3ai.abc")
        XCTAssertNil(ApplePlaylistTrack(identifiers: ["123", "456"], title: "").sonosKey)
        XCTAssertNil(ApplePlaylistTrack(identifiers: ["-42"], title: "").sonosKey)
    }

    func testReadsLinkedAccountsFromTheControlAPI() {
        let json = #"{"items":[{"resource":{"id":{"serviceId":"204","accountId":"sn_7"}}},{"resource":{"id":{"serviceId":"9","accountId":"sn_2"}}}]}"#
        XCTAssertEqual(Speaker.accountSerials(favorites: Data(json.utf8), serviceID: "204"), ["7"])
    }
}

private actor Progress {
    var steps: [String] = []
    var noted: [String] = []
    func record(_ ready: Int, _ total: Int) { steps.append("\(ready)/\(total)") }
    func note(_ songs: [String]) { noted = songs }
}
