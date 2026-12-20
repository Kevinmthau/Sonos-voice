import Foundation

/// An Apple Music playlist identifier: a personal library ID (`p.`) or a catalog or shared ID (`pl.`).
public struct ApplePlaylistID: Equatable, Sendable {
    public let value: String

    public init?(_ raw: String) {
        let prefixes = ["pl.", "pl-", "p."]
        guard let prefix = prefixes.first(where: raw.hasPrefix), raw.count > prefix.count, raw.utf8.allSatisfy(Self.allowed) else { return nil }
        value = raw
    }

    static func allowed(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || [45, 46, 95].contains(byte)
    }

    var objectID: String {
        "1006206c" + (value.hasPrefix("p.") ? "libraryplaylist" : "playlist") + "%3a" + value
    }
}

/// An Apple Music album identifier: a catalog ID, such as `268443092`, or a personal library ID (`l.`).
public struct AppleAlbumID: Equatable, Sendable {
    public let value: String

    public init?(_ raw: String) {
        let isCatalog = !raw.isEmpty && raw.first != "0" && raw.utf8.allSatisfy { (48...57).contains($0) }
        let isLibrary = raw.hasPrefix("l.") && raw.count > 2 && raw.utf8.allSatisfy(ApplePlaylistID.allowed)
        guard isCatalog || isLibrary else { return nil }
        value = raw
    }

    var objectID: String { "1004206c" + (value.hasPrefix("l.") ? "libraryalbum" : "album") + "%3a" + value }
}

/// What Sonos adds to the queue in one request, and finds the songs of by itself.
enum AppleCollectionID: Equatable, Sendable {
    case playlist(ApplePlaylistID), album(AppleAlbumID)

    var objectID: String {
        switch self {
        case .playlist(let id): id.objectID
        case .album(let id): id.objectID
        }
    }

    var upnpClass: String {
        switch self {
        case .playlist: "object.container.playlistContainer"
        case .album: "object.container.album.musicAlbum"
        }
    }
}

/// An Apple Music station identifier, such as `ra.978194965`.
public struct AppleStationID: Equatable, Sendable {
    public let value: String

    public init?(_ raw: String) {
        guard raw.hasPrefix("ra."), raw.count > 3, raw.utf8.allSatisfy(ApplePlaylistID.allowed) else { return nil }
        value = raw
    }

    var objectID: String { "100c706cradio%3a" + value }
}

/// An Apple Music song as Sonos names it in the address of what is playing.
public enum AppleSongReference: Hashable, Sendable {
    /// A catalog song, such as `1440950520`.
    case catalog(String)
    /// A song in the cloud library of the Apple Account linked to Sonos, such as `i.V7BazdZFVoN4MR`.
    case library(String)

    /// Reads a track address such as `x-sonosprog-http:song%3a1440950520.mp4?sid=204&flags=8232&sn=18`, or
    /// `x-sonosapi-hls-static:song%3a1440950520?sid=204&flags=8232&sn=1`, as Sonos lists most songs added by themselves.
    /// Nil unless the address is from `serviceID`, when given, and names one Apple Music song.
    public init?(trackURI uri: String, serviceID: String? = nil) {
        guard let colon = uri.firstIndex(of: ":") else { return nil }
        let scheme = uri[..<colon]
        let streamed = scheme == "x-sonosapi-hls-static"
        guard streamed || ["x-sonos-http", "x-sonosprog-http"].contains(scheme) else { return nil }
        let query = URLComponents(string: uri)?.queryItems
        guard let sid = query?.first(where: { $0.name == "sid" })?.value, serviceID == nil || sid == serviceID else { return nil }
        let rest = uri[uri.index(after: colon)...]
        let key = (rest.split(separator: "?").first ?? "").replacingOccurrences(of: "%3A", with: "%3a")
        guard streamed || key.hasSuffix(".mp4") else { return nil }
        let name = streamed ? key[...] : key.dropLast(".mp4".count)
        let song = "song%3a", library = "librarytrack%3a"
        if name.hasPrefix(song) {
            let id = name.dropFirst(song.count)
            guard !id.isEmpty, id.first != "0", id.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            self = .catalog(String(id))
        } else if name.hasPrefix(library + "i.") {
            let id = name.dropFirst(library.count)
            guard id.count > 2, id.dropFirst(2).utf8.allSatisfy({ $0 != 46 && ApplePlaylistID.allowed($0) }) else { return nil }
            self = .library(String(id))
        } else {
            return nil
        }
    }
}

