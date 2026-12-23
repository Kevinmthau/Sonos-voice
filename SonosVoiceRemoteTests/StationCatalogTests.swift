import XCTest
import SonosLAN
@testable import SonosVoiceRemote

final class StationCatalogTests: XCTestCase {
    private let song = StationSeed(kind: .song, catalogID: "1", title: "The Seed")
    private let artist = StationSeed(kind: .artist, catalogID: "20", title: "Quartet")

    private actor Catalog {
        var requests: [StationCatalog.Request] = []
        private var inFlight = 0
        var peak = 0

        func read(_ request: StationCatalog.Request) async throws -> StationCatalog.Page {
            requests.append(request)
            inFlight += 1
            defer { inFlight -= 1 }
            peak = max(peak, inFlight)
            await Task.yield()
            switch request {
            case .library:
                return .init(library: [
                    StationTrack(id: "3", title: "Deep cut", artist: "Trio"),
                    StationTrack(id: "4", title: "From the library", artist: "Duo", genres: ["Jazz"]),
                    StationTrack(id: "5", title: "Unrelated", artist: "Other", genres: ["Rock"])
                ])
            case .songs(["1"]):
                return .init(songs: [StationTrack(id: "1", title: "The Seed", artist: "Trio", artistID: "10", isrc: "US1", genres: ["Jazz"])],
                             songAlbums: ["1": "100"])
            case .songs(let ids):
                return .init(songs: ids.filter { $0 == "4" || $0 == "6" }.map {
                    StationTrack(id: $0, title: "Personal", artist: "Duo", artistID: "11")
                })
            case .artist("10"):
                return .init(artists: [.init(id: "10", name: "Trio", similar: ["11", "12"], albums: ["100", "101"], playlists: ["pl.a"])])
            case .artist("20"):
                return .init(artists: [.init(id: "20", name: "Quartet", genres: ["Blues"], similar: ["21", "12"], playlists: ["pl.b"])])
            case .artist("11"):
                return .init(songs: [StationTrack(id: "7", title: "Top song", artist: "Duo")],
                             artists: [.init(id: "11", name: "Duo", similar: ["13"])])
            case .artist("21"):
                throw URLError(.timedOut)
            case .artist(let id):
                return .init(songs: [StationTrack(id: id + "0", title: "Neighbor", artist: "Guest", artistID: id)],
                             artists: [.init(id: id, name: "Guest")])
            case .seedAlbum("100"):
                return .init(songs: [StationTrack(id: "2", title: "B side", artist: "Trio", isrc: "US2")],
                             albumPlaylists: ["100": ["pl.c"]])
            case .seedAlbum:
                return .init()
            case .albums(let ids):
                XCTAssertEqual(ids, ["101"])
                return .init(songs: [StationTrack(id: "3", title: "Deep cut", artist: "Trio")])
            case .playlists(let ids):
                XCTAssertEqual(Set(ids), ["pl.a", "pl.b", "pl.c"])
                return .init(songs: [StationTrack(id: "2", title: "B side", artist: "Trio", playlists: ["pl.c"]),
                                     StationTrack(id: "8", title: "Guest", artist: "Solo", playlists: ["pl.b"])])
            }
        }
    }

    func testCumulativeExpansionUsesRealRelationshipsLibraryAndCachedPlaylist() async throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let lists = SongLists(file: file)
        let saved = SavedItem(id: "pl.saved", kind: .playlist, appleIDs: ["pl.saved"], title: "Mine", subtitle: "", artwork: nil)
        _ = try await lists.songs(of: saved) { _ in ["1", "6"].map { ApplePlaylistTrack(identifiers: [$0], title: "Song") } }
        let catalog = Catalog()
        let search = StationCatalog(seeds: [song, artist], variety: .balanced, saved: [saved], lists: lists) { try await catalog.read($0) }

