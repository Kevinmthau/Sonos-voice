import Foundation

/// An Apple Music station identifier, such as the `ra.` station MusicKit returns for a song or artist.
public struct AppleStationID: Equatable, Sendable {
    public let value: String

    public init?(_ raw: String) {
        guard raw.hasPrefix("ra."), raw.count > 3,
              raw.utf8.allSatisfy({ byte in
                  (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || [45, 46, 95].contains(byte)
              }) else { return nil }
        value = raw
    }

    var objectID: String { "100c706cradio%3a" + value }
}

extension TransportState {
    /// The Apple Music song ID of the playing track, when Sonos streams it from Apple Music.
    public var appleSongID: String? { DirectoryItem.appleSongID(uri: trackURI) }
}

extension Speaker {
    /// Replaces what the group plays with an Apple Music station. The queue is left as it was,
    /// so choosing a track in the queue returns the room to it.
    public func playAppleStation(_ station: AppleStationID, title: String, group: RoomGroup) async throws {
        _ = try await currentGroup(group)
        try await requireActions(["SetAVTransportURI", "Play"], for: "AVTransport")
        let resource = try await stationResource(station, title: title)
        _ = try await av("SetAVTransportURI", [("CurrentURI", resource.uri), ("CurrentURIMetaData", resource.metadata)])
        _ = try await av("Play", [("Speed", "1")])
    }

    func stationResource(_ station: AppleStationID, title: String) async throws -> PlaylistResource {
        async let ids = appleServiceIDs()
        async let saved = directory("FV:2").items
        async let live = transport()
        let appleIDs = try await ids
        guard appleIDs.count == 1, let sid = appleIDs.first, let service = UInt16(sid) else {
            throw ProbeError("Apple Music is unavailable in this Sonos household. Check the linked service in Sonos.")
        }
        let favorites = try await saved
        let current = try? await live
        let playing = current.flatMap { AppleAccount.serial(in: $0.trackURI, serviceID: sid) ?? AppleAccount.serial(in: $0.source, serviceID: sid) }
        let account = try await appleAccount(serviceID: sid, favorites: favorites, playingSerial: playing)
        let descriptor = account?.descriptor ?? AppleAccount.genericDescriptor(service: service)
        // Reuse the flags Sonos saved with a station favorite from this service.
        let flags = favorites.first { $0.uri.hasPrefix("x-sonosapi-radio:radio") && AppleAccount.serial(in: $0.uri, serviceID: sid) != nil }
            .flatMap { URLComponents(string: $0.uri)?.queryItems?.first { $0.name == "flags" }?.value } ?? "8300"
        let metadata = """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/" xmlns:r="urn:schemas-rinconnetworks-com:metadata-1-0/"><item id="\(station.objectID)" parentID="-1" restricted="true"><dc:title>\(Element.escaped(title))</dc:title><upnp:class>object.item.audioItem.audioBroadcast</upnp:class><desc id="cdudn" nameSpace="urn:schemas-rinconnetworks-com:metadata-1-0/">\(Element.escaped(descriptor))</desc></item></DIDL-Lite>
        """
        var query = "sid=\(sid)&flags=\(flags)"
        if let sn = account?.serial ?? playing { query += "&sn=\(sn)" }
        return PlaylistResource(uri: "x-sonosapi-radio:radio%3a\(station.value)?\(query)", metadata: metadata, serviceID: sid)
    }
}

/// The Apple Music account Sonos addresses content with: its `sn` serial and its `desc` token.
struct AppleAccount: Hashable {
    let descriptor: String
    let serial: String

    static func serial(in uri: String, serviceID: String) -> String? {
        guard let query = URLComponents(string: uri)?.queryItems, query.first(where: { $0.name == "sid" })?.value == serviceID else { return nil }
        return query.first { $0.name == "sn" }?.value
    }

    static func genericDescriptor(service: UInt16) -> String {
        let type = Int(service) * 256 + 7
        return "SA_RINCON\(type)_X_#Svc\(type)-0-Token"
    }

    /// The accounts named by saved favorites. Favorites saved before an account was relinked keep the old
    /// serial and token, so this can list accounts the household no longer has.
    static func saved(in favorites: [DirectoryItem], serviceID: String) -> Set<AppleAccount> {
        Set(favorites.compactMap { item in
            guard let sn = serial(in: item.uri, serviceID: serviceID), let metadata = item.resourceMetadata,
                  let desc = try? Element.parse(metadata).descendants("desc").first?.text, !desc.isEmpty else { return nil }
            return AppleAccount(descriptor: desc, serial: sn)
        })
    }
}

extension Speaker {
    /// The serials of the accounts the household links for a service now, from the player's local control API,
    /// which reports each favorite under its current account. Nil when the API is unavailable or names none.
    func linkedAccountSerials(serviceID: String) async -> Set<String>? {
        guard reachesControlAPI, let host = location.host, !host.isEmpty,
              let info = try? await LocalControlAPI.get("players/local/info", host: host, playerID: id),
              let object = try? JSONSerialization.jsonObject(with: info) as? [String: Any], object["playerId"] as? String == id,
              let household = object["householdId"] as? String,
              let encoded = household.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])),
              let data = try? await LocalControlAPI.get("households/\(encoded)/favorites", host: host, playerID: id) else { return nil }
        let serials = Self.accountSerials(favorites: data, serviceID: serviceID)
        return serials.isEmpty ? nil : serials
    }

    static func accountSerials(favorites data: Data, serviceID: String) -> Set<String> {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["items"] as? [[String: Any]] else { return [] }
        return Set(items.compactMap { item in
            guard let resource = (item["resource"] as? [String: Any])?["id"] as? [String: Any],
                  resource["serviceId"] as? String == serviceID, let account = resource["accountId"] as? String,
                  account.hasPrefix("sn_"), account.count > 3 else { return nil }
            return String(account.dropFirst(3))
        })
    }

    /// Chooses the Apple Music account to address content with. Nil means Sonos should use its default account.
    func appleAccount(serviceID: String, favorites: [DirectoryItem], playingSerial: String?) async throws -> AppleAccount? {
        let saved = AppleAccount.saved(in: favorites, serviceID: serviceID)
        if let linked = await linkedAccountSerials(serviceID: serviceID), linked.count == 1, let serial = linked.first {
            let current = saved.filter { $0.serial == serial }
            if current.count == 1 { return current.first }
            if let service = UInt16(serviceID) {
                return AppleAccount(descriptor: AppleAccount.genericDescriptor(service: service), serial: serial)
            }
        }
        // Without the control API, prefer the account the room is already streaming with.
        if let playingSerial {
            let current = saved.filter { $0.serial == playingSerial }
            if current.count == 1 { return current.first }
        }
        if saved.count <= 1 { return saved.first }
        throw ProbeError("Several Apple Music accounts are linked. Play a song from the account you want in this room, then try again.")
    }
}