/// One song, for adding it to a speaker by itself, or a playlist or album song by song.
/// Identifiers may hold both the personal library ID and the catalog ID of the same song.
public struct ApplePlaylistTrack: Codable, Sendable {
    public let identifiers: Set<String>
    public let title: String

    public init(identifiers: Set<String>, title: String) {
        self.identifiers = identifiers
        self.title = title
    }

    /// The percent-encoded Sonos item key for this song. Nil when the song has no single catalog ID
    /// and no single library ID, as happens for songs that have left Apple Music.
    var sonosKey: String? {
        if catalogKeys.count == 1 { return catalogKeys.first }
        if libraryKeys.count == 1 { return libraryKeys.first }
        return nil
    }

    /// Every Sonos item key this song could be listed under, as when Sonos expands a playlist itself.
    var sonosKeys: Set<String> { catalogKeys.union(libraryKeys) }

    private var catalogKeys: Set<String> {
        Set(identifiers.filter { $0.first != "0" && !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }.map { "song%3a" + $0 })
    }

    private var libraryKeys: Set<String> {
        Set(identifiers.filter { id in
            id.hasPrefix("i.") && id.count > 2 && id.dropFirst(2).utf8.allSatisfy { $0 != 46 && ApplePlaylistID.allowed($0) }
        }.map { "librarytrack%3a" + $0 })
    }
}

/// What a speaker needs to start something from a music service: the address and the DIDL that names the account.
struct ServiceResource: Equatable {
    let uri: String
    let metadata: String
    var title = ""
    /// For a song, the Sonos item keys it could be listed under in a queue.
    var keys: Set<String> = []

    /// Whether a queue entry's address names this song. Sonos chooses the scheme a song is listed under, which may not
    /// be the one it was added with, and may spell the escape in capitals. IDs keep their case.
    func isListed(as address: String) -> Bool {
        let address = address.replacingOccurrences(of: "%3A", with: "%3a")
        return keys.contains { address.contains(":\($0).") || address.contains(":\($0)?") }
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

    static func genericDescriptor(serviceID: String) -> String? {
        guard let service = UInt16(serviceID) else { return nil }
        let type = Int(service) * 256 + 7
        return "SA_RINCON\(type)_X_#Svc\(type)-0-Token"
    }

    /// The accounts named by saved Sonos favorites. A favorite saved before an account was relinked keeps
    /// the old serial and token, so this can list accounts the household no longer has.
    static func saved(in favorites: [DirectoryItem], serviceID: String) -> Set<AppleAccount> {
        Set(favorites.compactMap { item in
            guard let sn = serial(in: item.uri, serviceID: serviceID), let metadata = item.resourceMetadata,
                  let desc = try? Element.parse(metadata).descendants("desc").first?.text, !desc.isEmpty else { return nil }
            return AppleAccount(descriptor: desc, serial: sn)
        })
    }
}

/// How this household reaches Apple Music: the service, the account, and the Sonos favorites that show
/// how the household's own references are written.
struct AppleContext {
    let serviceID: String
    let account: AppleAccount?
    let favorites: [DirectoryItem]
    /// Why no account could be chosen. A Sonos favorite of the same playlist still plays without one.
    var accountProblem: Error? = nil

    private func requireAccount() throws {
        if let accountProblem { throw accountProblem }
    }

    private var descriptor: String { account?.descriptor ?? AppleAccount.genericDescriptor(serviceID: serviceID) ?? "" }
    private func flags(where matches: (DirectoryItem) -> Bool) -> String? {
        favorites.first { $0.serviceID == serviceID && matches($0) }
            .flatMap { URLComponents(string: $0.uri)?.queryItems?.first { $0.name == "flags" }?.value }
    }

    /// The Sonos favorite of a playlist or album, which carries the exact reference this household uses.
    private func favorite(of collection: AppleCollectionID) -> DirectoryItem? {
        let exact = favorites.filter { $0.serviceID == serviceID && $0.isFavorite(of: collection) }
        return exact.count == 1 ? exact[0] : nil
    }

