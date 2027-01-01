import Foundation

/// What is searched for while the search is open. Results come while the listener types, so what they are for can also be
/// half a word. Which texts were searches shows only in what is typed next, so they are remembered once the search is over.
struct TypedSearches {
    /// The searches that found something, oldest first.
    private var found: [String] = []
    /// The text in the field.
    private var typed = ""
    /// The text whose results are listed, if there are any.
    private var listed: String?

    /// The text in the field has changed, but is not empty.
    mutating func type(_ text: String) {
        // A single letter in place of a longer text is typed over it, even if the text began with that letter.
        let isTypedOver = text.count == 1 && typed.count > 2
        // Until something else is typed, what is left of a search can still be on its way to being deleted.
        if let last = found.last, isTypedOver || !Self.begins(last, with: text) { settle() }
        typed = text
        // Typing on shows that it was only the beginning.
        if let last = found.last, last != text, Self.begins(text, with: last) { found.removeLast() }
        // Only the search right before can be the one that is corrected.
        if let last = found.last, last != text, !Self.begins(last, with: text), Self.isTypo(last, for: text) { found.removeLast() }
        note()
    }

    /// The results for a text are listed, or there are none.
    mutating func list(_ text: String, isEmpty: Bool) {
        // The results can be cleared before `end()` is called, which still has to know what they were for.
        guard !text.isEmpty else { return }
        listed = isEmpty ? nil : text
        note()
    }

    /// The field is empty or the search has closed. Returns what to remember, oldest first.
    mutating func end() -> [String] {
        // A text deleted letter by letter is down to one. Any longer text was still there when the field was cleared or the
        // search closed, which also happens when something plays.
        if typed.count > 1 { settle() }
        defer { self = TypedSearches() }
        return found
    }

    /// Adds the text in the field once its results are there. What is left of a longer search while it is deleted is no search.
    private mutating func note() {
        guard !typed.isEmpty, listed == typed else { return }
        if let last = found.last, Self.begins(last, with: typed) { return }
        found.append(typed)
    }

    /// Adds what is left of a longer search after all, as its results are there and it was not deleted any further. It takes
    /// the place of the longer one if only a letter too many at the end was deleted.
    private mutating func settle() {
        guard listed == typed, let last = found.last, last != typed, Self.begins(last, with: typed) else { return }
        if last.count == typed.count + 1 { found.removeLast() }
        found.append(typed)
    }

    private static func begins(_ text: String, with beginning: String) -> Bool {
        text.lowercased().hasPrefix(beginning.lowercased())
    }

    /// Whether the texts differ by one letter that is missing, added or changed, or by two neighbours that are swapped. Names of
    /// up to four letters can be that close, and so can the numbers of albums and symphonies.
    private static func isTypo(_ text: String, for other: String) -> Bool {
        var text = Substring(text.lowercased()), other = Substring(other.lowercased())
        guard min(text.count, other.count) > 4, text.filter(\.isNumber) == other.filter(\.isNumber) else { return false }
        // What is left between the beginning and the end that they share.
        while let letter = text.first, letter == other.first { text.removeFirst(); other.removeFirst() }
        while let letter = text.last, letter == other.last { text.removeLast(); other.removeLast() }
        return max(text.count, other.count) <= 1 || text.count == 2 && String(text.reversed()) == other
    }
}
