import Foundation

public enum PlaylistOrder: String, CaseIterable, Codable, Sendable {
    case original, reverse, newest, oldest, shuffle

    public var title: String {
        switch self {
        case .original: return "Original order"
        case .reverse: return "Reverse order"
        case .newest: return "Date added, newest first"
        case .oldest: return "Date added, oldest first"
        case .shuffle: return "Shuffle"
        }
    }

    public func indices(dates: [Date?]) throws -> [Int] {
        let positions = Array(dates.indices)
        switch self {
        case .original: return positions
        case .reverse: return positions.reversed()
        case .shuffle: return positions.shuffled()
        case .newest, .oldest:
            guard dates.contains(where: { $0 != nil }) else { throw ProbeError("Apple Music supplied no added dates for this playlist.") }
            return positions.sorted { lhs, rhs in
                switch (dates[lhs], dates[rhs]) {
                case let (a?, b?) where a != b: return self == .newest ? a > b : a < b
                case (_?, nil): return true
                case (nil, _?): return false
                default: return lhs < rhs
                }
            }
        }
    }
}

extension DirectoryItem {
    /// Read the provider ID already carried by a Sonos container. Never use a share URL as a transport URI.
    public var applePlaylistID: String? {
        let parts = URLComponents(string: uri)
        guard parts?.scheme == "x-rincon-cpcontainer", let path = parts?.path else { return nil }
        for prefix in ["1006206clibraryplaylist:", "1006206cplaylist:"] where path.hasPrefix(prefix) {
            let id = String(path.dropFirst(prefix.count))
            if id.hasPrefix("p.") || id.hasPrefix("pl.") || id.hasPrefix("pl-") { return id }
        }
        return nil
    }

    public var appleSongID: String? {
        guard let url = URLComponents(string: uri), ["x-sonos-http", "x-sonosapi-hls-static"].contains(url.scheme ?? "") else { return nil }
        let stem = url.path.components(separatedBy: ":")
        guard stem.count == 2, ["song", "librarytrack"].contains(stem[0]) else { return nil }
        let id = stem[1].hasSuffix(".mp4") ? String(stem[1].dropLast(4)) : stem[1]
        return id.isEmpty ? nil : id
    }
}

/// A custom order is pinned to the preview's track identities, including duplicate occurrences.
public enum NativePlaylistOrder: Sendable {
    case original, reverse, shuffle
    case matchedEntries(identifiers: [Set<String>], positions: [Int])

    func apply(to items: [DirectoryItem]) throws -> [DirectoryItem] {
        switch self {
        case .original: return items
        case .reverse: return items.reversed()
        case .shuffle: return items.shuffled()
        case let .matchedEntries(identifiers, positions):
            guard identifiers.count == items.count, positions.sorted() == Array(items.indices) else {
                throw ProbeError("The Apple Music and Sonos editions have different track counts.")
            }
            guard let matches = matchEntries(identifiers, items: items, eligible: { _ in true }) else {
                throw ProbeError("The expanded tracks differ from the Apple Music preview.")
            }
            return positions.map { items[matches[$0]] }
        }
    }
}

/// Match one observed resource per playlist occurrence. Duplicate songs consume distinct slots.
private func matchEntries(_ entries: [Set<String>], items: [DirectoryItem], eligible: (DirectoryItem) -> Bool) -> [Int]? {
    var slots: [String: [Int]] = [:]
    for index in items.indices.reversed() where eligible(items[index]) {
        if let id = items[index].appleSongID { slots[id, default: []].append(index) }
    }
    var matched: [Int] = []
    for ids in entries {
        let candidates = ids.compactMap { id in slots[id]?.last.map { (id, $0) } }
        guard let (id, slot) = candidates.min(by: { $0.1 < $1.1 }) else { return nil }
        slots[id]?.removeLast()
        matched.append(slot)
    }
    return matched
}

extension QueueSnapshot {
    public func observedSlots(for entries: [Set<String>]) -> [Int]? {
        guard !entries.isEmpty, queueEditUnavailable == nil else { return nil }
        return matchEntries(entries, items: listing.items) {
            $0.kind.hasPrefix("object.item.audioItem.musicTrack") && $0.serviceID.map(appleIDs.contains) == true
        }
    }
}
