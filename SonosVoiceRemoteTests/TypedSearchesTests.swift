import XCTest
@testable import SonosVoiceRemote

final class TypedSearchesTests: XCTestCase {
    private var searches = TypedSearches()

    /// Types letters after what is in the field, and waits for the results.
    private func search(_ text: String, after start: String = "", finds: Bool = true) {
        for end in start.count..<text.count { searches.type(String(text.prefix(end + 1))) }
        searches.list(text, isEmpty: !finds)
    }

    /// Deletes letter by letter until only the beginning is left, without waiting for results.
    private func delete(_ text: String, to beginning: String) {
        for end in (max(beginning.count, 1)..<text.count).reversed() { searches.type(String(text.prefix(end))) }
    }

    func testKeepsASearchOnceItsOwnResultsAreThere() {
        XCTAssertEqual(searches.end(), [])
        search("miles davis")
        XCTAssertEqual(searches.end(), ["miles davis"])
        XCTAssertEqual(searches.end(), [], "It is remembered once")

        search("qqqq", finds: false)
        XCTAssertEqual(searches.end(), [])
    }

    func testTypingOnDropsTheBeginning() {
        search("miles")
        search("miles davis", after: "miles")
        XCTAssertEqual(searches.end(), ["miles davis"])

        // Closed before the results for the whole text are there.
        search("miles")
        searches.type("miles davis")
        XCTAssertEqual(searches.end(), [])

        // Typed on and taken back, with the first results still listed.
        search("miles")
        searches.type("miles d")
        searches.type("miles")
        XCTAssertEqual(searches.end(), ["miles"])
    }

    func testKeepsASearchThatIsTypedOver() {
        search("Miles Davis")
        search("Jazz Chill")
        XCTAssertEqual(searches.end(), ["Miles Davis", "Jazz Chill"])

        // A pause in the middle of the second word, and no wait for its results.
        search("Miles Davis")
        search("Jaz")
        search("Jazz Chill", after: "Jaz")
        searches.type("K")
        XCTAssertEqual(searches.end(), ["Miles Davis", "Jazz Chill"])

        // Pasted, or chosen above the keyboard, in one change.
        search("Miles Davis")
        searches.type("Mingus")
        XCTAssertEqual(searches.end(), ["Miles Davis"])
    }

    func testDeletingLeavesTheWholeSearch() {
        search("Miles Davis")
        delete("Miles Davis", to: "Mil")
        searches.list("Mil", isEmpty: false)
        delete("Mil", to: "")
        XCTAssertEqual(searches.end(), ["Miles Davis"])

        // On to another search from there, and to the end.
        search("Miles Davis")
        delete("Miles Davis", to: "Mil")
        searches.list("Mil", isEmpty: false)
        delete("Mil", to: "Mi")
        search("Mingus", after: "Mi")
        delete("Mingus", to: "")
        XCTAssertEqual(searches.end(), ["Miles Davis", "Mingus"])

        // A pause after the first letter deleted, as when the key is held down.
        search("Miles Davis")
        searches.type("Miles Davi")
        searches.list("Miles Davi", isEmpty: false)
        delete("Miles Davi", to: "")
        XCTAssertEqual(searches.end(), ["Miles Davis"])

        // A pause on the last letter, with the results cleared before the search is over.
        search("U2")
        searches.type("U")
        searches.list("U", isEmpty: false)
        searches.list("", isEmpty: true)
        XCTAssertEqual(searches.end(), ["U2"])

        // A pause after the first letter deleted, and that letter typed again.
        search("Miles Davis")
        searches.type("Miles Davi")
        searches.list("Miles Davi", isEmpty: false)
        searches.type("Miles Davis")
        XCTAssertEqual(searches.end(), ["Miles Davis"])

        // Closed before the results for what is left are there.
        search("Miles Davis")
        searches.type("Miles Davi")
        XCTAssertEqual(searches.end(), ["Miles Davis"])

        // Typed in full again, and closed before its results are back.
        search("Miles Davis")
        delete("Miles Davis", to: "Mil")
        searches.list("Mil", isEmpty: false)
        for text in ["Miles", "Miles Davi", "Miles Davis"] { searches.type(text) }
        XCTAssertEqual(searches.end(), ["Miles Davis"])
    }

