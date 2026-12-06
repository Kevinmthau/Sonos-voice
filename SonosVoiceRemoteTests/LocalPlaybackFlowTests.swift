import MusicKit
import SonosLAN
import UIKit
import XCTest
@testable import SonosVoiceRemote

@MainActor
final class LocalPlaybackFlowTests: XCTestCase {
    func testDeviceLibrarySongUsesVerifiedStoreIDForEveryOccurrence() async throws {
        func entry(_ id: String) throws -> Playlist.Entry {
            let data = Data("""
            {"id":"e1","type":"playlist-entries","attributes":{"position":0,"item":{
              "id":"\(id)","type":"songs","attributes":{"name":"One","artistName":"Artist",
              "playParams":{"kind":"song","id":"\(id)","isLibrary":true}}}}}
            """.utf8)
            return try JSONDecoder().decode(Playlist.Entry.self, from: data)
        }
        let deviceSong = try entry("8114874994968750802")
        let signedID = try entry("-2")
        XCTAssertTrue(AppleMusicLibrary.identifiers(deviceSong).isEmpty)
        let tracks = await AppleMusicLibrary.playbackTracks([signedID, deviceSong, deviceSong]) { ids in
            XCTAssertEqual(ids, [UInt64.max - 1, 8114874994968750802])
            return [8114874994968750802: "42"]
        }
        XCTAssertEqual(tracks.map(\.identifiers), [[], ["42"], ["42"]])
        XCTAssertEqual(tracks.last?.title, "One")
        XCTAssertEqual(tracks.last?.artist, "Artist")
    }

    func testCloudLibrarySongForAFavoriteCarriesLibraryAndCatalogIDs() throws {
        // The shape the Apple Music API returns for a library playlist's tracks.
        let data = Data("""
        {"id":"i.abc123","type":"library-songs","attributes":{"name":"One","artistName":"Artist",
          "playParams":{"id":"i.abc123","kind":"song","isLibrary":true,"reporting":true,"catalogId":"1440000001"}}}
        """.utf8)
        let track = try JSONDecoder().decode(Track.self, from: data)
        XCTAssertEqual(AppleMusicLibrary.identifiers(track), ["i.abc123", "1440000001"])
        XCTAssertEqual(track.title, "One")
        XCTAssertEqual(track.artistName, "Artist")
    }

