import Foundation
@testable import SonosLAN

/// Simulates the advertised SOAP boundary so tests also check action names, arguments and response parsing.
final class SpeakerFixture {
    let host = UUID().uuidString.lowercased() + ".local"
    let playerID: String
    let name: String
    var household: FixtureHousehold?
    var providesFavorite = true
    var expectedAppleID: String?
    var titles = ["A", "B", "A", "D"]
    var expandedPlaylistTitles = ["E", "F", "G"]
    var revision = 17
    var mode = "SHUFFLE"
    var state = "STOPPED"
    var roomVolume = 21
    var groupVolume = 32
    /// The next group-volume read fails once, then later reads succeed.
    var failGroupVolume = false
    var sourceAllowsSeek = true
    var transportActionsFault: String?
    var seekUnits: [String] = []
    var track = 2
    var elapsed = "0:00:07"
    /// Album art returned with the current track. Nil leaves the metadata without an art URI.
    var albumArtURI: String?
    /// Position reads to answer with the pre-seek time after the next seek.
    var stalePositionReads = 0
    private var heldElapsed: String?
    var source: String
    var modeOnSelectingSource: [String: String] = [:]
    var serviceID = "412"
    var omitApple = false
    var supportsMoveReceipts = false
    var editAfterReceiptedMove = false
    var entriesRead = 0
    var responseLimit = 2
    var changeRevisionOnPage = false
    var reportedCount: Int?
    var readOffsets: [Int] = []
    var mutations: [String] = []
    var loseResponseAfterMove = false
    var memberID: String?
    var loseAppendResponse = false
    var supportsQueueAppend = true
    var rejectedAppends: Set<String> = []
    var editOnRejection = false
    var appendRequests: [String] = []
    var trackBatchSizes: [Int] = []
    var rejectTrackBatch: Int?
    var maximumTrackBatchSize = 16
    var rejectFirstTrackBatch = false
    var temporaryQueueSongRejections = 0
    var editAfterCheckingRejectedSong = false
    private var editAfterNextQueueRead = false
    var listenerPauseDuringSecondBatch = false
    var stopWhenRemovingCurrentTrack = false
    var loseTrackBatchReply: Int?
    var substituteTrackInBatch: Int?
    var emptyTrackBatch: Int?
    var favoriteURI = "x-rincon-cpcontainer:saved%3aplaylist?sid=412&flags=7&sn=household"
    var favoriteClass = "object.container.playlistContainer"
    var favoriteDescriptor = "opaque-account-reference"
    var favoriteMetadata: String {
        "<DIDL-Lite xmlns:upnp=\"urn:upnp\"><item><upnp:class>\(favoriteClass)</upnp:class><desc>\(favoriteDescriptor)</desc></item></DIDL-Lite>"
    }
    var resourceSID: [String: String] = [:]
    let lock = NSLock()

    init(playerID: String = "RINCON_FIXTURE01400", name: String = "Study") {
        self.playerID = playerID
        self.name = name
        source = "x-rincon-queue:\(playerID)#0"
        StubProtocol.register(self)
    }

    var location: URL { URL(string: "http://\(host):1400/xml/device_description.xml")! }
    var topology: String {
        if let household { return household.topology }
        let extra = memberID.map { "<ZoneGroupMember UUID=\"\($0)\" ZoneName=\"Office\" Location=\"\(location)\"/>" } ?? ""
        return "<ZoneGroups><ZoneGroup ID=\"group\" Coordinator=\"\(playerID)\"><ZoneGroupMember UUID=\"\(playerID)\" ZoneName=\"\(name)\" Location=\"\(location)\"/>\(extra)</ZoneGroup></ZoneGroups>"
    }
    var group: RoomGroup { try! Speaker.parseGroups(topology)[0] }

