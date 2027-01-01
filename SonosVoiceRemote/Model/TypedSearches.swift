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
        // Text typed over other text begins a new search, and the one before stays as it was left.
        if !Self.begins(typed, with: text), !Self.begins(text, with: typed) { settle() }
        typed = text
        if let last = found.last, last != text, Self.begins(text, with: last) {
            // Typing on shows that it was only the beginning.
            found.removeLast()
        } else {
            found.removeAll { $0 != text && !Self.begins($0, with: text) && Self.isTypo($0, for: text) }
        }
        note()
    }

    /// The results for a text are listed, or there are none.
    mutating func list(_ text: String, isEmpty: Bool) {
        // The results can be cleared before `end()` is called, which still has to know what they were for.
        guard !text.isEmpty else { return }
        listed = isEmpty ? nil : text
        note()
    }

    /// Something was chosen from the results, so their text is a search even if it is what was left of a longer one.
    mutating func choose() {
        settle()
        if listed == typed, found.last != typed { found.append(typed) }
    }

    /// The field is empty or the search has closed. Returns what to remember, oldest first.
    mutating func end() -> [String] {
        settle()
        defer { self = TypedSearches() }
        return found
    }

    /// Adds the text in the field once its results are there. What is left of a longer search while it is deleted is no search.
    private mutating func note() {
        guard !typed.isEmpty, listed == typed else { return }
        if let last = found.last, Self.begins(last, with: typed) { return }
        found.append(typed)
    }

    /// Takes the text in the field for the search it corrects, when a letter too many at the end was deleted.
    private mutating func settle() {
        guard listed == typed, let last = found.last, last != typed, Self.begins(last, with: typed), last.count == typed.count + 1 else { return }
        found[found.count - 1] = typed
    }

    private static func begins(_ text: String, with beginning: String) -> Bool {
        text.lowercased().hasPrefix(beginning.lowercased())
    }

    /// Whether the texts differ by one letter that is missing, added, changed or out of place. Names of up to four letters can
    /// be that close, and so can the numbers of albums and symphonies.
    private static func isTypo(_ text: String, for other: String) -> Bool {
        let text = text.lowercased(), other = other.lowercased()
        guard min(text.count, other.count) > 4, text.filter(\.isNumber) == other.filter(\.isNumber) else { return false }
        let changes = other.difference(from: text)
        return changes.insertions.count <= 1 && changes.removals.count <= 1
    }
}