    /// When no account could be chosen, the one a Sonos favorite of the playlist or album names. Sonos plays it with
    /// that account, so it can be asked for its songs with it too. `ids` are those one playlist or album is known by.
    func choosingAccount(for ids: [AppleCollectionID]) -> AppleContext {
        let named = AppleAccount.saved(in: ids.compactMap(favorite), serviceID: serviceID)
        guard accountProblem != nil, named.count == 1 else { return self }
        return AppleContext(serviceID: serviceID, account: named.first, favorites: favorites)
    }

    func collection(_ collection: AppleCollectionID, title: String) throws -> ServiceResource {
        if let favorite = favorite(of: collection), let metadata = favorite.resourceMetadata {
            return ServiceResource(uri: favorite.uri, metadata: metadata, title: title)
        }
        try requireAccount()
        let metadata = """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/"><item id="\(collection.objectID)" parentID="-1" restricted="true"><dc:title>\(Element.escaped(title))</dc:title><upnp:class>\(collection.upnpClass)</upnp:class><desc id="cdudn" nameSpace="urn:schemas-rinconnetworks-com:metadata-1-0/">\(Element.escaped(descriptor))</desc></item></DIDL-Lite>
        """
        var uri = "x-rincon-cpcontainer:" + collection.objectID
        if let serial = account?.serial {
            let flags = flags { $0.applePlaylistID != nil }.map { "&flags=\($0)" } ?? ""
            uri += "?sid=\(serviceID)\(flags)&sn=\(serial)"
        }
        return ServiceResource(uri: uri, metadata: metadata, title: title)
    }

    func station(_ station: AppleStationID, title: String, playingSerial: String?) throws -> ServiceResource {
        try requireAccount()
        let metadata = """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/" xmlns:r="urn:schemas-rinconnetworks-com:metadata-1-0/"><item id="\(station.objectID)" parentID="-1" restricted="true"><dc:title>\(Element.escaped(title))</dc:title><upnp:class>object.item.audioItem.audioBroadcast</upnp:class><desc id="cdudn" nameSpace="urn:schemas-rinconnetworks-com:metadata-1-0/">\(Element.escaped(descriptor))</desc></item></DIDL-Lite>
        """
        // Reuse the flags Sonos saved with a station favorite from this service.
        let flags = flags { $0.uri.hasPrefix("x-sonosapi-radio:radio") } ?? "8300"
        var uri = "x-sonosapi-radio:radio%3a\(station.value)?sid=\(serviceID)&flags=\(flags)"
        if let serial = account?.serial ?? playingSerial { uri += "&sn=\(serial)" }
        return ServiceResource(uri: uri, metadata: metadata, title: title)
    }

    /// The songs the speaker can be asked for one at a time, in order, and the titles of those it cannot.
    func songs(_ entries: [ApplePlaylistTrack]) throws -> (resources: [ServiceResource], unidentified: [String]) {
        try requireAccount()
        var resources: [ServiceResource] = []
        var unidentified: [String] = []
        let serial = account.map { "&sn=\($0.serial)" } ?? ""
        for entry in entries {
            guard let key = entry.sonosKey else {
                unidentified.append(entry.title)
                continue
            }
            let metadata = """
            <DIDL-Lite xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/" xmlns:r="urn:schemas-rinconnetworks-com:metadata-1-0/" xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/"><item id="10032020\(key)" parentID="-1" restricted="true"><dc:title>\(Element.escaped(entry.title))</dc:title><upnp:class>object.item.audioItem.musicTrack</upnp:class><desc id="cdudn" nameSpace="urn:schemas-rinconnetworks-com:metadata-1-0/">\(Element.escaped(descriptor))</desc></item></DIDL-Lite>
            """
            resources.append(ServiceResource(uri: "x-sonos-http:\(key).mp4?sid=\(serviceID)&flags=8232\(serial)", metadata: metadata, title: entry.title,
                                             keys: entry.sonosKeys))
        }
        return (resources, unidentified)
    }
}

extension Speaker {
    public func appleServiceIDs() async throws -> Set<String> {
        let xml = try await soap("MusicServices", "ListAvailableServices").value("AvailableServiceDescriptorList")
        return Set(try Element.parse(xml).descendants("Service").compactMap { service in
            service.attributes["Name"]?.caseInsensitiveCompare("Apple Music") == .orderedSame ? service.attributes["Id"] : nil
        })
    }