    func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: config)
    }

    func connect() async throws -> Speaker {
        try await Speaker.connect(location, session: session())
    }

    /// Serves this speaker at another host so a topology can move it without dropping requests.
    func advertise(at host: String) {
        StubProtocol.register(self, host: host)
    }

    func uri(_ title: String) -> String {
        "x-sonos-http:song%3a\(title).mp4?sid=\(resourceSID[title] ?? serviceID)&flags=7&sn=fixture"
    }

    func reply(to request: URLRequest) throws -> (Int, String) {
        lock.lock()
        defer { lock.unlock() }
        let services = ["AVTransport", "ContentDirectory", "ZoneGroupTopology", "MusicServices", "RenderingControl", "GroupRenderingControl", "Queue"]
        if request.url!.path == location.path {
            let serviceList = services.map { "<service><serviceType>urn:schemas-upnp-org:service:\($0):1</serviceType><controlURL>/\($0)</controlURL><SCPDURL>/\($0).xml</SCPDURL></service>" }.joined()
            return (200, "<root><device><deviceType>urn:schemas-upnp-org:device:ZonePlayer:1</deviceType><UDN>uuid:\(playerID)</UDN><serviceList>\(serviceList)</serviceList></device></root>")
        }
        if request.url!.pathExtension == "xml" {
            var actions = ["ReorderTracksInQueue", "Seek", "Play", "Pause", "Stop", "SetPlayMode", "AddMultipleURIsToQueue", "Browse", "RemoveTrackRangeFromQueue", "SetAVTransportURI"]
            if supportsQueueAppend { actions.append("AddURI") }
            let advertised = actions + (supportsMoveReceipts ? ["ReorderTracks"] : [])
            return (200, "<scpd><actionList>" + advertised.map { "<action><name>\($0)</name></action>" }.joined() + "</actionList></scpd>")
        }
        let header = request.value(forHTTPHeaderField: "SOAPACTION") ?? ""
        let action = String(header.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).split(separator: "#").last ?? "")
        let body: Data
        if let data = request.httpBody { body = data } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var bytes = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = stream.read(&bytes, maxLength: bytes.count)
                if n <= 0 { break }
                data.append(contentsOf: bytes.prefix(n))
            }
            body = data
        } else { throw ProbeError("Missing SOAP request body") }
        let input = try Element.parse(body).descendants(action).first!
        var output: [(String, String)] = []
        switch action {
        case "GetZoneGroupState": output = [("ZoneGroupState", topology)]
        case "ListAvailableServices":
            output = [("AvailableServiceDescriptorList", "<Services>\(omitApple ? "" : "<Service Id=\"\(serviceID)\" Name=\"Apple Music\"/>")</Services>")]
        case "GetMediaInfo": output = [("CurrentURI", source), ("CurrentURIMetaData", "")]
        case "GetPositionInfo":
            let title = titles.indices.contains(track - 1) ? titles[track - 1] : ""
            let currentURI = source.hasPrefix("http") ? source : uri(title)
            let metadata = albumArtURI.map { "<DIDL-Lite xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\"><item><upnp:albumArtURI>\(Element.escaped($0))</upnp:albumArtURI></item></DIDL-Lite>" } ?? "<opaque/>"
            let shownElapsed: String
            if stalePositionReads > 0, let heldElapsed {
                shownElapsed = heldElapsed
                stalePositionReads -= 1
                if stalePositionReads == 0 { self.heldElapsed = nil }
            } else {
                shownElapsed = elapsed
            }
            output = [("Track", String(track)), ("TrackURI", currentURI), ("TrackMetaData", metadata), ("RelTime", shownElapsed), ("TrackDuration", "0:03:00")]
        case "GetCurrentTransportActions":
            if let code = transportActionsFault {
                return (500, "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><s:Fault><detail><UPnPError><errorCode>\(code)</errorCode></UPnPError></detail></s:Fault></s:Body></s:Envelope>")
            }
            let actions = sourceAllowsSeek ? "Play, Pause, X_DLNA_SeekTime, Next, X_DLNA_SeekTrackNr" : "Play, Next, X_DLNA_SeekTrackNr"
            output = [("Actions", actions)]
        case "GetTransportInfo": output = [("CurrentTransportState", state)]
        case "GetTransportSettings": output = [("PlayMode", mode)]
        case "Browse" where request.url?.path == "/Queue":
            output = [("UpdateID", String(revision)), ("TotalMatches", String(titles.count))]
        case "Browse" where try input.value("ObjectID") == "FV:2":
            let item = "<item id=\"FV:2/7\"><title>Saved playlist</title><res>\(Element.escaped(favoriteURI))</res><resMD>\(Element.escaped(favoriteMetadata))</resMD></item>"
            output = [("Result", "<DIDL-Lite>\(providesFavorite ? item : "")</DIDL-Lite>"), ("UpdateID", "13"),
                      ("TotalMatches", providesFavorite ? "1" : "0"), ("NumberReturned", providesFavorite ? "1" : "0")]
        case "AddMultipleURIsToQueue" where input.child("EnqueuedURIs")?.text.hasPrefix("x-sonos-http:") == true,
             "AddURI" where input.child("EnqueuedURI")?.text.hasPrefix("x-sonos-http:") == true:
            let batch = action == "AddMultipleURIsToQueue"
            let count = try batch ? input.number("NumberOfURIs") : 1
            let uris = try input.value(batch ? "EnqueuedURIs" : "EnqueuedURI").split(separator: " ")
            let documents = try Element.parse("<documents>" + input.value(batch ? "EnqueuedURIsMetaData" : "EnqueuedURIMetaData") + "</documents>").children
            guard (1...16).contains(count), count == uris.count, count == documents.count,
                  try input.number("UpdateID") == revision, try input.number(batch ? "InstanceID" : "QueueID") == 0 else {
                throw ProbeError("Invalid song batch")
            }
            trackBatchSizes.append(count)
            let temporary = !batch && temporaryQueueSongRejections > 0
            if temporary {
                temporaryQueueSongRejections -= 1
                editAfterNextQueueRead = editAfterCheckingRejectedSong
            }
            if temporary || (batch && count > maximumTrackBatchSize) || (rejectFirstTrackBatch && trackBatchSizes.count == 1) ||
                rejectTrackBatch.map({ trackBatchSizes.count >= $0 }) == true {
                return (500, "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><s:Fault><detail><UPnPError><errorCode>800</errorCode></UPnPError></detail></s:Fault></s:Body></s:Envelope>")
            }
            let first = titles.count + 1
            for (uri, doc) in zip(uris, documents) {
                let u = URLComponents(string: String(uri))!
                let id = u.path.split(separator: ":")
                guard id.count == 2, u.queryItems?.contains(URLQueryItem(name: "sid", value: serviceID)) == true,
                      u.queryItems?.contains(URLQueryItem(name: "sn", value: "household")) == true,
                      u.queryItems?.contains(URLQueryItem(name: "flags", value: "8232")) == true,
                      doc.descendants("desc").first?.text == "opaque-account-reference" else { throw ProbeError("Wrong track context") }
                if trackBatchSizes.count != emptyTrackBatch { titles.append(String(id[1].dropLast(4))) }
            }
            if trackBatchSizes.count == substituteTrackInBatch { titles[titles.count - 1] = "unexpected" }
            if trackBatchSizes.count == 2, listenerPauseDuringSecondBatch {
                track += 1
                elapsed = "0:00:11"
                state = "PAUSED_PLAYBACK"
            }
            mutations.append(action)
            revision += 1
            if trackBatchSizes.count == loseTrackBatchReply { throw URLError(.networkConnectionLost) }
            output = [("FirstTrackNumberEnqueued", String(first)), ("NumTracksAdded", String(titles.count + 1 - first)),
                      ("NewQueueLength", String(titles.count)), ("NewUpdateID", String(revision))]
        case "AddURI", "AddMultipleURIsToQueue":
            appendRequests.append(action)
            let queueService = action == "AddURI"
            let batch = action == "AddMultipleURIsToQueue"
            guard try input.number(queueService ? "QueueID" : "InstanceID") == 0,
                  try input.number("DesiredFirstTrackNumberEnqueued") == 0,
                  try input.number("EnqueueAsNext") == 0 else { throw ProbeError("Invalid append arguments") }
            guard try input.number("UpdateID") == revision else { throw ProbeError("Stale append") }
            if batch {
                guard try input.number("NumberOfURIs") == 1, try input.value("ContainerURI").isEmpty,
                      try input.value("ContainerMetaData").isEmpty else { throw ProbeError("Invalid AVTransport append") }
            }
            if source != "x-rincon-queue:\(playerID)#0" || rejectedAppends.contains(action) {
                if editOnRejection { titles.append("Outside edit"); revision += 1 }
                return (500, "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><s:Fault><detail><UPnPError><errorCode>800</errorCode></UPnPError></detail></s:Fault></s:Body></s:Envelope>")
            }
            let uri = try input.value(batch ? "EnqueuedURIs" : "EnqueuedURI")
            let metadata = try input.value(batch ? "EnqueuedURIsMetaData" : "EnqueuedURIMetaData")
            if let expectedAppleID {
                let type = expectedAppleID.hasPrefix("p.") ? "libraryplaylist" : "playlist"
                let object = "1006206c\(type)%3a\(expectedAppleID)"
                let didl = try Element.parse(metadata)
                let account = providesFavorite ? "opaque-account-reference" : "SA_RINCON105479_X_#Svc105479-0-Token"
                let query = providesFavorite ? "?sid=412&flags=7&sn=household" : ""
                guard uri == "x-rincon-cpcontainer:" + object + query, didl.descendants("item").first?.attributes["id"] == object,
                      didl.descendants("desc").first?.text == account else { throw ProbeError("Incorrect native playlist reference") }
            } else if !providesFavorite || uri != favoriteURI || metadata != favoriteMetadata {
                throw ProbeError("Incorrect favorite reference")
            }
            let first = titles.count + 1
            titles.append(contentsOf: expandedPlaylistTitles)
            mutations.append(action)
            revision += 1
            if loseAppendResponse { throw URLError(.networkConnectionLost) }
            output = [("FirstTrackNumberEnqueued", String(first)), ("NumTracksAdded", String(expandedPlaylistTitles.count)), ("NewQueueLength", String(titles.count))]
            output.append(("NewUpdateID", String(revision)))
        case "RemoveTrackRangeFromQueue":
            let start = try input.number("StartingIndex") - 1
            let count = try input.number("NumberOfTracks")
            // Only the appended tail, or with Sonos shuffle everything before the new playlist, is removed.
            guard try input.number("UpdateID") == revision, start >= 0, start + count == titles.count || (start == 0 && count < titles.count) else { throw ProbeError("Unsafe remove") }
            mutations.append(action)
            if stopWhenRemovingCurrentTrack, track > start { state = "STOPPED" }
            titles.removeSubrange(start..<(start + count))
            revision += 1
            output = [("NewUpdateID", String(revision))]
        case "Browse":
            guard try input.value("Filter") == "*", try input.value("BrowseFlag") == "BrowseDirectChildren" else { throw ProbeError("Wrong Browse arguments") }
            let start = try input.number("StartingIndex")
            readOffsets.append(start)
            let count = min(responseLimit, try input.number("RequestedCount"))
            let items = titles.dropFirst(start).prefix(count).enumerated().map { offset, title in
                "<item id=\"Q:0/\(start + offset + 1)\" parentID=\"Q:0\"><res protocolInfo=\"x-sonos:*:*:*\">\(Element.escaped(uri(title)))</res><dc:title>\(title)</dc:title><upnp:class>object.item.audioItem.musicTrack</upnp:class><r:opaque extra=\"x\">a&amp;b</r:opaque></item>"
            }
            entriesRead += items.count
            let xml = "<DIDL-Lite xmlns:dc=\"urn:dc\" xmlns:r=\"urn:sonos\" xmlns:upnp=\"urn:upnp\">\(items.joined())</DIDL-Lite>"
            let version = revision + (changeRevisionOnPage && start > 0 ? 1 : 0)
            output = [("NumberReturned", String(reportedCount ?? items.count)), ("TotalMatches", String(titles.count)), ("UpdateID", String(version)), ("Result", xml)]
            if editAfterNextQueueRead, start + items.count == titles.count {
                editAfterNextQueueRead = false
                titles.append("Outside edit")
                revision += 1
            }
        case "ReorderTracksInQueue", "ReorderTracks":
            guard try input.number("UpdateID") == revision, revision > 0,
                  try input.number("NumberOfTracks") > 0 else { throw ProbeError("Stale move") }
            let from = try input.number("StartingIndex") - 1
            let to = try input.number("InsertBefore") - 1
            guard titles.indices.contains(from), (0..<from).contains(to) else { throw ProbeError("Invalid move") }
            let count = try input.number("NumberOfTracks")
            guard from + count <= titles.count else { throw ProbeError("Invalid move range") }
            let block = Array(titles[from..<(from + count)])
            mutations.append(action)
            titles.removeSubrange(from..<(from + count))
            titles.insert(contentsOf: block, at: to)
            revision += 1
            if action == "ReorderTracks" {
                output = [("NewUpdateID", String(revision))]
                if editAfterReceiptedMove { titles.swapAt(titles.count - 1, titles.count - 2); revision += 1 }
            }
            if loseResponseAfterMove { loseResponseAfterMove = false; throw URLError(.networkConnectionLost) }
        case "GetVolume": output = [("CurrentVolume", String(roomVolume))]
        case "GetGroupVolume":
            if failGroupVolume {
                failGroupVolume = false
                return (500, "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><s:Fault><detail><UPnPError><errorCode>800</errorCode></UPnPError></detail></s:Fault></s:Body></s:Envelope>")
            }
            output = [("CurrentVolume", String(groupVolume))]
        case "SetVolume":
            guard try input.value("Channel") == "Master" else { throw ProbeError("Invalid channel") }
            roomVolume = try input.number("DesiredVolume")
            mutations.append(action)
        case "SetGroupVolume":
            groupVolume = try input.number("DesiredVolume")
            mutations.append(action)
        case "BecomeCoordinatorOfStandaloneGroup":
            try household?.move(playerID, to: nil)
            mutations.append(action)
        case "SetAVTransportURI":
            source = try input.value("CurrentURI")
            if source.hasPrefix("http") { track = 1; elapsed = "0:00:00"; state = "STOPPED" }
            if let newMode = modeOnSelectingSource[source] { mode = newMode }
            if source.hasPrefix("x-sonos-htastream:") { state = "PLAYING" }
            if source.hasPrefix("x-rincon:") { try household?.move(playerID, to: String(source.dropFirst("x-rincon:".count))) }
            mutations.append(action)
        case "SetPlayMode": mode = try input.value("NewPlayMode"); mutations.append(action)
        case "Seek":
            let target = try input.value("Target")
            seekUnits.append(try input.value("Unit"))
            if try input.value("Unit") == "TRACK_NR" {
                track = Int(target)!
                elapsed = "0:00:00"
            } else {
                if stalePositionReads > 0 { heldElapsed = elapsed }
                elapsed = target
            }
            mutations.append(action)
        case "Play": state = "PLAYING"; mutations.append(action)
        case "Pause":
            guard state == "PLAYING" else { throw ProbeError("Cannot pause from \(state)") }
            state = "PAUSED_PLAYBACK"
            mutations.append(action)
        case "Stop": state = "STOPPED"; mutations.append(action)
        default: throw ProbeError("Unexpected action \(action)")
        }
        let fields = output.map { "<\($0.0)>\(Element.escaped($0.1))</\($0.0)>" }.joined()
        return (200, "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><\(action)Response>\(fields)</\(action)Response></s:Body></s:Envelope>")
    }
}

