import Foundation
@testable import SonosLAN

/// A simulated Sonos household. Each player answers the SOAP actions the library sends, so tests also
/// check action names, arguments and response parsing.
final class FixtureHousehold {
    let players: [FixturePlayer]
    let serviceID = "204"
    /// Sonos favorites, as `FV:2` lists them.
    var favorites: [(title: String, uri: String, metadata: String)] = []
    /// The songs Apple Music playlists expand to, by playlist ID.
    var playlists: [String: [String]] = [:]
    /// Song IDs Sonos refuses to add.
    var refusedSongs: Set<String> = []
    /// Station IDs Apple Music lacks. Sonos accepts their address and refuses to play them, as real speakers do.
    var missingStations: Set<String> = []
    /// Player IDs of each group. The first one coordinates.
    private var groups: [[String]]
    fileprivate let lock = NSRecursiveLock()
    /// Every request the players answered, as "action" or "describe".
    fileprivate(set) var requests: [String] = []
    /// Readings of the topology that still show each group without its coordinator.
    var incompleteReadings = 0
    private var completeReadingsFirst = 0
    private var onlyGroupsOfSeveral = false

    /// After `complete` full readings, the next `count` show each group of several rooms without its coordinator.
    func incompleteReadingsAfter(_ complete: Int, count: Int) {
        lock.lock()
        defer { lock.unlock() }
        completeReadingsFirst = complete
        incompleteReadings = count
        onlyGroupsOfSeveral = true
    }

    /// `layout` lists the groups by room name, coordinator first.
    init(_ layout: [[String]]) {
        var built: [FixturePlayer] = []
        for (index, name) in layout.flatMap({ $0 }).enumerated() {
            built.append(FixturePlayer(id: String(format: "RINCON_FIXTURE%05d01400", index + 1), name: name))
        }
        players = built
        groups = layout.map { names in names.map { name in built.first { $0.name == name }!.id } }
        for player in players {
            player.household = self
            StubProtocol.register(player)
        }
    }

    func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: config)
    }

    subscript(name: String) -> FixturePlayer { players.first { $0.name == name }! }

    func speaker(_ name: String) async throws -> Speaker {
        try await Speaker.connect(self[name].location, session: session())
    }

    /// The groups by room name, coordinator first, in a stable order.
    var layout: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return groups.map { $0.map(name) }.sorted { $0[0] < $1[0] }
    }

    private func name(_ id: String) -> String { players.first { $0.id == id }!.name }
    private func player(_ id: String) -> FixturePlayer { players.first { $0.id == id }! }

    var topology: String {
        let incomplete = completeReadingsFirst == 0 && incompleteReadings > 0
        if completeReadingsFirst > 0 { completeReadingsFirst -= 1 } else if incomplete { incompleteReadings -= 1 }
        let xml = groups.map { group in
            let members = group.map { id in
                "<ZoneGroupMember UUID=\"\(id)\" ZoneName=\"\(name(id))\" Location=\"\(player(id).location)\"/>"
            }.joined()
            let coordinator = incomplete && (!onlyGroupsOfSeveral || group.count > 1) ? "RINCON_PENDING" : group[0]
            return "<ZoneGroup ID=\"\(group[0]):1\" Coordinator=\"\(coordinator)\">\(members)</ZoneGroup>"
        }.joined()
        return "<ZoneGroupState><ZoneGroups>\(xml)</ZoneGroups></ZoneGroupState>"
    }

    /// Takes a player out of its group. A coordinator hands what it plays to the next room.
    fileprivate func detach(_ id: String) {
        guard let index = groups.firstIndex(where: { $0.contains(id) }), groups[index].count > 1 else { return }
        let led = groups[index][0] == id
        groups[index].removeAll { $0 == id }
        groups.append([id])
        let leaving = player(id)
        if led {
            let heir = player(groups[index][0])
            heir.state = leaving.state
            heir.queue = leaving.queue
            heir.track = leaving.track
            heir.source = leaving.source.replacingOccurrences(of: id, with: heir.id)
            leaving.queue = []
            leaving.track = 0
        }
        leaving.state = "STOPPED"
        leaving.source = ""
    }

    fileprivate func attach(_ id: String, to coordinator: String) throws {
        guard let target = groups.firstIndex(where: { $0[0] == coordinator }) else { throw SonosError("Unknown fixture coordinator") }
        if groups[target].contains(id) { return }
        detach(id)
        groups.removeAll { $0 == [id] }
        groups[groups.firstIndex { $0[0] == coordinator }!].append(id)
        player(id).state = "STOPPED"
    }
}

