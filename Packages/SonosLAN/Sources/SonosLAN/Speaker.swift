import Foundation

public struct RoomMember: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let location: URL
    public let invisible: Bool

    public init(id: String, name: String, location: URL, invisible: Bool = false) {
        self.id = id
        self.name = name
        self.location = location
        self.invisible = invisible
    }
}

public struct RoomGroup: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let coordinator: RoomMember
    public let members: [RoomMember]

    public init(id: String, coordinator: RoomMember, members: [RoomMember]) {
        self.id = id
        self.coordinator = coordinator
        self.members = members
    }

    public var name: String { coordinator.name }
    /// The rooms a listener sees. Surrounds, subs and the second speaker of a stereo pair are hidden.
    public var rooms: [RoomMember] { members.filter { !$0.invisible } }
}

struct UPnPService: Sendable {
    let type: String
    let control: URL
}

/// Only a parsed UPnP fault is a definite response from the speaker.
struct SOAPFault: LocalizedError {
    let action: String
    let code: String
    let detail: String
    var errorDescription: String? { "\(action) failed (\(code)): \(detail)." }
}

public struct Speaker: Sendable {
    public let id: String
    let location: URL
    let services: [String: UPnPService]
    let session: URLSession

    public static func connect(_ location: URL, session: URLSession = LocalHTTP.session) async throws -> Speaker {
        let data = try await LocalHTTP.read(location, session: session)
        let root = try Element.parse(data)
        guard let device = root.child("device"),
              device.child("deviceType")?.text == "urn:schemas-upnp-org:device:ZonePlayer:1",
              let udn = device.child("UDN")?.text, udn.hasPrefix("uuid:RINCON_") else {
            throw SonosError("The address did not identify a Sonos ZonePlayer.")
        }

        var services: [String: UPnPService] = [:]
        for node in device.descendants("service") {
            let type = try node.value("serviceType")
            guard let name = type.split(separator: ":").dropLast().last else { continue }
            services[String(name)] = try UPnPService(type: type, control: LocalHTTP.endpoint(node.value("controlURL"), at: location))
        }
        return Speaker(id: String(udn.dropFirst(5)), location: location, services: services, session: session)
    }

    func soap(_ serviceName: String, _ action: String, _ arguments: [(String, String)] = []) async throws -> Element {
        guard let service = services[serviceName] else { throw SonosError("This speaker lacks \(serviceName).") }
        let fields = arguments.map { "<\($0.0)>\(Element.escaped($0.1))</\($0.0)>" }.joined()
        let envelope = """
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:\(action) xmlns:u="\(service.type)">\(fields)</u:\(action)></s:Body></s:Envelope>
        """
        var request = URLRequest(url: service.control)
        // The coordinator turns to Apple Music while these requests are open: for every song of a playlist it adds, or
        // for the one song it adds or plays.
        switch action {
        case "AddURIToQueue": request.timeoutInterval = 60
        case "AddMultipleURIsToQueue", "Play": request.timeoutInterval = 15
        default: break
        }
        request.httpMethod = "POST"
        request.httpBody = Data(envelope.utf8)
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(service.type)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        let body = try? Element.parse(data).child("Body")
        if let fault = body?.child("Fault") {
            let detail = fault.descendants("errorCode").first?.text ?? String(code)
            let message = fault.descendants("errorDescription").first?.text ?? "Action rejected"
            throw SOAPFault(action: action, code: detail, detail: message)
        }
        guard (200..<300).contains(code), let result = body?.child("\(action)Response") else {
            throw SonosError("Invalid \(action) response (HTTP \(code)).")
        }
        return result
    }

    func av(_ action: String, _ fields: [(String, String)] = []) async throws -> Element {
        try await soap("AVTransport", action, [("InstanceID", "0")] + fields)
    }

    /// The household's groups. While Sonos is regrouping rooms it can briefly report a group without its
    /// coordinator. Such a reading is taken again, and if Sonos still reports one, this throws, so a caller
    /// keeping track of the rooms keeps what it knew rather than losing the rooms of that group.
    public func groups() async throws -> [RoomGroup] {
        let reading = try await household()
        guard reading.complete else { throw Self.regrouping }
        return reading.groups
    }

    /// The household as `groups()` reads it, except that a group still reported without its coordinator
    /// is left out instead. `complete` is false when one was.
    func household() async throws -> (groups: [RoomGroup], complete: Bool) {
        var attempt = 0
        while true {
            let state = try await soap("ZoneGroupTopology", "GetZoneGroupState").value("ZoneGroupState")
            let reading = try Self.readGroups(state)
            attempt += 1
            if reading.complete || attempt == 4 { return reading }
            try await Task.sleep(for: .milliseconds(150))
        }
    }

    static func parseGroups(_ xml: String) throws -> [RoomGroup] { try readGroups(xml).groups }

    static func readGroups(_ xml: String) throws -> (groups: [RoomGroup], complete: Bool) {
        var complete = true
        let groups: [RoomGroup] = try Element.parse(xml).descendants("ZoneGroup").compactMap { group in
            guard let id = group.attributes["ID"], let coordinatorID = group.attributes["Coordinator"] else {
                throw SonosError("Incomplete Sonos group topology.")
            }
            let members: [RoomMember] = try group.children.filter { $0.localName == "ZoneGroupMember" }.map { node in
                guard let id = node.attributes["UUID"], let name = node.attributes["ZoneName"],
                      let raw = node.attributes["Location"], let location = URL(string: raw),
                      LocalHTTP.isSpeakerAddress(location) else { throw SonosError("Invalid room in topology.") }
                return RoomMember(id: id, name: name, location: location, invisible: node.attributes["Invisible"] == "1")
            }
            guard let coordinator = members.first(where: { $0.id == coordinatorID }) else {
                complete = false
                return nil
            }
            return RoomGroup(id: id, coordinator: coordinator, members: members)
        }
        return (groups.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }, complete)
    }
}

public enum LocalHTTP {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    public static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 90
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    static func isSpeakerAddress(_ url: URL) -> Bool {
        url.scheme == "http" && url.host?.isEmpty == false && url.user == nil && url.password == nil
    }

    static func endpoint(_ value: String, at location: URL) throws -> URL {
        guard !value.isEmpty, let url = URL(string: value, relativeTo: location)?.absoluteURL,
              isSpeakerAddress(url), url.host == location.host, url.port == location.port else {
            throw SonosError("The speaker advertised an invalid service address.")
        }
        return url
    }

    static func read(_ url: URL, session: URLSession) async throws -> Data {
        guard isSpeakerAddress(url) else { throw SonosError("Invalid speaker address.") }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw SonosError("The speaker description is unavailable.")
        }
        return data
    }
}
