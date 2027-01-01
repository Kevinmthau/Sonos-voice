import Foundation
@testable import SonosLAN

/// A simulated Sonos household. Each player answers the SOAP actions the library sends, so tests also
/// check action names, arguments and response parsing.
final class FixtureHousehold {
    let players: [FixturePlayer]
    var householdID: String
    let serviceID = "204"
    /// Sonos favorites, as `FV:2` lists them.
    var favorites: [(title: String, uri: String, metadata: String)] = []
    /// The songs Apple Music playlists and albums expand to, by their ID.
    var playlists: [String: [String]] = [:]
    /// Song IDs Sonos refuses to add.
    var refusedSongs: Set<String> = []
    /// Song IDs Sonos adds but cannot play. It passes over them, unless no other song follows in the queue.
    var unplayableSongs: Set<String> = []
    /// Station IDs Apple Music lacks. Sonos accepts their address and refuses to play them, as real speakers do.
    var missingStations: Set<String> = []
    /// Station IDs Sonos accepts and then does not play. No real speaker was seen to do this: one refused a station
    /// Apple Music lacks, and played every other. It is for what the app does with a station that is not heard.
    var silentStations: Set<String> = []
    /// Player IDs of rooms that are off, which Sonos does not list. They stand alone.
    var hidden: Set<String> = []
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

