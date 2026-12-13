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
        try await home.speaker("Kitchen").playApplePlaylist([catalog], title: "Jazz", shuffle: true)
        XCTAssertEqual(home["Kitchen"].playMode, "SHUFFLE_NOREPEAT")
        XCTAssertTrue((1...3).contains(home["Kitchen"].track))
        XCTAssertEqual(home["Kitchen"].state, "PLAYING")
    }

    func testAddsSongsOneBatchAtATimeWhenSonosRefusesThePlaylist() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2"]
        let ids = (100..<120).map(String.init)
        let progress = Progress()

        let result = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids)) { added, total in
            await progress.record(added, total)
        }

        XCTAssertEqual(result, PlaylistResult(added: 20, skipped: []))
        XCTAssertEqual(kitchen.queue, ids)
        XCTAssertEqual(kitchen.batchSizes, [16, 4])
        XCTAssertEqual(kitchen.state, "PLAYING")
        XCTAssertEqual(kitchen.track, 1)
        // Playback starts after the first batch, before the rest is added.
        XCTAssertEqual(kitchen.log, ["AddMultipleURIsToQueue", "RemoveTrackRangeFromQueue", "SetAVTransportURI", "SetPlayMode", "Seek", "Play", "AddMultipleURIsToQueue"])
        XCTAssertEqual(kitchen.requested[1].uri, "x-sonos-http:song%3a100.mp4?sid=204&flags=8232")
        let steps = await progress.steps
        XCTAssertEqual(steps, ["16/20", "20/20"])
    }

    func testALongPlaylistPlaysItsFirstSongBeforeSonosAddsTheRest() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let ids = (100..<160).map(String.init)
        home.playlists["p.XyZ789"] = ids
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2"]
        let progress = Progress()

        let result = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids)) { added, total in
            await progress.record(added, total)
        }

        XCTAssertEqual(result, PlaylistResult(added: 60, skipped: []))
        // The first song plays alone, then Sonos adds the whole playlist, and the first song's second copy goes.
        XCTAssertEqual(kitchen.log, ["AddMultipleURIsToQueue", "SetAVTransportURI", "Seek", "Play", "SetPlayMode", "RemoveTrackRangeFromQueue",
                                     "AddURIToQueue", "RemoveTrackRangeFromQueue"])
        XCTAssertEqual(kitchen.batchSizes, [1])
        XCTAssertEqual(kitchen.queue, ids)
        XCTAssertEqual(kitchen.track, 1)
        XCTAssertEqual(kitchen.state, "PLAYING")
        XCTAssertEqual(kitchen.playMode, "NORMAL")
        let steps = await progress.steps
        XCTAssertEqual(steps, ["1/60", "60/60"])
    }

    func testFindsTheFirstSongsCopyByItsLibraryIDOrItsTitle() async throws {
        // Sonos lists a personal playlist's songs by their library IDs, while the app may ask for a catalog ID.
        for byTitle in [false, true] {
            let home = FixtureHousehold([["Kitchen"]])
            let library = (0..<60).map { "i.Lib\($0)" }
            home.playlists["p.XyZ789"] = library
            let kitchen = home["Kitchen"]
            if byTitle { kitchen.queueTitles = ["i.Lib0": "Opening"] }
            let entries: @Sendable () async throws -> [ApplePlaylistTrack] = {
                (0..<60).map { ApplePlaylistTrack(identifiers: byTitle && $0 == 0 ? ["900"] : ["\(900 + $0)", "i.Lib\($0)"],
                                                  title: $0 == 0 ? "Opening" : "Song \($0)") }
            }
            let result = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: entries)
            XCTAssertEqual(result.added, 60)
            XCTAssertEqual(kitchen.queue, ["900"] + library.dropFirst(), "matched by \(byTitle ? "title" : "ID")")
        }
    }

    func testPlaysOnWhenTheFirstSongEndsBeforeSonosAddsTheRest() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let ids = (100..<160).map(String.init)
        home.playlists["p.XyZ789"] = ids
        let kitchen = home["Kitchen"]
        kitchen.stopsWhileAddingPlaylist = true

        _ = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids))

        XCTAssertEqual(kitchen.queue, ids)
        XCTAssertEqual(kitchen.track, 2)
        XCTAssertEqual(kitchen.state, "PLAYING")
        XCTAssertEqual(Array(kitchen.log.suffix(2)), ["Seek", "Play"])
    }

    func testDoesNotRestartAQueueSomeoneStoppedDuringTheFirstSong() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let ids = (100..<160).map(String.init)
        home.playlists["p.XyZ789"] = ids
        let kitchen = home["Kitchen"]
        kitchen.stopsWhileAddingPlaylist = true
        kitchen.trackDuration = "0:04:00"

        _ = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids))

        XCTAssertEqual(kitchen.queue, ids)
        XCTAssertEqual(kitchen.state, "STOPPED")
        XCTAssertEqual(kitchen.track, 1)
    }

    func testAPlaylistThatOutlastsItsRequestIsFoundInTheQueue() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let ids = (100..<160).map(String.init)
        home.playlists["p.XyZ789"] = ids
        let kitchen = home["Kitchen"]
        kitchen.losesPlaylistReply = true

        let result = try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
            try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids))
        }

        XCTAssertEqual(result.added, 60)
        XCTAssertEqual(kitchen.queue, ids)
        XCTAssertEqual(kitchen.state, "PLAYING")
    }

    func testKeepsTheFirstSongsCopyWhenAnotherSongSharesItsTitle() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let library = (0..<60).map { "i.Lib\($0)" }
        home.playlists["p.XyZ789"] = library
        let kitchen = home["Kitchen"]
        kitchen.queueTitles = ["i.Lib0": "Intro", "i.Lib30": "Intro"]
        let entries: @Sendable () async throws -> [ApplePlaylistTrack] = {
            (0..<60).map { ApplePlaylistTrack(identifiers: $0 == 0 ? ["900"] : ["\(900 + $0)", "i.Lib\($0)"],
                                              title: $0 == 0 || $0 == 30 ? "Intro" : "Song \($0)") }
        }

        let result = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: entries)

        XCTAssertEqual(result.added, 61)
        XCTAssertEqual(kitchen.queue, ["900"] + library)
    }

    func testAFailedQuickStartLeavesTheQueueAndAddsThePlaylistTheUsualWay() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let ids = (100..<160).map(String.init)
        home.playlists["p.XyZ789"] = ids
        let kitchen = home["Kitchen"]
        kitchen.queue = ["1", "2"]
        kitchen.faultingOnce = ["Play"]

        let result = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids))

        XCTAssertEqual(result, PlaylistResult(added: 60, skipped: []))
        XCTAssertEqual(kitchen.queue, ids)
        XCTAssertEqual(kitchen.state, "PLAYING")
        // The opening song left without touching the previous queue.
        XCTAssertEqual(Array(kitchen.log.prefix(5)), ["AddMultipleURIsToQueue", "SetAVTransportURI", "Seek", "RemoveTrackRangeFromQueue", "AddURIToQueue"])
    }

    func testAPlaylistSonosFailsToAddIsNotSentAgainOnceItsFirstSongPlays() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let ids = (100..<160).map(String.init)
        home.playlists["p.XyZ789"] = ids
        let kitchen = home["Kitchen"]
        kitchen.failsPlaylistAdd = true

        do {
            _ = try await Speaker.$timeoutCheckInterval.withValue(.milliseconds(1)) {
                try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids))
            }
            XCTFail("Expected an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("started"))
        }
        // Sonos may still be adding the playlist, so neither a second request nor song batches follow.
        XCTAssertEqual(kitchen.batchSizes, [1])
        XCTAssertEqual(kitchen.queue, ["100"])
        XCTAssertEqual(kitchen.state, "PLAYING")
    }

    func testAShortPlaylistGoesStraightToSonos() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let ids = (100..<160).map(String.init)
        home.playlists["p.XyZ789"] = ids
        let read = Progress()
        let listing: @Sendable () async throws -> [ApplePlaylistTrack] = {
            await read.record(0, 0)
            return ids.map { ApplePlaylistTrack(identifiers: [$0], title: "Song \($0)") }
        }

        let result = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", expectedLength: 20, songs: listing)

        XCTAssertEqual(result.added, 60)
        XCTAssertEqual(home["Kitchen"].batchSizes, [])
        let reads = await read.steps
        XCTAssertEqual(reads, [])
    }

    func testAShuffledLongPlaylistStartsOnARandomSongAndShufflesOnceAdded() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let ids = (100..<160).map(String.init)
        home.playlists["p.XyZ789"] = ids
        let kitchen = home["Kitchen"]

        let result = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", shuffle: true, songs: songs(ids))

        XCTAssertEqual(result.added, 60)
        XCTAssertEqual(kitchen.queue.count, 60)
        XCTAssertEqual(Set(kitchen.queue), Set(ids))
        XCTAssertEqual(kitchen.track, 1)
        XCTAssertEqual(kitchen.playMode, "SHUFFLE_NOREPEAT")
        XCTAssertEqual(kitchen.log.last, "SetPlayMode")
    }

    func testALongPlaylistSonosRefusesGoesOnSongBySongAfterItsFirstSong() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let ids = (100..<160).map(String.init)
        let kitchen = home["Kitchen"]

        let result = try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: songs(ids))

        XCTAssertEqual(result, PlaylistResult(added: 60, skipped: []))
        XCTAssertEqual(kitchen.queue, ids)
        XCTAssertEqual(kitchen.batchSizes, [1, 16, 16, 16, 11])
        XCTAssertEqual(kitchen.log.filter { $0 == "Play" }.count, 1)
    }

    func testSongsThatArriveLateLeaveThePlaylistToSonos() async throws {
        let home = FixtureHousehold([["Kitchen"]])
        let ids = (100..<160).map(String.init)
        home.playlists["p.XyZ789"] = ids
        let slow: @Sendable () async throws -> [ApplePlaylistTrack] = {
            try await Task.sleep(for: .seconds(5))
            return ids.map { ApplePlaylistTrack(identifiers: [$0], title: "Song \($0)") }
        }
        let started = ContinuousClock.now
        let result = try await Speaker.$quickStartWait.withValue(.milliseconds(50)) {
            try await home.speaker("Kitchen").playApplePlaylist([personal], title: "Mine", songs: slow)
        }
        XCTAssertEqual(result.added, 60)
        XCTAssertEqual(home["Kitchen"].batchSizes, [])
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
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
    func record(_ added: Int, _ total: Int) { steps.append("\(added)/\(total)") }
}