final class FixturePlayer {
    let id: String
    let name: String
    let host = UUID().uuidString.lowercased() + ".local"
    fileprivate(set) weak var household: FixtureHousehold!
    var volume = 20
    var groupVolume = 20
    var state = "STOPPED"
    var source = ""
    /// Song IDs in the queue.
    var queue: [String] = []
    /// Titles the queue lists songs under, when not "Song" and the ID.
    var queueTitles: [String: String] = [:]
    var track = 0
    var playMode = "NORMAL"
    /// Every action that changed something, in order.
    var log: [String] = []
    /// The address and metadata of everything this player was asked to add or play.
    var requested: [(uri: String, metadata: String)] = []
    var batchSizes: [Int] = []
    /// Track metadata to report instead of the queue's, as a radio stream does.
    var streamMetadata: String?
    /// A track address to report instead of the queue's, as a station does.
    var streamTrack: String?
    var groupMuted = false
    /// Actions this player answers with a fault, as when its transport is busy.
    var faulting: Set<String> = []
    /// Actions this player answers with a fault the first time only.
    var faultingOnce: Set<String> = []
    /// The opening song ends, and the queue stops, while Sonos adds a playlist.
    var stopsWhileAddingPlaylist = false
    /// Sonos adds a playlist but its answer never arrives, as when the request runs out of time.
    var losesPlaylistReply = false
    /// Sonos fails to add a playlist, and answers with no SOAP fault.
    var failsPlaylistAdd = false
    /// The length the current track reports, as H:MM:SS.
    var trackDuration: String?
    /// How far into the current track it is, as H:MM:SS.
    var relTime: String?
    /// The last time a seek went to, as H:MM:SS.
    var seekedTime: String?
    /// Sonos's request to add a playlist runs out of time without adding it.
    var timesOutPlaylistAdd = false
    /// The current song ends, and the transport stops, as the first batch of songs is added.
    var stopsOnFirstSongBatch = false
    /// Seconds an action takes to answer. Its change happens when it answers.
    var delays: [String: Double] = [:]

    /// Reads or changes this player safely while requests run.
    @discardableResult
    func update<T>(_ body: (FixturePlayer) -> T) -> T {
        household.lock.lock()
        defer { household.lock.unlock() }
        return body(self)
    }

    /// Whether this player was asked to add or play anything, read safely while requests run.
    var wasAsked: Bool {
        household.lock.lock()
        defer { household.lock.unlock() }
        return !requested.isEmpty
    }

    func setDelay(_ seconds: Double, for action: String) {
        household.lock.lock()
        defer { household.lock.unlock() }
        delays[action] = seconds
    }

