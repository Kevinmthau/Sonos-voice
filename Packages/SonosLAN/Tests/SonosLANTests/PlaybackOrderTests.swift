import XCTest
@testable import SonosLAN

final class PlaybackOrderTests: XCTestCase {
    func testDateOrdersKeepTiesStableAndUndatedItemsLast() throws {
        let old = Date(timeIntervalSince1970: 10)
        let new = Date(timeIntervalSince1970: 20)
        let dates = [new, nil, old, new]
        XCTAssertEqual(try PlaylistOrder.newest.indices(dates: dates), [0, 3, 2, 1])
        XCTAssertEqual(try PlaylistOrder.oldest.indices(dates: dates), [2, 0, 3, 1])
        XCTAssertEqual(try PlaylistOrder.reverse.indices(dates: dates), [3, 2, 1, 0])
        XCTAssertEqual(try PlaylistOrder.shuffle.indices(dates: dates).sorted(), [0, 1, 2, 3])
        XCTAssertThrowsError(try PlaylistOrder.newest.indices(dates: [nil, nil]))
    }

    func testExactSonosPlaylistIDsAndTrackOccurrenceMapping() throws {
        func item(_ uri: String) throws -> DirectoryItem {
            try DirectoryItem(Element.parse("<item><res>\(Element.escaped(uri))</res></item>"))
        }
        let favorite = try item("x-rincon-cpcontainer:1006206clibraryplaylist%3ap.demo?sid=204&sn=9")
        XCTAssertEqual(favorite.applePlaylistID, "p.demo")
        XCTAssertNil(try item("https://music.apple.com/us/playlist/title/pl.demo").applePlaylistID)
        let a = try item("x-sonos-http:song%3a11.mp4?sid=204&sn=9")
        let b = try item("x-sonos-http:librarytrack%3ai.ABC.mp4?sid=204&sn=9")
        let sorted = try NativePlaylistOrder.matchedEntries(identifiers: [["11"], ["i.ABC"], ["11"]], positions: [2, 0, 1]).apply(to: [a, b, a])
        XCTAssertEqual(sorted, [a, a, b])
        XCTAssertThrowsError(try NativePlaylistOrder.matchedEntries(identifiers: [["12"], ["i.ABC"]], positions: [1, 0]).apply(to: [a, b]))
    }
}

extension PlaybackOrderTests {
    func testAliasedEntryLeavesAUniqueCatalogSlotForTheNextOccurrence() async throws {
        let fixture = SpeakerFixture()
        fixture.titles = ["42", "i.personal"]
        let player = try await fixture.connect()
        let snapshot = try await player.snapshot(fixture.group)
        XCTAssertEqual(snapshot.observedSlots(for: [["42", "i.personal"], ["42"]]), [1, 0])
        XCTAssertNil(snapshot.observedSlots(for: [["42", "i.personal"], ["42"], ["42"]]))
    }
}
