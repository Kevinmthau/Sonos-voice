import Foundation

/// One occurrence in the requested playback order. Identifiers may bridge personal and catalog editions.
public struct ApplePlaylistTrack: Codable, Sendable {
    public let identifiers: Set<String>
    public let title: String
    public let artist: String

    public init(identifiers: Set<String>, title: String, artist: String) {
        self.identifiers = identifiers
        self.title = title
        self.artist = artist
    }

    /// Whether the controller can ask Sonos for this song by itself: it has exactly one numeric catalog ID,
    /// or else exactly one valid library ID. Entries that fail this are left out of a song-by-song load.
    public var isAddressable: Bool { sonosKey != nil }

    /// The percent-encoded Sonos item key for this song, or nil when it is not addressable.
    var sonosKey: String? {
        let catalog = identifiers.filter { $0.first != "0" && !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }
        if catalog.count == 1, let id = catalog.first { return "song%3a" + id }
        let library = identifiers.filter {
            $0.hasPrefix("i.") && $0.count > 2 && $0.dropFirst(2).utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 95].contains($0)
            }
        }
        if library.count == 1, let id = library.first { return "librarytrack%3a" + id }
        return nil
    }
}

struct AppleTrackResource: Sendable, Equatable {
    let uri: String
    let metadata: String
    let identifiers: Set<String>
    let title: String

    func matches(_ item: DirectoryItem, serviceID: String) -> Bool {
        item.kind.hasPrefix("object.item.audioItem.musicTrack") && item.serviceID == serviceID &&
            item.appleSongID.map(identifiers.contains) == true
    }
}

/// The songs the speaker can be asked for, in playback order, and the titles of entries left out.
struct AppleTrackList {
    let resources: [AppleTrackResource]
    /// Entries with no unique catalog or library song ID, such as songs no longer on Apple Music.
    let unidentified: [String]
}

extension PlaylistResource {
    /// The provider account comes from the chosen native playlist. Resolve all entries before any queue edits.
    /// Returns nil when no entry can be addressed.
    func tracks(_ entries: [ApplePlaylistTrack]) -> AppleTrackList? {
        guard !entries.isEmpty, let context = URLComponents(string: uri),
              let descriptor = try? Element.parse(metadata).descendants("desc").first?.text,
              !descriptor.isEmpty else { return nil }
        let serial = context.queryItems?.first { $0.name == "sn" }
        var result: [AppleTrackResource] = []
        var unidentified: [String] = []
        result.reserveCapacity(entries.count)
        for entry in entries {
            guard let key = entry.sonosKey else {
                unidentified.append(entry.title)
                continue
            }
            var uri = URLComponents()
            uri.scheme = "x-sonos-http"
            uri.percentEncodedPath = key + ".mp4"
            uri.queryItems = [URLQueryItem(name: "sid", value: serviceID), URLQueryItem(name: "flags", value: "8232"), serial].compactMap { $0 }
            guard let reference = uri.string else {
                unidentified.append(entry.title)
                continue
            }
            let didl = """
            <DIDL-Lite xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/" xmlns:r="urn:schemas-rinconnetworks-com:metadata-1-0/" xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/"><item id="10032020\(key)" parentID="-1" restricted="true"><dc:title>\(Element.escaped(entry.title))</dc:title><upnp:class>object.item.audioItem.musicTrack</upnp:class><desc id="cdudn" nameSpace="urn:schemas-rinconnetworks-com:metadata-1-0/">\(Element.escaped(descriptor))</desc></item></DIDL-Lite>
            """
            result.append(AppleTrackResource(uri: reference, metadata: didl, identifiers: entry.identifiers, title: entry.title))
        }
        return result.isEmpty ? nil : AppleTrackList(resources: result, unidentified: unidentified)
    }
}