    /// `layout` lists the groups by room name, coordinator first. Players are numbered from `first`, so that those of two
    /// households can differ.
    init(_ layout: [[String]], first: Int = 1) {
        householdID = "HH-\(first)"
        var built: [FixturePlayer] = []
        for (index, name) in layout.flatMap({ $0 }).enumerated() {
            built.append(FixturePlayer(id: String(format: "RINCON_FIXTURE%05d01400", first + index), name: name))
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
        let xml = groups.filter { hidden.isDisjoint(with: $0) }.map { group in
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

    /// Puts a room in another's group, as another controller would.
    func join(_ room: String, to coordinator: String) { try! attach(self[room].id, to: self[coordinator].id) }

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
    /// Seconds of the current song that have played.
    var played = 0
    /// How many more times this player says it is getting the song before it says that it plays. Real ones take a
    /// second or two.
    private var readingsUntilHeard = 0
    var source = ""
    /// Song IDs in the queue, in the order they were added in.
    var queue: [String] = [] { didSet { if queue != oldValue { revision += 1 } } }
    /// Goes up with every change to the queue or the order it is listed in, as its update ID does.
    private(set) var revision = 1
    /// The number of the current song, in the order Sonos lists the queue in.
    var track = 0
    var playMode = "NORMAL" {
        didSet {
            let shuffles = playMode.hasPrefix("SHUFFLE")
            guard shuffles != oldValue.hasPrefix("SHUFFLE") else { return }
            let current = current
            shuffledFrom = shuffles ? current ?? 0 : nil
            select(current)
            if !queue.isEmpty { revision += 1 }
        }
    }
    /// With shuffle on, the place in `queue` of the song that was current when it came on.
    private var shuffledFrom: Int?
    /// The places in `queue` of its songs, in the order Sonos lists and numbers them in. With shuffle on that is not
    /// the order they were added in: the song that was current when it came on leads, and others are mixed behind it.
    private var listing: [Int] {
        guard let shuffledFrom, queue.indices.contains(shuffledFrom) else { return Array(queue.indices) }
        return [shuffledFrom] + queue.indices.reversed().filter { $0 != shuffledFrom }
    }
    /// The place in `queue` of the current song.
    private var current: Int? { listing.indices.contains(track - 1) ? listing[track - 1] : nil }
    private func select(_ place: Int?) {
        if let place, let number = listing.firstIndex(of: place) { track = number + 1 }
    }
    /// Goes to the current song while music plays. Sonos passes over songs it cannot play, and stops at the start of the
    /// queue when none is left.
    private func open() {
        played = 0
        readingsUntilHeard = 2
        while let place = current, household.unplayableSongs.contains(queue[place]) {
            guard track < queue.count else {
                track = 1
                state = "STOPPED"
                return
            }
            track += 1
        }
    }
    /// The songs that play after the current one.
    var upNext: [String] { listing.dropFirst(track).map { queue[$0] } }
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
    /// How many more times this player answers each action with a fault.
    var faultsLeft: [String: Int] = [:]
    /// Sonos adds a playlist but its answer never arrives, as when the request runs out of time.
    var losesPlaylistReply = false
    /// Sonos fails to add a playlist, and answers with no SOAP fault.
    var failsPlaylistAdd = false
    /// Sonos's request to add a playlist runs out of time without adding it.
    var timesOutPlaylistAdd = false
    /// Once `after` songs have been added one at a time, this many requests to add another get no answer. The song
    /// is added all the same when `lands`.
    var losesSongReplies: (after: Int, count: Int, lands: Bool)?
    /// The error those requests end with.
    var lostReplyError = URLError.Code.networkConnectionLost
    /// How many requests for each action never reach the speaker. Its description counts as "describe".
    var losesRequests: [String: Int] = [:]
    /// This many requests to play get no answer. The music starts all the same when `lands`.
    var losesPlayReplies: (count: Int, lands: Bool)?
    /// How many songs have been added one at a time.
    private(set) var songsAdded = 0
    /// Runs after each action, while no other request is handled, to act as another controller would. A song that got no
    /// answer and was not added is named `LostSong`.
    var afterAction: ((FixturePlayer, String) -> Void)?
    /// Seconds an action takes to answer. Its change happens when it answers.
    var delays: [String: Double] = [:]
    /// The actions this player was asked for, also those it has not answered yet.
    private(set) var arrived: Set<String> = []
    /// When the request being handled is done. A speaker handles one at a time, so the others wait for it.
    private var busyUntil = 0.0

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

    /// Seconds until this player answers `request`: its own time, after every request that came before it.
    func wait(for request: URLRequest) -> Double {
        household.lock.lock()
        defer { household.lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        let header = request.value(forHTTPHeaderField: "SOAPACTION") ?? ""
        let action = String(header.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).split(separator: "#").last ?? "")
        arrived.insert(action.isEmpty ? "describe" : action)
        let own = delays[action] ?? 0
        guard own > 0 || busyUntil > now else { return 0 }
        // The extra millisecond keeps requests that waited for the same one in order.
        busyUntil = max(busyUntil, now) + own + 0.001
        return busyUntil - now
    }

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    var location: URL { URL(string: "http://\(host):1400/xml/device_description.xml")! }
    var queueURI: String { "x-rincon-queue:\(id)#0" }

    private static func fault(_ code: Int) -> (Int, String) {
        (500, "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><s:Fault><detail><UPnPError><errorCode>\(code)</errorCode></UPnPError></detail></s:Fault></s:Body></s:Envelope>")
    }

    /// The address Sonos lists a song under, which for a catalog song is not the one it was added with.
    private func address(of song: String) -> String {
        song.hasPrefix("i.") ? "x-sonos-http:librarytrack%3a\(song).mp4?sid=\(household.serviceID)&flags=8232"
            : "x-sonosapi-hls-static:song%3a\(song)?sid=\(household.serviceID)&flags=8232"
    }

    /// Adds songs to the queue, and returns the number Sonos answers for the first of them. With shuffle on they are
    /// listed among the others, and the number says nothing.
    private func append(_ songs: [String]) -> Int {
        let current = current, first = queue.count + 1
        queue += songs
        select(current)
        return shuffledFrom == nil ? first : 2
    }

    /// A change that names a queue revision is refused unless the queue is still at it. Zero names none.
    private func isStale(_ input: Element) throws -> Bool {
        let named = try input.number("UpdateID")
        return named != 0 && named != revision
    }

    func reply(to request: URLRequest, body: Data?) throws -> (Int, String) {
        household.lock.lock()
        defer { household.lock.unlock() }
        if request.url!.path == location.path {
            household.requests.append("describe")
            if let count = losesRequests["describe"], count > 0 {
                losesRequests["describe"] = count - 1
                throw URLError(.networkConnectionLost)
            }
            let services = ["AVTransport", "ContentDirectory", "ZoneGroupTopology", "MusicServices", "RenderingControl", "GroupRenderingControl", "Queue", "DeviceProperties"]
            let list = services.map { "<service><serviceType>urn:schemas-upnp-org:service:\($0):1</serviceType><controlURL>/\($0)</controlURL></service>" }.joined()
            return (200, "<root><device><deviceType>urn:schemas-upnp-org:device:ZonePlayer:1</deviceType><UDN>uuid:\(id)</UDN><serviceList>\(list)</serviceList></device></root>")
        }
        let header = request.value(forHTTPHeaderField: "SOAPACTION") ?? ""
        let action = String(header.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).split(separator: "#").last ?? "")
        guard let body else { throw SonosError("Missing SOAP request body") }
        let input = try Element.parse(body).descendants(action).first!
        household.requests.append(action)
        if let count = losesRequests[action], count > 0 {
            losesRequests[action] = count - 1
            throw URLError(.networkConnectionLost)
        }
        if faulting.contains(action) { return Self.fault(701) }
        if faultingOnce.remove(action) != nil { return Self.fault(701) }
        if let count = faultsLeft[action], count > 0 {
            faultsLeft[action] = count - 1
            return Self.fault(701)
        }
        var output: [(String, String)] = []
        switch action {
        case "GetHouseholdID": output = [("CurrentHouseholdID", household.householdID)]
        case "GetTransportSettings": output = [("PlayMode", playMode)]
        case "GetZoneGroupState": output = [("ZoneGroupState", household.topology)]
        case "ListAvailableServices":
            output = [("AvailableServiceDescriptorList", "<Services><Service Id=\"\(household.serviceID)\" Name=\"Apple Music\"/><Service Id=\"9\" Name=\"Spotify\"/></Services>")]
        case "Browse" where try input.value("ObjectID") == "Q:0":
            let start = try input.number("StartingIndex")
            let page = listing.dropFirst(start).prefix(try input.number("RequestedCount")).map { queue[$0] }
            let items = page.enumerated().map { index, song in
                "<item id=\"Q:0/\(start + index + 1)\"><res>\(Element.escaped(address(of: song)))</res><dc:title>Song \(song)</dc:title></item>"
            }.joined()
            output = [("Result", "<DIDL-Lite xmlns:dc=\"urn:dc\">\(items)</DIDL-Lite>"), ("NumberReturned", String(page.count)),
                      ("TotalMatches", String(queue.count)), ("UpdateID", String(revision))]
        case "Browse":
            guard try input.value("ObjectID") == "FV:2" else { throw SonosError("Unexpected directory") }
            let items = household.favorites.enumerated().map { index, favorite in
                "<item id=\"FV:2/\(index)\"><dc:title>\(Element.escaped(favorite.title))</dc:title><res>\(Element.escaped(favorite.uri))</res><r:resMD>\(Element.escaped(favorite.metadata))</r:resMD></item>"
            }.joined()
            let count = String(household.favorites.count)
            output = [("Result", "<DIDL-Lite xmlns:dc=\"urn:dc\" xmlns:r=\"urn:sonos\">\(items)</DIDL-Lite>"), ("NumberReturned", count), ("TotalMatches", count), ("UpdateID", "1")]
        case "GetTransportInfo":
            let isOpening = state == "PLAYING" && readingsUntilHeard > 0
            if isOpening { readingsUntilHeard -= 1 }
            output = [("CurrentTransportState", isOpening ? "TRANSITIONING" : state)]
        case "GetMediaInfo": output = [("CurrentURI", source), ("CurrentURIMetaData", requested.last { $0.uri == source }?.metadata ?? "")]
        case "GetPositionInfo":
            let song = source == queueURI ? current.map { queue[$0] } : nil
            let metadata = streamMetadata ?? song.map { "<DIDL-Lite xmlns:dc=\"urn:dc\" xmlns:upnp=\"urn:upnp\"><item><dc:title>Song \($0)</dc:title><dc:creator>Artist \($0)</dc:creator><upnp:albumArtURI>/getaa?u=\($0)</upnp:albumArtURI></item></DIDL-Lite>" } ?? ""
            output = [("Track", String(track)), ("RelTime", String(format: "0:%02d:%02d", played / 60, played % 60)), ("TrackURI", streamTrack ?? song.map(address(of:)) ?? ""), ("TrackMetaData", metadata)]
        case "AddURIToQueue":
            let uri = try input.value("EnqueuedURI")
            requested.append((uri, try input.value("EnqueuedURIMetaData")))
            guard uri.hasPrefix("x-rincon-cpcontainer:"), let id = uri.components(separatedBy: "%3a").last?.components(separatedBy: "?").first,
                  let songs = household.playlists[id] else { return Self.fault(800) }
            if failsPlaylistAdd { return (500, "") }
            if timesOutPlaylistAdd { throw URLError(.timedOut) }
            let first = append(songs)
            log.append(action)
            if losesPlaylistReply { throw URLError(.timedOut) }
            output = [("FirstTrackNumberEnqueued", String(first)), ("NumTracksAdded", String(songs.count)), ("NewQueueLength", String(queue.count))]
        case "AddMultipleURIsToQueue":
            let uris = try input.value("EnqueuedURIs").split(separator: " ").map(String.init)
            let metadata = try Element.parse("<all>" + input.value("EnqueuedURIsMetaData") + "</all>").children
            guard (1...16).contains(uris.count), try input.number("NumberOfURIs") == uris.count, metadata.count == uris.count else {
                throw SonosError("Invalid song batch")
            }
            guard try !isStale(input) else { return Self.fault(1028) }
            batchSizes.append(uris.count)
            let songs = uris.map { $0.components(separatedBy: "%3a")[1].components(separatedBy: ".mp4")[0] }
            if !household.refusedSongs.isDisjoint(with: songs) { return Self.fault(800) }
            let lost = losesSongReplies.flatMap { songsAdded >= $0.after && $0.count > 0 ? $0 : nil }
            if lost != nil { losesSongReplies!.count -= 1 }
            if lost?.lands == false {
                afterAction?(self, "LostSong")
                throw URLError(lostReplyError)
            }
            for uri in uris { requested.append((uri, "")) }
            let first = append(songs)
            songsAdded += songs.count
            log.append(action)
            if lost != nil {
                afterAction?(self, action)
                throw URLError(lostReplyError)
            }
            output = [("FirstTrackNumberEnqueued", String(first)), ("NumTracksAdded", String(songs.count)), ("NewQueueLength", String(queue.count)), ("NewUpdateID", String(revision))]
        case "ReorderTracks":
            guard shuffledFrom == nil else { throw SonosError("Unexpected move with shuffle on") }
            guard try !isStale(input) else { return Self.fault(1028) }
            let start = try input.number("StartingIndex") - 1
            let count = try input.number("NumberOfTracks")
            let before = try input.number("InsertBefore") - 1
            var order = Array(queue.indices)
            let moving = Array(order[start..<(start + count)])
            order.removeSubrange(start..<(start + count))
            order.insert(contentsOf: moving, at: before > start ? before - count : before)
            // Sonos keeps playing the same song wherever it goes.
            if let playing = order.firstIndex(of: track - 1) { track = playing + 1 }
            queue = order.map { queue[$0] }
            log.append(action)
            output = [("NewUpdateID", String(revision))]
        case "RemoveTrackRangeFromQueue":
            guard try !isStale(input) else { return Self.fault(1028) }
            let start = try input.number("StartingIndex") - 1
            let count = try input.number("NumberOfTracks")
            let gone = Set(listing[start..<(start + count)])
            let kept = queue.indices.filter { !gone.contains($0) }
            // Sonos keeps playing the same song when songs before it go.
            let playing = source == queueURI ? current.flatMap { kept.firstIndex(of: $0) } : nil
            shuffledFrom = shuffledFrom.map { kept.firstIndex(of: $0) ?? 0 }
            queue = kept.map { queue[$0] }
            if let playing {
                select(playing)
            } else {
                // Without its song, it goes to the first one left, and plays that one if it was playing.
                track = min(1, queue.count)
                played = 0
                if source == queueURI, state == "PLAYING" { open() }
            }
            log.append(action)
            output = [("NewUpdateID", String(revision))]
        case "SetAVTransportURI":
            let uri = try input.value("CurrentURI")
            if uri.hasPrefix("x-rincon:") {
                try household.attach(id, to: String(uri.dropFirst("x-rincon:".count)))
            } else if uri != queueURI {
                requested.append((uri, try input.value("CurrentURIMetaData")))
                state = "STOPPED"
            } else {
                // A station stops when the queue is chosen. The queue itself starts over, and goes on if it was playing.
                if source != queueURI, state == "PLAYING" { state = "STOPPED" }
                track = min(1, queue.count)
                played = 0
                if state == "PLAYING" { open() }
            }
            source = uri
            log.append(action)
        case "BecomeCoordinatorOfStandaloneGroup":
            household.detach(id)
            log.append(action)
        case "SetPlayMode":
            // A station has no play mode. Sonos accepts one all the same, and the queue keeps its own.
            if source == queueURI { playMode = try input.value("NewPlayMode") }
            log.append(action)
        case "Seek":
            switch try input.value("Unit") {
            case "TRACK_NR":
                track = try input.number("Target")
                played = 0
                if state == "PLAYING" { open() }
            case "REL_TIME":
                played = try input.value("Target").split(separator: ":").reduce(0) { $0 * 60 + Int($1)! }
            default: throw SonosError("Unexpected seek")
            }
            log.append(action)
        case "Play":
            let lost = losesPlayReplies.flatMap { $0.count > 0 ? $0 : nil }
            if lost != nil { losesPlayReplies!.count -= 1 }
            if lost?.lands == false { throw URLError(.networkConnectionLost) }
            if household.missingStations.contains(where: { source.contains("radio%3a\($0)?") }) { return Self.fault(701) }
            if household.silentStations.contains(where: { source.contains("radio%3a\($0)?") }) {
                log.append(action)
                break
            }
            state = "PLAYING"
            if source == queueURI {
                let place = current, elapsed = played
                open()
                // The same song goes on from where it was.
                if current == place { played = elapsed }
            }
            log.append(action)
            if lost != nil {
                afterAction?(self, action)
                throw URLError(.networkConnectionLost)
            }
        case "Pause": state = "PAUSED_PLAYBACK"; log.append(action)
        case "Stop": state = "STOPPED"; log.append(action)
        case "Next": track += 1; log.append(action)
        case "Previous": track -= 1; log.append(action)
        case "GetVolume": output = [("CurrentVolume", String(volume))]
        case "SetVolume": volume = try input.number("DesiredVolume"); log.append(action)
        case "SetRelativeVolume":
            guard let change = Int(try input.value("Adjustment")) else { return Self.fault(402) }
            volume = min(max(volume + change, 0), 100)
            output = [("NewVolume", String(volume))]
            log.append(action)
        case "GetGroupVolume": output = [("CurrentVolume", String(groupVolume))]
        case "SnapshotGroupVolume": log.append(action)
        case "SetGroupVolume": groupVolume = try input.number("DesiredVolume"); log.append(action)
        case "SetRelativeGroupVolume":
            guard let change = Int(try input.value("Adjustment")) else { return Self.fault(402) }
            groupVolume = min(max(groupVolume + change, 0), 100)
            output = [("NewVolume", String(groupVolume))]
            log.append(action)
        case "GetGroupMute": output = [("CurrentMute", groupMuted ? "1" : "0")]
        case "SetGroupMute": groupMuted = try input.value("DesiredMute") == "1"; log.append(action)
        default: throw SonosError("Unexpected action \(action)")
        }
        afterAction?(self, action)
        let fields = output.map { "<\($0.0)>\(Element.escaped($0.1))</\($0.0)>" }.joined()
        return (200, "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><\(action)Response>\(fields)</\(action)Response></s:Body></s:Envelope>")
    }

    fileprivate static func body(of request: URLRequest) -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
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
        // A request can outlast the test that made it. The household is kept for as long as one is open.
        guard let player, let household = player.household else {
            return client!.urlProtocol(self, didFailWithError: SonosError("Unregistered fixture"))
        }
        let request = request, body = FixturePlayer.body(of: request)
        let wait = player.wait(for: request)
        guard wait > 0 else { return answer(Result { try player.reply(to: request, body: body) }) }
        let thread = Thread.current
        DispatchQueue.global().asyncAfter(deadline: .now() + wait) {
            // A speaker finishes what it was asked even when the one who asked has stopped waiting.
            self.late = withExtendedLifetime(household) { Result { try player.reply(to: request, body: body) } }
            // URLProtocol answers on the thread that started loading, and not once stopped.
            self.perform(#selector(self.answerLate), on: thread, with: nil, waitUntilDone: false)
        }
    }

    private var stopped = false
    private var late: Result<(Int, String), Error>?

    @objc private func answerLate() {
        Self.lock.lock()
        let stopped = self.stopped
        Self.lock.unlock()
        if !stopped, let late { answer(late) }
    }

    private func answer(_ reply: Result<(Int, String), Error>) {
        switch reply {
        case .success(let (code, body)):
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let error): client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {
        Self.lock.lock()
        stopped = true
        Self.lock.unlock()
    }
}