private final class StubProtocol: URLProtocol {
    private static var fixtures: [String: SpeakerFixture] = [:]
    private static let lock = NSLock()

    static func register(_ fixture: SpeakerFixture, host: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        fixtures[host ?? fixture.host] = fixture
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let fixture = Self.fixtures[request.url!.host!]
        Self.lock.unlock()
        do {
            guard let fixture else { throw ProbeError("Unregistered fixture") }
            let (code, body) = try fixture.reply(to: request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

/// A shared topology response for multiple independently addressable mock speakers.
final class FixtureHousehold {
    private var groups: [[RoomMember]]
    private let lock = NSLock()

    init(_ fixtures: [[SpeakerFixture]]) {
        groups = fixtures.map { group in group.map { RoomMember(id: $0.playerID, name: $0.name, location: $0.location, invisible: false) } }
        for fixture in fixtures.flatMap({ $0 }) { fixture.household = self }
    }

    var topology: String {
        lock.lock()
        defer { lock.unlock() }
        let xml = groups.map { group in
            let leader = group[0].id
            let members = group.map { "<ZoneGroupMember UUID=\"\($0.id)\" ZoneName=\"\($0.name)\" Location=\"\($0.location)\"/>" }.joined()
            return "<ZoneGroup ID=\"group-\(leader)\" Coordinator=\"\(leader)\">\(members)</ZoneGroup>"
        }.joined()
        return "<ZoneGroups>\(xml)</ZoneGroups>"
    }

    func move(_ id: String, to coordinator: String?) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let source = groups.firstIndex(where: { $0.contains { $0.id == id } }),
              let index = groups[source].firstIndex(where: { $0.id == id }) else { throw ProbeError("Unknown fixture player") }
        let member = groups[source].remove(at: index)
        groups.removeAll(where: \.isEmpty)
        if let coordinator {
            guard let target = groups.firstIndex(where: { $0.first?.id == coordinator }) else { throw ProbeError("Unknown fixture coordinator") }
            groups[target].append(member)
        } else { groups.append([member]) }
    }

    func drop(_ id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let source = groups.firstIndex(where: { $0.contains { $0.id == id } }),
              let index = groups[source].firstIndex(where: { $0.id == id }) else { throw ProbeError("Unknown fixture player") }
        groups[source].remove(at: index)
        groups.removeAll(where: \.isEmpty)
    }

    func relocate(_ id: String, to location: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        for index in groups.indices {
            guard let member = groups[index].firstIndex(where: { $0.id == id }) else { continue }
            let current = groups[index][member]
            groups[index][member] = RoomMember(id: current.id, name: current.name, location: location, invisible: current.invisible)
            return
        }
        throw ProbeError("Unknown fixture player")
    }
}
