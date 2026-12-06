import CryptoKit
import Foundation

public struct DirectoryItem: Codable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let artist: String
    public let album: String
    public let artwork: String?
    public let uri: String
    public let kind: String
    public let resourceMetadata: String?
    /// Includes all resources, attributes and vendor fields except the outer positional slot ID.
    public let identity: String

    public var serviceID: String? {
        URLComponents(string: uri)?.queryItems?.first(where: { $0.name == "sid" })?.value
    }

    init(_ item: Element) throws {
        id = item.attributes["id"] ?? ""
        title = item.child("title")?.text ?? ""
        artist = item.child("creator")?.text ?? ""
        album = item.child("album")?.text ?? ""
        artwork = item.child("albumArtURI")?.text
        uri = item.child("res")?.text ?? ""
        kind = item.child("class")?.text ?? ""
        resourceMetadata = item.child("resMD")?.text
        var hash = SHA256()
        func append(_ field: String) {
            hash.update(data: Data("\(field.utf8.count):\(field)".utf8))
        }
        func visit(_ node: Element) {
            append(node.name)
            let keys = node.attributes.keys.filter { !(node === item && $0 == "id") }.sorted()
            append(String(keys.count))
            for key in keys { append(key); append(node.attributes[key]!) }
            append(node.text)
            append(String(node.children.count))
            node.children.forEach(visit)
        }
        visit(item)
        identity = hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public struct DirectoryListing: Codable, Sendable {
    public let updateID: Int
    public let items: [DirectoryItem]
    /// Exact Result strings after decoding the outer SOAP envelope. Namespace declarations travel with each page.
    public let didlPages: [String]
    var identities: [String] { items.map(\.identity) }
}

public struct TransportState: Codable, Sendable {
    public let state: String
    public let source: String
    public let sourceMetadata: String
    public let track: Int
    public let trackURI: String
    public let trackMetadata: String
    public let duration: String
    public let elapsed: String
    public let playMode: String

    var hasTimedSource: Bool {
        let liveInputs = ["x-sonosapi-radio:", "x-sonos-htastream:", "x-rincon-stream:", "x-sonosapi-stream:"]
        guard !source.isEmpty, !liveInputs.contains(where: source.hasPrefix),
              (Self.seconds(duration) ?? 0) > 0, Self.seconds(elapsed) != nil else { return false }
        return ![sourceMetadata, trackMetadata].contains { metadata in
            (try? Element.parse(metadata).descendants("class").contains {
                $0.text.hasPrefix("object.item.audioItem.audioBroadcast")
            }) == true
        }
    }

    public static func seconds(_ clock: String) -> Int? {
        let parts = clock.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, let h = Int(parts[0]), (0...99999).contains(h),
              let m = Int(parts[1]), (0..<60).contains(m), let s = Int(parts[2]), (0..<60).contains(s) else { return nil }
        return h * 3600 + m * 60 + s
    }
}

public struct QueueSnapshot: Codable, Sendable {
    public let captured: Date
    public let group: RoomGroup
    public private(set) var transport: TransportState
    public let listing: DirectoryListing
    public let appleIDs: Set<String>
    // Older snapshots predate the per-source transport capability check.
    public internal(set) var sourceCanSeek: Bool?

    public var appleTracks: Int {
        listing.items.filter { item in
            item.kind.hasPrefix("object.item.audioItem.musicTrack") && !item.uri.isEmpty &&
                item.serviceID.map(appleIDs.contains) == true
        }.count
    }

    public var hasSelectedQueue: Bool { transport.source == "x-rincon-queue:\(group.coordinator.id)#0" }

    /// Refresh the playhead without browsing the queue again when its source and revision still match.
    public func updatingTransport(_ live: TransportState, queueRevision: Int) -> Self? {
        guard transport.source == live.source, listing.updateID == queueRevision else { return nil }
        var updated = self
        updated.transport = live
        return updated
    }

    public var reverseUnavailable: String? {
        if let reason = queueEditUnavailable { return reason }
        guard listing.items.count >= 2 else { return "Reversing requires at least two queued tracks." }
        guard appleTracks == listing.items.count else { return "Some entries lack a native Apple Music track reference." }
        return nil
    }

    var unpositionedQueue: Bool {
        ["STOPPED", "NO_MEDIA_PRESENT"].contains(transport.state) && (listing.items.isEmpty || transport.track == 0)
    }

    public var playlistTrialUnavailable: String? {
        guard listing.items.isEmpty || listing.updateID != 0 else { return "The speaker supplied no usable queue revision." }
        if !hasSelectedQueue, transport.hasTimedSource, sourceCanSeek == nil {
            return "Sonos could not confirm whether this input can restore its playback position. Try again or choose a different room."
        }
        if unpositionedQueue { return nil }
        if !hasSelectedQueue, !transport.source.isEmpty, ["PLAYING", "PAUSED_PLAYBACK", "STOPPED"].contains(transport.state) { return nil }
        return queueEditUnavailable
    }

    public var queueEditUnavailable: String? {
        guard hasSelectedQueue else { return "Select a room with its speaker queue active to run a restorable trial." }
        guard !listing.items.isEmpty else { return "Select a room with a queued track and restorable playback position." }
        guard listing.updateID != 0 else { return "The speaker supplied no usable queue revision for a guarded edit." }
        guard ["PLAYING", "PAUSED_PLAYBACK", "STOPPED"].contains(transport.state),
              (1...listing.items.count).contains(transport.track), TransportState.seconds(transport.elapsed) != nil else {
            return "The original transport position cannot be captured for restoration."
        }
        return nil
    }
}

extension Speaker {
    func directoryPage(_ objectID: String, offset: Int, count: Int) async throws -> (items: [DirectoryItem], total: Int, revision: Int, xml: String) {
        let response = try await soap("ContentDirectory", "Browse", [
            ("ObjectID", objectID), ("BrowseFlag", "BrowseDirectChildren"), ("Filter", "*"),
            ("StartingIndex", String(offset)), ("RequestedCount", String(count)), ("SortCriteria", "")
        ])
        let returned = try response.number("NumberReturned")
        let total = try response.number("TotalMatches")
        let revision = try response.number("UpdateID")
        let xml = try response.value("Result")
        let root = xml.isEmpty && returned == 0 ? nil : try Element.parse(xml)
        let children = root?.children ?? []
        guard root == nil || root?.localName == "DIDL-Lite", children.count == returned,
              children.allSatisfy({ $0.localName == "item" || $0.localName == "container" }),
              returned <= count, offset + returned <= total, returned > 0 || offset == total else {
            throw ProbeError("The speaker returned an incomplete directory page.")
        }
        return (try children.map(DirectoryItem.init), total, revision, xml)
    }

    public func directory(_ objectID: String, pageSize: Int = 100) async throws -> DirectoryListing {
        guard (1...1000).contains(pageSize) else { throw ProbeError("Page size must be between 1 and 1000.") }
        var items: [DirectoryItem] = []
        var pages: [String] = []
        var total: Int?
        var version: Int?
        repeat {
            let page = try await directoryPage(objectID, offset: items.count, count: pageSize)
            guard total.map({ $0 == page.total }) ?? true, version.map({ $0 == page.revision }) ?? true else {
                throw ProbeError("The listing changed during pagination. Inspect it again.")
            }
            pages.append(page.xml)
            items += page.items
            total = page.total
            version = page.revision
        } while items.count < (total ?? 0)
        return DirectoryListing(updateID: version ?? 0, items: items, didlPages: pages)
    }

    public func transport() async throws -> TransportState {
        async let media = av("GetMediaInfo")
        async let playback = av("GetTransportInfo")
        async let position = av("GetPositionInfo")
        async let settings = av("GetTransportSettings")
        let (m, p, t, s) = try await (media, playback, position, settings)
        return try TransportState(
            state: p.value("CurrentTransportState"), source: m.value("CurrentURI"),
            sourceMetadata: m.value("CurrentURIMetaData"), track: t.number("Track"),
            trackURI: t.value("TrackURI"), trackMetadata: t.value("TrackMetaData"),
            duration: t.value("TrackDuration"), elapsed: t.value("RelTime"), playMode: s.value("PlayMode")
        )
    }

    func currentGroup(_ expected: RoomGroup) async throws -> RoomGroup {
        guard id == expected.coordinator.id,
              let found = try await groups().first(where: { $0.coordinator.id == id }),
              found.hasSamePlayers(as: expected) else {
            throw ProbeError("The group or coordinator changed. Inspect the room again.")
        }
        return found
    }

    func currentSourceCanSeek() async throws -> Bool? {
        let actions: String
        do {
            actions = try await av("GetCurrentTransportActions").value("Actions")
        } catch let fault as SOAPFault where fault.code == "401" {
            // Invalid Action: this player cannot report source-specific transport capabilities.
            return nil
        }
        let tokens = actions.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return tokens.contains("x_dlna_seektime") || tokens.contains("seektime") || tokens.contains("seek")
    }

    public func snapshot(_ group: RoomGroup, pageSize: Int = 100) async throws -> QueueSnapshot {
        let validGroup = try await currentGroup(group)
        async let serviceIDs = appleServiceIDs()
        let listing = try await directory("Q:0", pageSize: pageSize)
        var saved = try await QueueSnapshot(captured: Date(), group: validGroup, transport: transport(),
                                            listing: listing, appleIDs: serviceIDs)
        if !saved.hasSelectedQueue, saved.transport.hasTimedSource {
            saved.sourceCanSeek = try? await currentSourceCanSeek()
        }
        return saved
    }

    public func applePlaylistFavorites() async throws -> [DirectoryItem] {
        async let ids = appleServiceIDs()
        let favorites = try await directory("FV:2").items
        let appleIDs = try await ids
        return favorites.filter { item in
            guard let sid = item.serviceID, appleIDs.contains(sid), item.uri.hasPrefix("x-rincon-cpcontainer:"),
                  let metadata = item.resourceMetadata, let didl = try? Element.parse(metadata) else { return false }
            let playlistClass = "object.container.playlistContainer"
            return didl.descendants("class").contains { $0.text == playlistClass || $0.text.hasPrefix(playlistClass + ".") }
        }
    }
}

extension Speaker {
    public func queueRevision() async throws -> Int {
        let result = try await soap("ContentDirectory", "Browse", [
            ("ObjectID", "Q:0"), ("BrowseFlag", "BrowseDirectChildren"), ("Filter", "*"),
            ("StartingIndex", "0"), ("RequestedCount", "1"), ("SortCriteria", "")
        ])
        return try result.number("UpdateID")
    }
}
