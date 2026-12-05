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
    var free = slots
    var owner = [Int?](repeating: nil, count: items.count)
    var matched = [Int](repeating: -1, count: entries.count)

    for occurrence in entries.indices {
        // First take the earliest free slot. If an earlier occurrence took the only
        // compatible one, follow its alternative identifiers to find a free slot.
        var work = [occurrence]
        var displacedBy: [Int: Int] = [:]
        var visitedIDs = Set<String>()
        var next = 0
        while next < work.count {
            let entry = work[next]
            next += 1
            let candidates = entries[entry].compactMap { id in free[id]?.last.map { (id, $0) } }
            if let (id, slot) = candidates.min(by: { $0.1 < $1.1 }) {
                free[id]?.removeLast()
                var current = entry
                var destination = slot
                while true {
                    let previous = matched[current]
                    owner[destination] = current
                    matched[current] = destination
                    guard let requester = displacedBy[current] else { break }
                    current = requester
                    destination = previous
                }
                break
            }
            for id in entries[entry].sorted() where visitedIDs.insert(id).inserted {
                for slot in (slots[id] ?? []).reversed() {
                    if let occupant = owner[slot], displacedBy[occupant] == nil {
                        displacedBy[occupant] = entry
                        work.append(occupant)
                    }
                }
            }
        }
        guard matched[occurrence] >= 0 else { return nil }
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

/// A MusicKit library identifier or a catalog identifier carried by an Apple Music playlist link.
public struct ApplePlaylistID: Equatable, Sendable {
    public let value: String

    public init?(_ raw: String) {
        let prefixes = ["pl.", "pl-", "p."]
        guard let prefix = prefixes.first(where: raw.hasPrefix), raw.count > prefix.count,
              raw.utf8.allSatisfy({ byte in
                  (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || [45, 46, 95].contains(byte)
              }) else { return nil }
        value = raw
    }

    var objectID: String {
        "1006206c" + (value.hasPrefix("p.") ? "libraryplaylist" : "playlist") + "%3a" + value
    }
}

struct PlaylistResource {
    let uri: String
    let metadata: String
    let serviceID: String
}

extension Speaker {
    func resource(for playlist: ApplePlaylistID, title: String, appleIDs: Set<String>) async throws -> PlaylistResource {
        guard appleIDs.count == 1, let sid = appleIDs.first, let service = UInt16(sid) else {
            throw ProbeError("Apple Music is unavailable in this Sonos household. Check the linked service in Sonos.")
        }
        // Reuse the speaker's account descriptor when it advertises a unique linked account.
        let favorites = try await applePlaylistFavorites()
        let exact = favorites.filter { $0.applePlaylistID == playlist.value }
        if exact.count == 1, let match = exact.first, let metadata = match.resourceMetadata {
            return PlaylistResource(uri: match.uri, metadata: metadata, serviceID: sid)
        }
        struct Account: Hashable {
            let descriptor: String
            let serial: String?
        }
        let contexts = Set(favorites.compactMap { item -> Account? in
            guard item.serviceID == sid, let metadata = item.resourceMetadata,
                  let desc = try? Element.parse(metadata).descendants("desc").first?.text, !desc.isEmpty else { return nil }
            let serial = URLComponents(string: item.uri)?.queryItems?.first { $0.name == "sn" }?.value
            return Account(descriptor: desc, serial: serial)
        })
        guard contexts.count <= 1 else {
            throw ProbeError("Several Apple Music accounts are linked. Save this playlist to Sonos Favorites with the account you want.")
        }
        let serviceType = Int(service) * 256 + 7
        let descriptor = contexts.first?.descriptor ?? "SA_RINCON\(serviceType)_X_#Svc\(serviceType)-0-Token"
        let metadata = """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/"><item id="\(playlist.objectID)" parentID="-1" restricted="true"><dc:title>\(Element.escaped(title))</dc:title><upnp:class>object.container.playlistContainer</upnp:class><desc id="cdudn" nameSpace="urn:schemas-rinconnetworks-com:metadata-1-0/">\(Element.escaped(descriptor))</desc></item></DIDL-Lite>
        """
        var uri = URLComponents()
        uri.scheme = "x-rincon-cpcontainer"
        uri.percentEncodedPath = playlist.objectID
        if let serial = contexts.first?.serial {
            // Preserve the account selector and playlist flags advertised by this household.
            let flags = favorites.compactMap { URLComponents(string: $0.uri)?.queryItems?.first { $0.name == "flags" } }.first
            uri.queryItems = [URLQueryItem(name: "sid", value: sid), flags, URLQueryItem(name: "sn", value: serial)].compactMap { $0 }
        }
        guard let reference = uri.string else { throw ProbeError("The speaker playlist reference is invalid.") }
        return PlaylistResource(uri: reference, metadata: metadata, serviceID: sid)
    }
}