    /// The serial of the Apple Music account the group is streaming with now, if it is playing Apple Music.
    func playingSerial(serviceID: String) async -> String? {
        async let position = av("GetPositionInfo")
        async let media = av("GetMediaInfo")
        let track = (try? await position)?.child("TrackURI")?.text
        let source = (try? await media)?.child("CurrentURI")?.text
        return track.flatMap { AppleAccount.serial(in: $0, serviceID: serviceID) } ?? source.flatMap { AppleAccount.serial(in: $0, serviceID: serviceID) }
    }

    func appleContext() async throws -> (context: AppleContext, playingSerial: String?) {
        async let ids = appleServiceIDs()
        async let saved = directory("FV:2")
        let appleIDs = try await ids
        guard appleIDs.count == 1, let sid = appleIDs.first, AppleAccount.genericDescriptor(serviceID: sid) != nil else {
            throw SonosError("Apple Music is not set up on this Sonos system. Add it in the Sonos app, then try again.")
        }
        let favorites = try await saved
        let playing = await playingSerial(serviceID: sid)
        do {
            let account = try await appleAccount(serviceID: sid, favorites: favorites, playingSerial: playing)
            return (AppleContext(serviceID: sid, account: account, favorites: favorites), playing)
        } catch let problem as SonosError {
            // Content saved as a Sonos favorite names its own account, so it can still play.
            return (AppleContext(serviceID: sid, account: nil, favorites: favorites, accountProblem: problem), playing)
        }
    }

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
            if let descriptor = AppleAccount.genericDescriptor(serviceID: serviceID) {
                return AppleAccount(descriptor: descriptor, serial: serial)
            }
        }
        // Without the control API, prefer the account the room is already streaming with.
        if let playingSerial {
            let current = saved.filter { $0.serial == playingSerial }
            if current.count == 1 { return current.first }
        }
        if saved.count <= 1 { return saved.first }
        throw SonosError("Several Apple Music accounts are linked to Sonos. Play a song from the account you want in this room, then try again.")
    }
}

/// The speaker's local control API on port 1443. Speakers present a certificate from Sonos's own device
/// authority, which the system does not trust, with the player's hardware ID as its common name. Without
/// that root to pin, the session accepts a certificate only when its name is the ID of the player the request
/// is meant for. This stops answers from a different device; it does not stop a deliberate impostor, so
/// nothing read here may change playback beyond choosing among the household's own account serials.
enum LocalControlAPI {
    /// The widely used key that players accept for read access to their local API without a Sonos account.
    static let key = "123e4567-e89b-12d3-a456-426655440000"

    private final class SpeakerTrust: NSObject, URLSessionTaskDelegate {
        let expected: String
        init(expected: String) { self.expected = expected }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let space = challenge.protectionSpace
            guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust,
                  space.port == 1443 else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            guard let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
                  let name = SecCertificateCopySubjectSummary(leaf) as String?,
                  name.caseInsensitiveCompare(expected) == .orderedSame else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            completionHandler(.useCredential, URLCredential(trust: trust))
        }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 15
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    /// The hardware ID a player's certificate names: the 12 characters after `RINCON_`.
    static func certificateName(playerID: String) -> String? {
        guard playerID.hasPrefix("RINCON_") else { return nil }
        let hardware = playerID.dropFirst(7).prefix(12)
        return hardware.count == 12 ? String(hardware) : nil
    }

    static func get(_ path: String, host: String, playerID: String) async throws -> Data {
        guard let expected = certificateName(playerID: playerID) else { throw SonosError("The speaker ID is invalid.") }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.port = 1443
        components.percentEncodedPath = "/api/v1/" + path
        guard let url = components.url else { throw SonosError("The speaker address is invalid.") }
        var request = URLRequest(url: url)
        request.setValue(key, forHTTPHeaderField: "X-Sonos-Api-Key")
        let (data, response) = try await session.data(for: request, delegate: SpeakerTrust(expected: expected))
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw SonosError("The speaker's control API is unavailable.")
        }
        return data
    }
}

extension Speaker {
    /// The control API is reached on the real network only. A speaker built with an injected session,
    /// as tests do, has no port 1443 to ask.
    var reachesControlAPI: Bool { session === LocalHTTP.session }
}
