import XCTest
@testable import SonosVoiceRemote

final class StationPlannerTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var station: CustomStation {
        CustomStation(name: "Late night", seeds: [StationSeed(kind: .song, catalogID: "1", title: "One")])
    }
    private func song(_ id: Int, artist: String = "Artist", genres: Set<String> = ["Jazz"]) -> StationTrack {
        StationTrack(id: String(id), title: "Song \(id)", artist: artist, genres: genres)
    }

    func testRecordingIdentityIsConservative() {
        var a = song(10)
        a.isrc = "us-xxx-01-00123"
        var b = song(11)
        b.isrc = "USXXX0100123"
        XCTAssertTrue(a.sameRecording(as: b))
        b.isrc = nil
        b.title = a.title
        XCTAssertFalse(a.sameRecording(as: b))
        b.id = ""
        b.title = "  SONG   10\n"
        XCTAssertTrue(a.sameRecording(as: b))
        b.artist = "Cover Band"
        XCTAssertFalse(a.sameRecording(as: b))
        b.artist = a.artist
        for title in ["Song 10 (Live)", "Song 10, II", "Song 10 Remix"] {
            b.title = title
            XCTAssertFalse(a.sameRecording(as: b))
        }
        a.artistID = "101"
        b.artistID = "102"
        XCTAssertFalse(a.sameArtist(as: b))
        b.artistID = "101"
        b.artist = "Artist with guests"
        XCTAssertTrue(a.sameArtist(as: b))
    }

    func testRecordingAndArtistWindowsAreHalfOpen() {
        var plan = StationPlanner(station: station, now: now)
        var track = song(2)
        track.isrc = "CODE"
        var alternate = song(3)
        alternate.isrc = track.isrc
        let pool = StationPool(seeds: [song(1)], candidates: [song(1), track, alternate])
        for days in [7, 30, 90] {
            plan.station.repeatDays = days
            let boundary = now.addingTimeInterval(-Double(days * 86400))
            plan.plays = [StationPlay(track: alternate, date: boundary.addingTimeInterval(0.1))]
            XCTAssertTrue(plan.mix(from: pool, count: 2).isEmpty)
            plan.plays = [StationPlay(track: alternate, date: boundary)]
            XCTAssertEqual(plan.mix(from: pool, count: 2), [track])
        }
        for minutes in [30, 60, 120] {
            plan.station.artistMinutes = minutes
            let boundary = now.addingTimeInterval(-Double(minutes * 60))
            plan.plays = [StationPlay(track: song(4), date: boundary.addingTimeInterval(1))]
            XCTAssertTrue(plan.mix(from: pool, count: 2).isEmpty)
            plan.plays = [StationPlay(track: song(4), date: boundary)]
            XCTAssertEqual(plan.mix(from: pool, count: 2), [track])
        }
    }

    func testProjectedStartsAcrossRefillAndNoRepeatWithinSession() {
        var plan = StationPlanner(station: station, now: now)
        plan.station.artistMinutes = 30
        var first = song(2)
        first.duration = 1560
        let next = song(3, artist: "Other")
        XCTAssertEqual(next.length, 240)
        plan.position = StationPosition(tracks: [first, next], index: 1, elapsed: 20)
        let pool = StationPool(seeds: [song(1)], candidates: [first, song(4)])
        XCTAssertEqual(plan.mix(from: pool, count: 2), [song(4)])
        plan.position.tracks[0].duration = 1559
        XCTAssertTrue(plan.mix(from: pool, count: 2).isEmpty)
    }

    func testVarietyAndDiscoveryHaveIndependentEffects() {
        var plan = StationPlanner(station: station, now: now)
        var seed = song(1)
        seed.playlists = ["editorial"]
        seed.artistID = "A"
        var familiar = song(2, artist: "First")
        familiar.playlists = ["editorial"]
        familiar.inLibrary = true
        var novel = song(3, artist: "Second")
        novel.playlists = familiar.playlists
        novel.inLibrary = false
        var direct = song(4, artist: "Third", genres: ["Folk"])
        direct.artistID = "B"
        var distant = song(5, artist: "Fourth", genres: ["Rock"])
        distant.artistID = "C"
        let pool = StationPool(seeds: [seed], candidates: [familiar, novel, direct, distant, song(6, artist: "Fifth")],
                               similar: ["A": ["B"], "B": ["C"]])
        plan.station.variety = .narrow
        plan.station.discovery = 0
        XCTAssertEqual(plan.mix(from: pool, count: 10, draw: { 0.5 }), [familiar, novel])
        plan.station.discovery = 1
        XCTAssertEqual(plan.mix(from: pool, count: 10, draw: { 0.5 }), [novel, familiar])
        plan.station.variety = .balanced
        XCTAssertEqual(Set(plan.mix(from: pool, count: 10)), Set([familiar, novel, direct]))
        plan.station.variety = .adventurous
        XCTAssertEqual(Set(plan.mix(from: pool, count: 10)), Set(pool.candidates))
        plan.station.variety = .balanced
        plan.station.discovery = 0.5
        plan.ratings = [StationRating(track: song(7, artist: novel.artist), feedback: .up)]
        XCTAssertEqual(plan.mix(from: pool, count: 1, draw: { 0.35 }), [novel])
        plan.ratings = [StationRating(track: novel, feedback: .down)]
        XCTAssertFalse(plan.mix(from: pool, count: 10).contains(novel))
    }

    func testSeveralSeedsTakeTurnsEvenWithUnequalPoolsAndMissingMetadata() {
        var plan = StationPlanner(station: station, now: now)
        var seed = song(1), other = song(99, artist: "Another")
        seed.playlists = ["A"]
        other.playlists = ["B"]
        plan.station.seeds.append(StationSeed(kind: .artist, catalogID: "42", title: other.artist))
        var candidates = (2...60).map { song($0, artist: "Artist \($0)", genres: []) }
        for i in candidates.indices { candidates[i].playlists = ["A"] }
        candidates += [song(100, artist: other.artist, genres: []), song(101, artist: "Unrelated", genres: [])]
        let pool = StationPool(seeds: [seed, other], candidates: candidates)
        let mix = plan.mix(from: pool, count: 50, draw: { 0 })
        XCTAssertEqual(mix.count, 50)
        XCTAssertEqual(mix[1].id, "100")
        XCTAssertFalse(mix.contains { $0.id == "101" })
        plan.openings = Array(mix.prefix(3))
        XCTAssertNotEqual(plan.mix(from: pool, count: 1, draw: { 0 }).first, mix.first)
        XCTAssertTrue(plan.mix(from: StationPool(seeds: [], candidates: candidates), count: 4).isEmpty)
    }
}