    func delay(for request: URLRequest) -> Double {
        household.lock.lock()
        defer { household.lock.unlock() }
        let header = request.value(forHTTPHeaderField: "SOAPACTION") ?? ""
        return delays[String(header.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).split(separator: "#").last ?? "")] ?? 0
    }

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    var location: URL { URL(string: "http://\(host):1400/xml/device_description.xml")! }
    var queueURI: String { "x-rincon-queue:\(id)#0" }

    private static let fault701 = (500, "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><s:Fault><detail><UPnPError><errorCode>701</errorCode></UPnPError></detail></s:Fault></s:Body></s:Envelope>")
    private static let fault800 = (500, "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><s:Fault><detail><UPnPError><errorCode>800</errorCode></UPnPError></detail></s:Fault></s:Body></s:Envelope>")

    func reply(to request: URLRequest) throws -> (Int, String) {
        household.lock.lock()
        defer { household.lock.unlock() }
        if request.url!.path == location.path {
            household.requests.append("describe")
            let services = ["AVTransport", "ContentDirectory", "ZoneGroupTopology", "MusicServices", "RenderingControl", "GroupRenderingControl"]
            let list = services.map { "<service><serviceType>urn:schemas-upnp-org:service:\($0):1</serviceType><controlURL>/\($0)</controlURL></service>" }.joined()
            return (200, "<root><device><deviceType>urn:schemas-upnp-org:device:ZonePlayer:1</deviceType><UDN>uuid:\(id)</UDN><serviceList>\(list)</serviceList></device></root>")
        }
        let header = request.value(forHTTPHeaderField: "SOAPACTION") ?? ""
        let action = String(header.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).split(separator: "#").last ?? "")
        let input = try Element.parse(Self.body(of: request)).descendants(action).first!
        household.requests.append(action)
        if faulting.contains(action) { return Self.fault701 }
        if faultingOnce.remove(action) != nil { return Self.fault701 }
        var output: [(String, String)] = []
        switch action {
        case "GetZoneGroupState": output = [("ZoneGroupState", household.topology)]
        case "ListAvailableServices":
            output = [("AvailableServiceDescriptorList", "<Services><Service Id=\"\(household.serviceID)\" Name=\"Apple Music\"/><Service Id=\"9\" Name=\"Spotify\"/></Services>")]
        case "Browse" where try input.value("ObjectID") == "Q:0":
            let start = try input.number("StartingIndex")
            let page = queue.indices.contains(start) ? Array(queue[start..<min(queue.count, start + (try input.number("RequestedCount")))]) : []
            let items = page.enumerated().map { index, song in
                let key = song.hasPrefix("i.") ? "librarytrack%3a\(song)" : "song%3a\(song)"
                return "<item id=\"Q:0/\(start + index + 1)\"><res>x-sonos-http:\(key).mp4?sid=\(household.serviceID)&amp;flags=8232</res><dc:title>\(Element.escaped(queueTitles[song] ?? "Song \(song)"))</dc:title></item>"
            }.joined()
            output = [("Result", "<DIDL-Lite xmlns:dc=\"urn:dc\">\(items)</DIDL-Lite>"), ("NumberReturned", String(page.count)),
                      ("TotalMatches", String(queue.count)), ("UpdateID", "1")]
        case "Browse":
            guard try input.value("ObjectID") == "FV:2" else { throw SonosError("Unexpected directory") }
            let items = household.favorites.enumerated().map { index, favorite in
                "<item id=\"FV:2/\(index)\"><dc:title>\(Element.escaped(favorite.title))</dc:title><res>\(Element.escaped(favorite.uri))</res><r:resMD>\(Element.escaped(favorite.metadata))</r:resMD></item>"
            }.joined()
            let count = String(household.favorites.count)
            output = [("Result", "<DIDL-Lite xmlns:dc=\"urn:dc\" xmlns:r=\"urn:sonos\">\(items)</DIDL-Lite>"), ("NumberReturned", count), ("TotalMatches", count), ("UpdateID", "1")]
        case "GetTransportInfo": output = [("CurrentTransportState", state)]
        case "GetMediaInfo": output = [("CurrentURI", source), ("CurrentURIMetaData", requested.last { $0.uri == source }?.metadata ?? "")]
        case "GetPositionInfo":
            let song = queue.indices.contains(track - 1) && source == queueURI ? queue[track - 1] : nil
            let metadata = streamMetadata ?? song.map { "<DIDL-Lite xmlns:dc=\"urn:dc\" xmlns:upnp=\"urn:upnp\"><item><dc:title>Song \($0)</dc:title><dc:creator>Artist \($0)</dc:creator><upnp:albumArtURI>/getaa?u=\($0)</upnp:albumArtURI></item></DIDL-Lite>" } ?? ""
            let trackURI = streamTrack ?? song.map { "x-sonos-http:song%3a\($0).mp4?sid=\(household.serviceID)" } ?? ""
            output = [("Track", String(track)), ("TrackURI", trackURI), ("TrackMetaData", metadata)]
            if let trackDuration { output.append(("TrackDuration", trackDuration)) }
            if let relTime { output.append(("RelTime", relTime)) }
        case "AddURIToQueue":
            let uri = try input.value("EnqueuedURI")
            requested.append((uri, try input.value("EnqueuedURIMetaData")))
            guard uri.hasPrefix("x-rincon-cpcontainer:"), let id = uri.components(separatedBy: "%3a").last?.components(separatedBy: "?").first,
                  let songs = household.playlists[id] else { return Self.fault800 }
            if failsPlaylistAdd { return (500, "") }
            if timesOutPlaylistAdd { throw URLError(.timedOut) }
            if stopsWhileAddingPlaylist { state = "STOPPED"; track = 1 }
            let first = queue.count + 1
            queue += songs
            log.append(action)
            if losesPlaylistReply { throw URLError(.timedOut) }
            output = [("FirstTrackNumberEnqueued", String(first)), ("NumTracksAdded", String(songs.count)), ("NewQueueLength", String(queue.count))]
        case "AddMultipleURIsToQueue":
            let uris = try input.value("EnqueuedURIs").split(separator: " ").map(String.init)
            let metadata = try Element.parse("<all>" + input.value("EnqueuedURIsMetaData") + "</all>").children
            guard (1...16).contains(uris.count), try input.number("NumberOfURIs") == uris.count, metadata.count == uris.count else {
                throw SonosError("Invalid song batch")
            }
            batchSizes.append(uris.count)
            if stopsOnFirstSongBatch { stopsOnFirstSongBatch = false; state = "STOPPED" }
            let songs = uris.map { $0.components(separatedBy: "%3a")[1].components(separatedBy: ".mp4")[0] }
            if !household.refusedSongs.isDisjoint(with: songs) { return Self.fault800 }
            for uri in uris { requested.append((uri, "")) }
            let first = queue.count + 1
            queue += songs
            log.append(action)
            output = [("FirstTrackNumberEnqueued", String(first)), ("NumTracksAdded", String(songs.count)), ("NewQueueLength", String(queue.count)), ("NewUpdateID", "2")]
        case "RemoveTrackRangeFromQueue":
            let start = try input.number("StartingIndex") - 1
            let count = try input.number("NumberOfTracks")
            queue.removeSubrange(start..<(start + count))
            // Sonos keeps playing the same song when songs before it go.
            if source == queueURI, start + count < track { track -= count }
            log.append(action)
        case "SetAVTransportURI":
            let uri = try input.value("CurrentURI")
            if uri.hasPrefix("x-rincon:") {
                try household.attach(id, to: String(uri.dropFirst("x-rincon:".count)))
            } else if uri != queueURI {
                requested.append((uri, try input.value("CurrentURIMetaData")))
                state = "STOPPED"
            }
            source = uri
            log.append(action)
        case "BecomeCoordinatorOfStandaloneGroup":
            household.detach(id)
            log.append(action)
        case "SetPlayMode": playMode = try input.value("NewPlayMode"); log.append(action)
        case "Seek":
            switch try input.value("Unit") {
            case "TRACK_NR": track = try input.number("Target")
            case "REL_TIME": seekedTime = try input.value("Target")
            default: throw SonosError("Unexpected seek")
            }
            log.append(action)
        case "Play":
            if household.missingStations.contains(where: { source.contains("radio%3a\($0)?") }) { return Self.fault701 }
            state = "PLAYING"
            log.append(action)
        case "Pause": state = "PAUSED_PLAYBACK"; log.append(action)
        case "Next": track += 1; log.append(action)
        case "Previous": track -= 1; log.append(action)
        case "GetVolume": output = [("CurrentVolume", String(volume))]
        case "SetVolume": volume = try input.number("DesiredVolume"); log.append(action)
        case "GetGroupVolume": output = [("CurrentVolume", String(groupVolume))]
        case "SnapshotGroupVolume": log.append(action)
        case "SetGroupVolume": groupVolume = try input.number("DesiredVolume"); log.append(action)
        case "GetGroupMute": output = [("CurrentMute", groupMuted ? "1" : "0")]
        case "SetGroupMute": groupMuted = try input.value("DesiredMute") == "1"; log.append(action)
        default: throw SonosError("Unexpected action \(action)")
        }
        let fields = output.map { "<\($0.0)>\(Element.escaped($0.1))</\($0.0)>" }.joined()
        return (200, "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><\(action)Response>\(fields)</\(action)Response></s:Body></s:Envelope>")
    }

    private static func body(of request: URLRequest) throws -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { throw SonosError("Missing SOAP request body") }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = stream.read(&bytes, maxLength: bytes.count)
            if n <= 0 { break }
            data.append(contentsOf: bytes.prefix(n))
        }
        return data
    }
}

private final class StubProtocol: URLProtocol {
    private static var players: [String: FixturePlayer] = [:]
    private static let lock = NSLock()

    static func register(_ player: FixturePlayer) {
        lock.lock()
        defer { lock.unlock() }
        players[player.host] = player
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let player = Self.players[request.url!.host!]
        Self.lock.unlock()
        guard let player else { return client!.urlProtocol(self, didFailWithError: SonosError("Unregistered fixture")) }
        let delay = player.delay(for: request)
        guard delay > 0 else { return answer(player) }
        // URLProtocol answers on the thread that started loading, and not once stopped.
        delayed = player
        let thread = Thread.current
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
            self.perform(#selector(self.answerDelayed), on: thread, with: nil, waitUntilDone: false)
        }
    }

    private var stopped = false
    private var delayed: FixturePlayer?

    @objc private func answerDelayed() {
        Self.lock.lock()
        let stopped = self.stopped
        Self.lock.unlock()
        if !stopped, let delayed { answer(delayed) }
    }

    private func answer(_ player: FixturePlayer) {
        do {
            let (code, body) = try player.reply(to: request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {
        Self.lock.lock()
        stopped = true
        Self.lock.unlock()
    }
}