    func testKeepsTheTextWhoseResultsAreOnTheScreenAtTheEnd() {
        // More than one letter too many, so the text before can be a search as well.
        for (long, short) in [("Kind of Bluess", "Kind of Blue"), ("Miles Davis Live in Rome", "Miles Davis")] {
            search(long)
            delete(long, to: short)
            searches.list(short, isEmpty: false)
            XCTAssertEqual(searches.end(), [long, short])

            // Another search over it, also one with the same first letter.
            for next in ["Jazz Chill", "Keith Jarrett", "Mingus"] {
                search(long)
                delete(long, to: short)
                searches.list(short, isEmpty: false)
                search(next)
                XCTAssertEqual(searches.end(), [long, short, next])
            }
        }

        // Typed on, and taken back.
        search("Miles Davis")
        search("Miles Davis Li", after: "Miles Davis")
        delete("Miles Davis Li", to: "Miles Davis")
        searches.list("Miles Davis", isEmpty: false)
        XCTAssertEqual(searches.end(), ["Miles Davis Li", "Miles Davis"])

        // Typed over the longer name.
        search("Queens of the Stone Age")
        search("Queen")
        XCTAssertEqual(searches.end(), ["Queens of the Stone Age", "Queen"])

        // The results on the screen are for the text before.
        search("Miles Davis")
        delete("Miles Davis", to: "Mil")
        XCTAssertEqual(searches.end(), ["Miles Davis"])
    }

    func testACorrectedTypoIsNotASearch() {
        // In the middle, by deleting back to it with a pause, or at once.
        search("Mils Davis")
        delete("Mils Davis", to: "Mil")
        search("Mile", after: "Mil")
        search("Miles Davis", after: "Mile")
        XCTAssertEqual(searches.end(), ["Miles Davis"])

        for typo in ["Mils Davis", "Milles Davis", "Moles Davis", "Mlies Davis"] {
            search(typo)
            searches.type("Miles Davis")
            searches.list("Miles Davis", isEmpty: false)
            XCTAssertEqual(searches.end(), ["Miles Davis"], typo)
        }

        // At the end, by deleting one letter. That is also seen in short names and in numbers.
        for (typo, text) in [("Kind of Bluee", "Kind of Blue"), ("ABBAA", "ABBA"), ("U22", "U2")] {
            search(typo)
            searches.type(text)
            searches.list(text, isEmpty: false)
            XCTAssertEqual(searches.end(), [text])

            // The results are cleared before the search is over, as when the field is emptied.
            search(typo)
            searches.type(text)
            searches.list(text, isEmpty: false)
            searches.list("", isEmpty: true)
            XCTAssertEqual(searches.end(), [text])
        }

        // And then another search over it, also one with the same first letter.
        for next in ["Jazz Chill", "Keith Jarrett"] {
            search("Kind of Bluee")
            searches.type("Kind of Blue")
            searches.list("Kind of Blue", isEmpty: false)
            search(next)
            XCTAssertEqual(searches.end(), ["Kind of Blue", next])
        }

        // And then typed on.
        search("ABBAA")
        searches.type("ABBA")
        searches.list("ABBA", isEmpty: false)
        for text in ["ABBA G", "ABBA Go", "ABBA Gol"] { searches.type(text) }
        search("ABBA Gold", after: "ABBA Gol")
        XCTAssertEqual(searches.end(), ["ABBA Gold"])

        // Finished in one change after a pause, as with a word chosen above the keyboard.
        search("Mils Davis")
        delete("Mils Davis", to: "Mil")
        search("Miles Dav", after: "Mil")
        searches.type("Miles Davis")
        searches.list("Miles Davis", isEmpty: false)
        XCTAssertEqual(searches.end(), ["Miles Davis"])
    }

    func testCloseNamesAndNumbersAreSearchesOfTheirOwn() {
        for (first, second) in [("Toto", "Tito"), ("Symphony 5", "Symphony 7"), ("Abbey Road", "Abba Gold")] {
            search(first)
            search(second)
            XCTAssertEqual(searches.end(), [first, second])
        }

        // The same letters but for one that is somewhere else.
        for (first, second) in [("Heart", "Earth"), ("Stone", "Tones"), ("Train", "Rains")] {
            search(first)
            search(second)
            XCTAssertEqual(searches.end(), [first, second])
        }

        // With another search between them, the second corrects nothing.
        for text in ["Kesha", "Miles Davis", "keshi"] { search(text) }
        XCTAssertEqual(searches.end(), ["Kesha", "Miles Davis", "keshi"])
    }
}