    func testFavoritePlaybackPreservesTheChosenResourceAndRevalidatesItBeforeConfirmation() async throws {
        let speaker = SpeakerFixture(name: "Great Room")
        speaker.titles = ["101", "102", "101", "104"]
        speaker.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(speaker.host, forKey: "localSonos.seed")
        let history = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: history)
        }
        let system = LocalSystem(defaults: defaults, session: speaker.session(), backupDirectory: history)
        await system.discover()
        let favorite = try XCTUnwrap(system.favorites.first)
        // Even a fully matched set of existing queue tracks must respect the user's chosen favorite.
        let tracks = speaker.titles.map { ApplePlaylistTrack(identifiers: [$0], title: $0, artist: "") }
        func prepareFavorite() async {
            await system.preparePlaylist(title: favorite.title, musicID: "p.library", playlistIDs: ["p.library"],
                                         tracks: tracks, positions: [3, 2, 1, 0], order: .reverse, preferredFavorite: favorite)
        }
        await prepareFavorite()
        let request = try XCTUnwrap(system.confirmation, system.notice ?? "Expected a confirmation")
        guard case .playlist(_, let playback) = request, case .favorite(let chosen) = playback.source, case .reverse = playback.nativeOrder else {
            return XCTFail("Expected the selected native Sonos favorite")
        }
        XCTAssertEqual(chosen, favorite)
        XCTAssertEqual(playback.fallbackTracks.map(\.title), ["104", "101", "102", "101"])
        XCTAssertTrue(request.message.contains("4 tracks from Apple Music"))
        XCTAssertTrue(speaker.mutations.isEmpty)
        system.confirmation = nil
        await system.execute(request)
        XCTAssertNil(system.notice)
        XCTAssertEqual(system.transport?.state, "PLAYING")
        XCTAssertEqual(speaker.trackBatchSizes, [4])
        XCTAssertEqual(speaker.titles, ["101", "102", "101", "104", "104", "101", "102", "101"])

        let mutations = speaker.mutations
        speaker.providesFavorite = false
        await prepareFavorite()
        XCTAssertNil(system.confirmation)
        XCTAssertTrue(system.notice?.contains("favorite is unavailable in Great Room") == true)
        XCTAssertEqual(speaker.mutations, mutations)
    }

    func testRefusedFavoriteWithoutASongListExplainsWhatIsMissing() async throws {
        let speaker = SpeakerFixture(name: "Great Room")
        speaker.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(speaker.host, forKey: "localSonos.seed")
        let history = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: history)
        }
        let system = LocalSystem(defaults: defaults, session: speaker.session(), backupDirectory: history)
        await system.discover()
        let favorite = try XCTUnwrap(system.favorites.first)
        let original = speaker.titles
        // No song list: Apple Music was not connected, or the favorite's songs could not be read.
        await system.preparePlaylist(title: favorite.title, musicID: "", playlistIDs: [], tracks: [], positions: [],
                                     order: .reverse, preferredFavorite: favorite)
        let request = try XCTUnwrap(system.confirmation, system.notice ?? "Expected a confirmation")
        system.confirmation = nil
        await system.execute(request)
        let notice = try XCTUnwrap(system.notice)
        XCTAssertTrue(notice.hasPrefix("Sonos could not open “\(favorite.title)” (error 800)"), notice)
        XCTAssertTrue(notice.contains("one at a time"), notice)
        XCTAssertEqual(speaker.appendRequests, ["AddURI", "AddMultipleURIsToQueue"])
        XCTAssertEqual(speaker.titles, original)
        XCTAssertTrue(speaker.mutations.isEmpty)
    }

    func testFavoriteSkipsSongsAppleMusicCannotIdentifyAndNamesThem() async throws {
        let speaker = SpeakerFixture(name: "Great Room")
        speaker.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(speaker.host, forKey: "localSonos.seed")
        let history = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: history)
        }
        let system = LocalSystem(defaults: defaults, session: speaker.session(), backupDirectory: history)
        await system.discover()
        let favorite = try XCTUnwrap(system.favorites.first)
        let original = speaker.titles
        // A song that left the Apple Music catalog keeps its place in the playlist but has no ID.
        let tracks = [ApplePlaylistTrack(identifiers: ["101"], title: "One", artist: ""),
                      ApplePlaylistTrack(identifiers: [], title: "Gone", artist: ""),
                      ApplePlaylistTrack(identifiers: ["102"], title: "Two", artist: "")]
        await system.preparePlaylist(title: favorite.title, musicID: "", playlistIDs: [], tracks: tracks, positions: [0, 1, 2],
                                     order: .original, preferredFavorite: favorite)
        let request = try XCTUnwrap(system.confirmation, system.notice ?? "Expected a confirmation")
        XCTAssertTrue(request.message.contains("load the 2 tracks Apple Music identified in the same order and skip 1"), request.message)
        system.confirmation = nil
        await system.execute(request)
        XCTAssertEqual(speaker.titles, original + ["101", "102"])
        XCTAssertEqual(speaker.state, "PLAYING")
        XCTAssertEqual(system.notice, "“\(favorite.title)” is playing without 1 song that Apple Music or Sonos could not supply: “Gone”.")
    }

    func testLibraryIdentifiersIncludeTheCatalogIDsWhenShareURLsAreMissing() throws {
        let playlistData = Data("""
        {"id":"p.private","type":"library-playlists","attributes":{"name":"My Shazam Tracks",
        "playParams":{"kind":"playlist","id":"p.private","globalId":"pl.shared","isLibrary":true}}}
        """.utf8)
        let songData = Data("""
        {"id":"i.library","type":"library-songs","attributes":{"name":"One","artistName":"Artist",
        "playParams":{"kind":"song","id":"i.library","catalogId":"42","isLibrary":true}}}
        """.utf8)
        let playlist = try JSONDecoder().decode(Playlist.self, from: playlistData)
        let song = try JSONDecoder().decode(Song.self, from: songData)
        XCTAssertEqual(AppleMusicLibrary.identifiers(playlist), ["p.private", "pl.shared"])
        XCTAssertEqual(AppleMusicLibrary.identifiers(song), ["i.library", "42"])
    }

    func testGroupedVoiceFavoriteRetainsEveryOccurrenceAndWorksWithoutMusicKit() async throws {
        let speaker = SpeakerFixture(name: "Great Room")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(speaker.host, forKey: "localSonos.seed")
        defer { defaults.removePersistentDomain(forName: suite) }
        let system = LocalSystem(defaults: defaults, session: speaker.session(),
                                 backupDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(suite))
        await system.discover()
        let tracks = (0..<2_213).map { index in
            ApplePlaylistTrack(identifiers: [String(index % 1500 + 1)], title: "Song \(index % 1500)", artist: "Artist")
        }
        _ = try await system.appleVoicePlaylist("saved playlist in reverse", roomID: speaker.playerID, everywhere: true,
                                                 libraryEntries: { _ in tracks.map { ($0, nil) } }, libraryPlaylists: { [] })
        guard case .groupedPlaylist(_, _, _, let grouped) = system.confirmation else { return XCTFail("Expected a group confirmation") }
        XCTAssertEqual(grouped.fallbackTracks.map(\.identifiers), tracks.reversed().map(\.identifiers))
        XCTAssertTrue(system.confirmation?.message.contains("2213 tracks") == true)

        system.confirmation = nil
        _ = try await system.appleVoicePlaylist("saved playlist", roomID: speaker.playerID,
                                                 libraryEntries: { _ in throw URLError(.notConnectedToInternet) },
                                                 libraryPlaylists: { throw URLError(.notConnectedToInternet) })
        guard case .playlist(_, let native) = system.confirmation, case .favorite = native.source else {
            return XCTFail("Expected native favorite to remain playable")
        }
        XCTAssertTrue(native.fallbackTracks.isEmpty)
        XCTAssertTrue(speaker.mutations.isEmpty)
    }

    func testPlaylistMessagesCountSongsAndNameWhatFailed() throws {
        let id = try XCTUnwrap(ApplePlaylistID("p.mix"))
        let library = LocalPlaylist.library(id, title: "Mix", musicID: id.value)
        let tracks = [ApplePlaylistTrack(identifiers: ["101"], title: "One", artist: ""),
                      ApplePlaylistTrack(identifiers: ["local-file"], title: "Local", artist: ""),
                      ApplePlaylistTrack(identifiers: [], title: "Gone", artist: "")]
        let playback = try PlaylistPlayback(source: library, mode: .original, tracks: tracks, positions: [0, 1, 2])
        // An ID the speaker cannot address counts as unidentified, like a missing one.
        XCTAssertTrue(playback.fallbackMessage.contains("load the 1 tracks Apple Music identified in the same order and skip 2"), playback.fallbackMessage)
        XCTAssertFalse(playback.isFavorite)

        XCTAssertNil(PlaylistPlayback.skippedNotice(PlaylistLoadResult(), playlist: "Mix"))
        let skipped = try XCTUnwrap(PlaylistPlayback.skippedNotice(PlaylistLoadResult(skipped: ["Gone"]), playlist: "Mix"))
        XCTAssertEqual(skipped, "“Mix” is playing without 1 song that Apple Music or Sonos could not supply: “Gone”.")
        let stopped = try XCTUnwrap(PlaylistPlayback.skippedNotice(
            PlaylistLoadResult(skipped: ["A", "B", "C", "D", "E"], notAttempted: ["F", "G"]), playlist: "Mix"))
        XCTAssertTrue(stopped.contains("without 5 songs"), stopped)
        XCTAssertTrue(stopped.contains("stopped adding songs after Sonos refused 5 in a row; 2 songs after that were not added"), stopped)
        XCTAssertFalse(stopped.contains("“F”"), stopped)

        func message(_ reason: PlaylistRejectedError.Reason, count: Int, favorite: Bool) -> String {
            AppleMusicLibrary.rejectionMessage(title: "Mix", rejection: PlaylistRejectedError(code: "800", songCount: count, reason: reason),
                                               fromFavorite: favorite, authorized: true)
        }
        XCTAssertTrue(message(.noSongList, count: 0, favorite: true).contains("Library → Playlists"))
        XCTAssertFalse(message(.noSongList, count: 0, favorite: false).contains("Library → Playlists"))
        XCTAssertTrue(message(.noAddressableSongs, count: 3, favorite: true).contains("could not identify any of its 3 songs"))
        let reference = message(.unusableReference, count: 3, favorite: true)
        XCTAssertFalse(reference.contains("identify"), reference)
        XCTAssertTrue(reference.contains("account details"), reference)
    }

    func testDateOrderExplainsUnreadableAddedDatesWithoutOfferingAFallback() async throws {
        let speaker = SpeakerFixture()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(speaker.host, forKey: "localSonos.seed")
        let system = LocalSystem(defaults: defaults, session: speaker.session(),
                                 backupDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(suite))
        await system.discover()
        do {
            _ = try await system.appleVoicePlaylist("saved playlist newest first", roomID: speaker.playerID,
                                                    libraryEntries: { _ in throw ProbeError("Sonos can still try to open the playlist.") },
                                                    libraryPlaylists: { [] })
            XCTFail("Prepared a date order without dates")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("Sonos can still try"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("newest first"), error.localizedDescription)
        }
        XCTAssertNil(system.confirmation)
        XCTAssertTrue(speaker.mutations.isEmpty)
    }

    func testGroupedPlaylistChecksTheOriginalInputBeforeMovingRooms() async throws {
        let study = SpeakerFixture(playerID: "RINCON_STUDY", name: "Study")
        let den = SpeakerFixture(playerID: "RINCON_DEN", name: "Den")
        let home = FixtureHousehold([[study], [den]])
        let initialGroups = home.topology
        study.source = "https://audio.example/podcast"
        study.state = "PAUSED_PLAYBACK"
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(study.host, forKey: "localSonos.seed")
        let history = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: history)
        }
        let system = LocalSystem(defaults: defaults, session: study.session(), backupDirectory: history)
        await system.discover()
        func prepare() async throws {
            _ = try await system.appleVoicePlaylist("saved playlist", roomID: study.playerID, everywhere: true,
                                                    libraryEntries: { _ in [] }, libraryPlaylists: { [] })
        }
        try await prepare()
        let request = try XCTUnwrap(system.confirmation)
        system.confirmation = nil
        study.transportActionsFault = "401"
        await system.execute(request)
        XCTAssertEqual(home.topology, initialGroups)
        XCTAssertTrue(den.mutations.isEmpty && study.mutations.isEmpty)
        do {
            try await prepare()
            XCTFail("Offered a group change with an unrestorable input")
        } catch { XCTAssertTrue(error.localizedDescription.contains("playback position")) }
        XCTAssertNil(system.confirmation)
    }

    func testVoicePrefersAnExactLibraryTitleAndDetectsAmbiguityAcrossSources() async throws {
        let speaker = SpeakerFixture()
        speaker.favoriteURI = "x-rincon-cpcontainer:1006206clibraryplaylist%3ap.favorite?sid=412&sn=household"
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(speaker.host, forKey: "localSonos.seed")
        let system = LocalSystem(defaults: defaults, session: speaker.session(),
                                 backupDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(suite))
        await system.discover()

        func prepare(_ query: String, personal: [LocalPlaylist]) async throws -> LocalPlaylist {
            system.confirmation = nil
            _ = try await system.appleVoicePlaylist(query, roomID: speaker.playerID,
                                                    libraryEntries: { _ in [] }, libraryPlaylists: { personal })
            guard case .playlist(_, let playback) = system.confirmation else { throw ProbeError("Expected a playlist confirmation.") }
            return playback.source
        }
        let other = try XCTUnwrap(ApplePlaylistID("p.other"))
        let exact = try await prepare("saved", personal: [.library(other, title: "Saved", musicID: other.value)])
        XCTAssertEqual(exact.title, "Saved")

        do {
            _ = try await prepare("saved", personal: [.library(other, title: "Saved songs", musicID: other.value)])
            XCTFail("Accepted a partial match shared by two different playlists")
        } catch { XCTAssertNil(system.confirmation) }

        let counterpart = try XCTUnwrap(LocalPlaylist.library(title: "Saved playlist", musicID: "local-id",
                                                              identifiers: ["p.favorite", "pl.shared"]))
        let same = try await prepare("saved playlist", personal: [counterpart])
        guard case .favorite(let item) = same else { return XCTFail("Expected the matching native favorite") }
        XCTAssertEqual(item.uri, speaker.favoriteURI)
        XCTAssertTrue(speaker.mutations.isEmpty)
    }

    func testPlaybackResumingEnablesQueueEditsWithoutAnotherDirectoryRead() async throws {
        let speaker = SpeakerFixture()
        speaker.state = "TRANSITIONING"
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(speaker.host, forKey: "localSonos.seed")
        let system = LocalSystem(defaults: defaults, session: speaker.session(),
                                 backupDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(suite))
        await system.discover()
        let before = try XCTUnwrap(system.snapshot)
        XCTAssertNotNil(before.reverseUnavailable)
        let entriesRead = speaker.entriesRead
        await system.send(.play)
        let resumed = try XCTUnwrap(system.snapshot)
        XCTAssertEqual(resumed.listing.updateID, before.listing.updateID)
        XCTAssertEqual(resumed.transport.state, "PLAYING")
        XCTAssertNil(resumed.reverseUnavailable)
        XCTAssertNil(resumed.queueEditUnavailable)
        // Polling the revision uses a single-entry browse; a full snapshot would read all four.
        XCTAssertLessThanOrEqual(speaker.entriesRead - entriesRead, 1)
    }

    func testPlaylistFillReportsProgressAndAllowsPauseAndResumeWithoutUnlockingQueueEdits() async throws {
        let speaker = SpeakerFixture(name: "Great Room")
        speaker.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        speaker.source = "x-sonosapi-radio:previous"
        speaker.state = "PAUSED_PLAYBACK"
        speaker.responseLimit = 100
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(speaker.host, forKey: "localSonos.seed")
        let history = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: history)
        }
        let system = LocalSystem(defaults: defaults, session: speaker.session(), backupDirectory: history)
        // Hold the rest of the playlist until the first window has been checked. A short interval here lets a
        // slow machine start the next window while execute is still refreshing the rooms.
        system.pendingPlaylistCheckInterval = .seconds(3600)
        await system.discover()
        let favorite = try XCTUnwrap(system.favorites.first)
        let tracks = (101...612).map { ApplePlaylistTrack(identifiers: [String($0)], title: String($0), artist: "Artist") }
        await system.preparePlaylist(title: favorite.title, musicID: "", playlistIDs: [], tracks: tracks,
                                     positions: Array(tracks.indices), order: .original, preferredFavorite: favorite)
        let request = try XCTUnwrap(system.confirmation)
        system.confirmation = nil
        let playing = Task { await system.execute(request) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while system.playlistProgress == nil, ContinuousClock.now < deadline { await Task.yield() }
        let progress = try XCTUnwrap(system.playlistProgress)
        XCTAssertEqual(progress.total, tracks.count)
        XCTAssertGreaterThanOrEqual(progress.added, 16)
        XCTAssertEqual(system.transport?.source, "x-rincon-queue:\(speaker.playerID)#0")
        XCTAssertTrue(system.busy && system.canTogglePlayback(in: speaker.playerID))
        do {
            try await system.withChange { XCTFail("A queue edit overlapped the playlist load") }
            XCTFail("Expected the queue-edit lock to remain held")
        } catch {}
        await system.send(.pause)
        XCTAssertEqual(system.transport?.state, "PAUSED_PLAYBACK")
        await system.send(.play)
        XCTAssertEqual(system.transport?.state, "PLAYING")
        await system.send(.pause)
        XCTAssertTrue(system.busy)
        await playing.value
        XCTAssertNil(system.notice)
        XCTAssertNil(system.playlistProgress)
        XCTAssertEqual(system.transport?.state, "PAUSED_PLAYBACK")
        // Only the first 100 songs are queued. The rest waits for the listener.
        XCTAssertEqual(speaker.titles.count, 4 + 100)
        let pending = try XCTUnwrap(system.pendingPlaylist)
        XCTAssertEqual(pending.next.remaining, tracks.count - 100)
        XCTAssertFalse(system.busy)
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
        system.pendingPlaylistCheckInterval = .milliseconds(20)
        // The rest is added a window at a time straight away, without moving playback.
        let finished = ContinuousClock.now.advanced(by: .seconds(15))
        while system.pendingPlaylist != nil, ContinuousClock.now < finished { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(system.pendingPlaylist)
        XCTAssertNil(system.notice)
        XCTAssertEqual(speaker.titles.count, 4 + tracks.count)
        XCTAssertEqual(speaker.track, 5)
        XCTAssertEqual(speaker.state, "PAUSED_PLAYBACK")
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
    }

    func testShuffleUsesSonosShuffleAndFallsBackToAddingSongsWhenRefused() async throws {
        for refused in [false, true] {
            let speaker = SpeakerFixture(name: "Great Room")
            if refused { speaker.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"] }
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(speaker.host, forKey: "localSonos.seed")
            let history = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: history)
            }
            let system = LocalSystem(defaults: defaults, session: speaker.session(), backupDirectory: history)
            await system.discover()
            let favorite = try XCTUnwrap(system.favorites.first)
            let tracks = (101...110).map { ApplePlaylistTrack(identifiers: [String($0)], title: String($0), artist: "Artist") }
            await system.preparePlaylist(title: favorite.title, musicID: "", playlistIDs: [], tracks: tracks,
                                         positions: Array(tracks.indices), order: .shuffle, preferredFavorite: favorite)
            let request = try XCTUnwrap(system.confirmation)
            system.confirmation = nil
            XCTAssertTrue(request.message.contains("can't be restored"))
            await system.execute(request)
            XCTAssertNil(system.notice)
            XCTAssertEqual(speaker.state, "PLAYING")
            if refused {
                // The app adds the songs in its own shuffle after the earlier queue, which it can restore.
                XCTAssertEqual(speaker.titles.count, 4 + tracks.count)
                XCTAssertEqual(Set(speaker.titles.dropFirst(4)), Set(tracks.map { $0.identifiers.first! }))
                XCTAssertEqual(speaker.mode, "NORMAL")
                XCTAssertEqual(system.recoveries.count, 1)
            } else {
                XCTAssertEqual(speaker.titles, speaker.expandedPlaylistTitles)
                XCTAssertEqual(speaker.mode, "SHUFFLE_NOREPEAT")
                XCTAssertTrue(system.recoveries.isEmpty)
            }
        }
    }

    func testSwitchingSourceStopsAddingTheRestOfAPlaylist() async throws {
        let speaker = SpeakerFixture(name: "Great Room")
        speaker.rejectedAppends = ["AddURI", "AddMultipleURIsToQueue"]
        speaker.responseLimit = 100
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(speaker.host, forKey: "localSonos.seed")
        let history = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: history)
        }
        let system = LocalSystem(defaults: defaults, session: speaker.session(), backupDirectory: history)
        system.pendingPlaylistCheckInterval = .milliseconds(200)
        await system.discover()
        let favorite = try XCTUnwrap(system.favorites.first)
        let tracks = (101...400).map { ApplePlaylistTrack(identifiers: [String($0)], title: String($0), artist: "Artist") }
        await system.preparePlaylist(title: favorite.title, musicID: "", playlistIDs: [], tracks: tracks,
                                     positions: Array(tracks.indices), order: .original, preferredFavorite: favorite)
        let request = try XCTUnwrap(system.confirmation)
        system.confirmation = nil
        await system.execute(request)
        XCTAssertNotNil(system.pendingPlaylist)
        XCTAssertEqual(speaker.titles.count, 4 + 100)
        // Between windows the queue lock is free for other changes.
        try await system.withChange(mutatesSpeaker: false) {}
        speaker.source = "x-sonosapi-radio:other"
        let stopped = ContinuousClock.now.advanced(by: .seconds(8))
        while system.pendingPlaylist != nil, ContinuousClock.now < stopped { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(system.pendingPlaylist)
        XCTAssertNil(system.notice)
        XCTAssertEqual(speaker.titles.count, 4 + 100)
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
    }

    func testSelectingAGroupedRoomPlaysAnUnfavoritedLibraryPlaylistAndRestoresItsIdleGroup() async throws {
        let kitchen = SpeakerFixture(playerID: "RINCON_KITCHEN", name: "Kitchen")
        let study = SpeakerFixture(playerID: "RINCON_STUDY", name: "Study")
        let office = SpeakerFixture(playerID: "RINCON_OFFICE", name: "Office")
        _ = FixtureHousehold([[kitchen], [study, office]])
        study.providesFavorite = false
        study.expectedAppleID = "p.library123"
        study.expandedPlaylistTitles = ["101", "102", "103"]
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
        let tracks = zip(["i.one", "i.two", "i.three"], study.expandedPlaylistTitles).map { library, catalog in
            ApplePlaylistTrack(identifiers: [library, catalog], title: catalog, artist: "")
        }
        await system.preparePlaylist(title: "My playlist", musicID: "p.library123", playlistIDs: ["p.library123"], tracks: tracks,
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
        XCTAssertEqual(study.titles, ["103", "102", "101"])
        XCTAssertEqual(system.selectedMember?.name, "Office")
        XCTAssertTrue(kitchen.mutations.isEmpty && office.mutations.isEmpty)
        let restarted = LocalSystem(defaults: defaults, session: kitchen.session(), backupDirectory: history)
        XCTAssertTrue(restarted.recoveries.isEmpty, "History should be published asynchronously after initialization")
        await restarted.discover()
        XCTAssertEqual(restarted.selectedMember?.name, "Office")
        let native = try XCTUnwrap(ApplePlaylistID("p.library123"))
        _ = try await restarted.appleVoicePlaylist("drive in original order", roomID: office.playerID, libraryEntries: { _ in [] }) {
            [.library(native, title: "Evening Drive Mix", musicID: native.value)]
        }
        let voiceRequest = try XCTUnwrap(restarted.confirmation)
        XCTAssertEqual(voiceRequest.group.coordinator.id, study.playerID)
        XCTAssertTrue(voiceRequest.message.contains("original order"))
        restarted.confirmation = nil
        do {
            _ = try await restarted.appleVoicePlaylist("drive", roomID: office.playerID, libraryEntries: { _ in [] }) {
                [.library(native, title: "Morning Drive", musicID: native.value), .library(native, title: "Evening Drive", musicID: native.value)]
            }
            XCTFail("Accepted an ambiguous playlist name")
        } catch { XCTAssertNil(restarted.confirmation) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while restarted.recoveries.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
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

    func testPlaybackClockKeepsASampleThatAgreesWithIt() {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        let clock = PlaybackClock(elapsed: 10, at: start, playing: true, trackURI: "song", track: 1)
        let later = start.addingTimeInterval(12)
        XCTAssertEqual(clock.incorporating(elapsed: 22, playing: true, trackURI: "song", track: 1, now: later), clock)
        XCTAssertEqual(clock.incorporating(elapsed: nil, playing: true, trackURI: "song", track: 1, now: later), clock)
        XCTAssertEqual(clock.incorporating(elapsed: 0, playing: true, trackURI: "", track: 0, now: later), clock)
        let seek = clock.incorporating(elapsed: 40, playing: true, trackURI: "song", track: 1, now: later)
        XCTAssertEqual(seek.elapsed, 40)
        XCTAssertEqual(seek.at, later)
        let next = clock.incorporating(elapsed: 1, playing: true, trackURI: "other", track: 2, now: later)
        XCTAssertEqual(next.trackURI, "other")
        XCTAssertEqual(next.elapsed, 1)
        XCTAssertFalse(clock.incorporating(elapsed: 12, playing: false, trackURI: "song", track: 1, now: later).playing)
    }

    func testRefreshingTheSameRoomKeepsTheQueueVolumeAndPlayhead() async throws {
        let speaker = SpeakerFixture(name: "Great Room")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let history = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: history)
        }
        defaults.set(speaker.host, forKey: "localSonos.seed")
        let system = LocalSystem(defaults: defaults, session: speaker.session(), backupDirectory: history)
        await system.discover()
        let volume = try XCTUnwrap(system.groupVolume)
        let queue = try XCTUnwrap(system.snapshot).listing.items.count
        let playhead = try XCTUnwrap(system.playhead)
        XCTAssertEqual(playhead.elapsed, 7)
        speaker.elapsed = "0:00:08"
        speaker.failGroupVolume = true
        await system.discover(force: true)
        XCTAssertEqual(system.groupVolume, volume)
        XCTAssertEqual(system.snapshot?.listing.items.count, queue)
        XCTAssertEqual(system.playhead, playhead)
        speaker.elapsed = "0:01:00"
        await system.discover(force: true)
        XCTAssertEqual(system.playhead?.elapsed, 60)
        XCTAssertNotEqual(system.playhead?.at, playhead.at)
    }

    func testADepartedRoomSelectsOneThatRemains() async throws {
        let kitchen = SpeakerFixture(playerID: "RINCON_KITCHEN", name: "Kitchen")
        let study = SpeakerFixture(playerID: "RINCON_STUDY", name: "Study")
        let household = FixtureHousehold([[kitchen], [study]])
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let history = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: history)
        }
        defaults.set(kitchen.host, forKey: "localSonos.seed")
        let system = LocalSystem(defaults: defaults, session: kitchen.session(), backupDirectory: history)
        await system.discover()
        XCTAssertEqual(system.selected?.coordinator.id, kitchen.playerID)
        try household.drop(kitchen.playerID)
        await system.applyTopology([try await kitchen.connect().groups()])
        XCTAssertEqual(system.selected?.coordinator.id, study.playerID)
        XCTAssertEqual(system.selectedMember?.id, study.playerID)
        XCTAssertNotNil(system.snapshot)
        XCTAssertNil(system.notice)
    }

    func testCoordinatorAddressChangeKeepsPlaybackAndRestartsMonitoring() async throws {
        let speaker = SpeakerFixture(name: "Great Room")
        speaker.albumArtURI = "/getaa?u=one"
        let household = FixtureHousehold([[speaker]])
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let history = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: history)
        }
        defaults.set(speaker.host, forKey: "localSonos.seed")
        let system = LocalSystem(defaults: defaults, session: speaker.session(), backupDirectory: history)
        await system.discover()
        let playhead = try XCTUnwrap(system.playhead)
        let monitor = system.playbackMonitorID
        XCTAssertEqual(system.artwork?.host, speaker.location.host)
        let alias = "moved-" + UUID().uuidString.lowercased() + ".local"
        speaker.advertise(at: alias)
        try household.relocate(speaker.playerID, to: URL(string: "http://\(alias):1400/xml/device_description.xml")!)
        await system.applyTopology([try await speaker.connect().groups()])
        XCTAssertEqual(system.playhead, playhead)
        XCTAssertEqual(system.artwork?.host, alias)
        XCTAssertEqual(system.snapshot?.group.coordinator.location.host, alias)
        XCTAssertNotEqual(system.playbackMonitorID, monitor)
        XCTAssertTrue(system.playbackMonitorID.contains(alias))
        XCTAssertNil(system.notice)
    }

    func testArtworkStaysForTheSameTrackAndClearsWhenTheNextHasNone() async throws {
        let speaker = SpeakerFixture(name: "Great Room")
        speaker.track = 1
        speaker.albumArtURI = "/getaa?u=one"
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let history = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: history)
        }
        defaults.set(speaker.host, forKey: "localSonos.seed")
        let system = LocalSystem(defaults: defaults, session: speaker.session(), backupDirectory: history)
        await system.discover()
        let art = try XCTUnwrap(system.artwork)
        XCTAssertTrue(art.absoluteString.contains("getaa"))
        speaker.albumArtURI = nil
        await system.discover(force: true)
        XCTAssertEqual(system.artwork, art)
        speaker.track = 2
        await system.discover(force: true)
        XCTAssertNil(system.artwork)
        XCTAssertNil(system.notice)
    }

    func testAStaleSampleDoesNotCancelASmallSeek() async throws {
        let speaker = SpeakerFixture(name: "Great Room")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let history = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: history)
        }
        defaults.set(speaker.host, forKey: "localSonos.seed")
        let system = LocalSystem(defaults: defaults, session: speaker.session(), backupDirectory: history)
        await system.discover()
        let playhead = try XCTUnwrap(system.playhead)
        XCTAssertEqual(playhead.elapsed, 7)
        speaker.stalePositionReads = 1
        await system.seek(8)
        XCTAssertEqual(system.playhead, playhead)
        XCTAssertNil(system.notice)
        await system.discover(force: true)
        XCTAssertEqual(system.playhead?.elapsed, 8)
        XCTAssertEqual(system.playhead?.trackURI, playhead.trackURI)
    }
}