        let first = try await search.next()
        let pool = try XCTUnwrap(first)
        XCTAssertEqual(pool.seeds.map(\.artistID), ["10", "20"])
        XCTAssertEqual(pool.seeds[0].playlists, ["pl.a", "pl.c", "pl.saved"])
        XCTAssertEqual(pool.seeds[1].playlists, ["pl.b"])
        XCTAssertEqual(pool.similar["10"], ["11", "12"])
        let tracks = Dictionary(uniqueKeysWithValues: pool.candidates.map { ($0.id, $0) })
        XCTAssertEqual(Set(tracks.keys), ["2", "3", "4", "6", "7", "8"])
        XCTAssertEqual(tracks["2"]?.isrc, "US2")
        XCTAssertEqual(tracks["2"]?.playlists, ["pl.c"])
        XCTAssertEqual(tracks["3"]?.inLibrary, true)
        XCTAssertEqual(tracks["4"]?.inLibrary, true)
        XCTAssertEqual(tracks["6"]?.playlists, ["pl.saved"])
        XCTAssertEqual(tracks["7"]?.artistID, "11")
        XCTAssertNil(tracks["8"]?.inLibrary)
        let requests = await catalog.requests
        XCTAssertTrue(requests.contains(.artist("21")), "A timeout for a neighbor still leaves the successful reads.")
        XCTAssertFalse(requests.contains(.artist("12")), "The rest is read only if the planner needs another batch.")
        let second = try await search.next()
        XCTAssertEqual(second?.candidates.count, tracks.count + 1)
        let exhausted = try await search.next()
        XCTAssertNil(exhausted)
        let all = await catalog.requests
        XCTAssertEqual(all.count, Set(all).count)
        XCTAssertFalse(all.contains(.artist("13")))
        let peak = await catalog.peak
        XCTAssertLessThanOrEqual(peak, 3)
    }

    func testAdventurousExpandsToSecondDegreeOnly() async throws {
        let catalog = Catalog()
        let search = StationCatalog(seeds: [song, artist], variety: .adventurous, saved: [], lists: SongLists()) { try await catalog.read($0) }
        _ = try await search.next()
        let pool = try await search.next()
        XCTAssertEqual(pool?.similar["11"], ["13"])
        XCTAssertTrue(pool?.candidates.contains { $0.artistID == "13" } == true)
    }

    func testMissingSeedIsNotSilentlyDropped() async {
        let search = StationCatalog(seeds: [song, artist], variety: .balanced, saved: [], lists: SongLists()) { request in
            if request == .artist("20") { return .init(artists: [.init(id: "20", name: "Quartet")]) }
            return .init()
        }
        do {
            _ = try await search.next()
            XCTFail("Expected an unavailable seed error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(song.title))
        }
    }

    func testStorefrontCanReturnAReplacementCatalogID() async throws {
        let search = StationCatalog(seeds: [song], variety: .balanced, saved: [], lists: SongLists()) { request in
            switch request {
            case .library: return .init()
            case .songs(["1"]):
                return .init(songs: [StationTrack(id: "91", title: "The Seed", artist: "Trio", artistID: "10", isrc: "US1")])
            case .artist("10"):
                return .init(songs: [StationTrack(id: "2", title: "Same artist", artist: "Trio")],
                             artists: [.init(id: "10", name: "Trio")])
            default: XCTFail("Unexpected request"); return .init()
            }
        }
        let pool = try await search.next()
        XCTAssertEqual(pool?.seeds.first?.id, "91")
        XCTAssertEqual(pool?.seeds.first?.isrc, "US1")
        XCTAssertEqual(pool?.candidates.map(\.id), ["2"])
    }

    func testCancellationStopsExpansion() async {
        let search = StationCatalog(seeds: [artist], variety: .narrow, saved: [], lists: SongLists()) { request in
            XCTAssertEqual(request, .library)
            throw CancellationError()
        }
        do {
            _ = try await search.next()
            XCTFail("Cancelled catalog search returned results")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testRateLimitKeepsPartialResultsAndStopsRequests() async throws {
        let search = StationCatalog(seeds: [artist], variety: .balanced, saved: [], lists: SongLists()) { request in
            switch request {
            case .library: return .init()
            case .artist("20"):
                return .init(songs: [StationTrack(id: "9", title: "Available", artist: "Quartet")],
                             artists: [.init(id: "20", name: "Quartet", similar: ["21", "22", "23"])])
            case .artist("21"), .artist("22"): throw StationCatalog.RateLimited()
            default: XCTFail("Continued fetching after a rate limit"); return .init()
            }
        }
        let first = try await search.next()
        XCTAssertEqual(first?.candidates.map(\.id), ["9"])
        do {
            _ = try await search.next()
            XCTFail("Expected the rate limit to be reported")
        } catch {
            XCTAssertTrue(error is StationCatalog.RateLimited)
        }
    }
}
