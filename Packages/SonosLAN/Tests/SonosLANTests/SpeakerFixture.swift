import Foundation
@testable import SonosLAN

/// Simulates the advertised SOAP boundary so tests also check action names, arguments and response parsing.
final class SpeakerFixture {
    let host = UUID().uuidString.lowercased() + ".local"
    let playerID = "RINCON_FIXTURE01400"
    var titles = ["A", "B", "A", "D"]
    var revision = 17
    var mode = "SHUFFLE"
    var state = "STOPPED"
    var roomVolume = 21
    var groupVolume = 32
    var track = 2
    var elapsed = "0:00:07"
    var source: String
    var serviceID = "412"
    var omitApple = false
    var responseLimit = 2
    var changeRevisionOnPage = false
    var reportedCount: Int?
    var readOffsets: [Int] = []
    var mutations: [String] = []
    var loseResponseAfterMove = false
    var memberID: String?
    var loseAppendResponse = false
    let favoriteURI = "x-rincon-cpcontainer:saved%3aplaylist?sid=412&flags=7&sn=household"
    let favoriteMetadata = "<DIDL-Lite xmlns:upnp=\"urn:upnp\"><item><upnp:class>object.container.playlistContainer</upnp:class><desc>opaque-account-reference</desc></item></DIDL-Lite>"
    var resourceSID: [String: String] = [:]
    let lock = NSLock()

    init() { source = "x-rincon-queue:RINCON_FIXTURE01400#0" }

    var location: URL { URL(string: "http://\(host):1400/xml/device_description.xml")! }
    var topology: String {
        let extra = memberID.map { "<ZoneGroupMember UUID=\"\($0)\" ZoneName=\"Office\" Location=\"\(location)\"/>" } ?? ""
        return "<ZoneGroups><ZoneGroup ID=\"group\" Coordinator=\"\(playerID)\"><ZoneGroupMember UUID=\"\(playerID)\" ZoneName=\"Study\" Location=\"\(location)\"/>\(extra)</ZoneGroup></ZoneGroups>"
    }
    var group: RoomGroup { try! Speaker.parseGroups(topology)[0] }

    func connect() async throws -> Speaker {
        StubProtocol.register(self)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return try await Speaker.connect(location, session: URLSession(configuration: config))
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
            let actions = ["ReorderTracksInQueue", "Seek", "Play", "Pause", "Stop", "SetPlayMode", "AddURI", "Browse", "RemoveTrackRangeFromQueue", "SetAVTransportURI"]
            return (200, "<scpd><actionList>" + actions.map { "<action><name>\($0)</name></action>" }.joined() + "</actionList></scpd>")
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
            output = [("Track", String(track)), ("TrackURI", uri(title)), ("TrackMetaData", "<opaque/>"), ("RelTime", elapsed), ("TrackDuration", "0:03:00")]
        case "GetTransportInfo": output = [("CurrentTransportState", state)]
        case "GetTransportSettings": output = [("PlayMode", mode)]
        case "Browse" where request.url?.path == "/Queue":
            output = [("UpdateID", String(revision)), ("TotalMatches", String(titles.count))]
        case "Browse" where try input.value("ObjectID") == "FV:2":
            let item = "<item id=\"FV:2/7\"><title>Saved playlist</title><res>\(Element.escaped(favoriteURI))</res><resMD>\(Element.escaped(favoriteMetadata))</resMD></item>"
            output = [("Result", "<DIDL-Lite>\(item)</DIDL-Lite>"), ("UpdateID", "13"), ("TotalMatches", "1"), ("NumberReturned", "1")]
        case "AddURI":
            guard try input.number("QueueID") == 0, try input.number("UpdateID") == revision,
                  try input.value("EnqueuedURI") == favoriteURI, try input.value("EnqueuedURIMetaData") == favoriteMetadata else {
                throw ProbeError("Incorrect reference, metadata or revision")
            }
            let first = titles.count + 1
            titles.append(contentsOf: ["E", "F", "G"])
            mutations.append(action)
            revision += 1
            if loseAppendResponse { throw URLError(.networkConnectionLost) }
            output = [("FirstTrackNumberEnqueued", String(first)), ("NumTracksAdded", "3"), ("NewQueueLength", String(titles.count)), ("NewUpdateID", String(revision))]
        case "RemoveTrackRangeFromQueue":
            let start = try input.number("StartingIndex") - 1
            let count = try input.number("NumberOfTracks")
            guard try input.number("UpdateID") == revision, start >= 0, start + count == titles.count else { throw ProbeError("Unsafe remove") }
            mutations.append(action)
            titles.removeLast(count)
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
            let xml = "<DIDL-Lite xmlns:dc=\"urn:dc\" xmlns:r=\"urn:sonos\" xmlns:upnp=\"urn:upnp\">\(items.joined())</DIDL-Lite>"
            let version = revision + (changeRevisionOnPage && start > 0 ? 1 : 0)
            output = [("NumberReturned", String(reportedCount ?? items.count)), ("TotalMatches", String(titles.count)), ("UpdateID", String(version)), ("Result", xml)]
        case "ReorderTracksInQueue":
            guard try input.number("UpdateID") == revision, revision > 0,
                  try input.number("NumberOfTracks") == 1 else { throw ProbeError("Stale move") }
            let from = try input.number("StartingIndex") - 1
            let to = try input.number("InsertBefore") - 1
            guard titles.indices.contains(from), (0..<from).contains(to) else { throw ProbeError("Invalid move") }
            mutations.append(action)
            titles.insert(titles.remove(at: from), at: to)
            revision += 1
            if loseResponseAfterMove { loseResponseAfterMove = false; throw URLError(.networkConnectionLost) }
        case "GetVolume": output = [("CurrentVolume", String(roomVolume))]
        case "GetGroupVolume": output = [("CurrentVolume", String(groupVolume))]
        case "SetVolume":
            guard try input.value("Channel") == "Master" else { throw ProbeError("Invalid channel") }
            roomVolume = try input.number("DesiredVolume")
            mutations.append(action)
        case "SetGroupVolume":
            groupVolume = try input.number("DesiredVolume")
            mutations.append(action)
        case "SetAVTransportURI":
            source = try input.value("CurrentURI")
            mutations.append(action)
        case "SetPlayMode": mode = try input.value("NewPlayMode"); mutations.append(action)
        case "Seek":
            let target = try input.value("Target")
            if try input.value("Unit") == "TRACK_NR" { track = Int(target)!; elapsed = "0:00:00" } else { elapsed = target }
            mutations.append(action)
        case "Play": state = "PLAYING"; mutations.append(action)
        case "Pause": state = "PAUSED_PLAYBACK"; mutations.append(action)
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

    static func register(_ fixture: SpeakerFixture) {
        lock.lock()
        defer { lock.unlock() }
        fixtures[fixture.host] = fixture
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
