import Foundation

public struct RoomMember: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let location: URL
    public let invisible: Bool
}

public struct RoomGroup: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let coordinator: RoomMember
    public let members: [RoomMember]

    public var name: String { coordinator.name }
    public var roomNames: [String] { members.filter { !$0.invisible }.map(\.name).sorted() }

    func hasSamePlayers(as other: Self) -> Bool {
        coordinator.id == other.coordinator.id && Set(members.map(\.id)) == Set(other.members.map(\.id))
    }
}

struct UPnPService {
    let type: String
    let control: URL
    let description: URL
    let events: URL?
}

/// Only a parsed UPnP fault is a definite response from the speaker.
struct SOAPFault: LocalizedError {
    let action: String
    let code: String
    let detail: String
    var errorDescription: String? { "\(action) failed (\(code)): \(detail)." }
}

public struct Speaker {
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
            throw ProbeError("The address did not identify a Sonos ZonePlayer.")
        }

        var services: [String: UPnPService] = [:]
        for node in device.descendants("service") {
            let type = try node.value("serviceType")
            guard let name = type.split(separator: ":").dropLast().last else { continue }
            let service = try UPnPService(
                type: type,
                control: LocalHTTP.endpoint(node.value("controlURL"), at: location),
                description: LocalHTTP.endpoint(node.value("SCPDURL"), at: location),
                events: node.child("eventSubURL").flatMap { try? LocalHTTP.endpoint($0.text, at: location) }
            )
            services[String(name)] = service
        }
        return Speaker(id: String(udn.dropFirst(5)), location: location, services: services, session: session)
    }

    func soap(_ serviceName: String, _ action: String, _ arguments: [(String, String)] = []) async throws -> Element {
        guard let service = services[serviceName] else { throw ProbeError("This speaker lacks \(serviceName).") }
        let fields = arguments.map { "<\($0.0)>\(Element.escaped($0.1))</\($0.0)>" }.joined()
        let envelope = """
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:\(action) xmlns:u="\(service.type)">\(fields)</u:\(action)></s:Body></s:Envelope>
        """
        var request = URLRequest(url: service.control)
        // The coordinator resolves cloud tracks while the append request is open.
        if action == "AddMultipleURIsToQueue" || action == "AddURI" { request.timeoutInterval = 60 }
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
            throw ProbeError("Invalid \(action) response (HTTP \(code)).")
        }
        return result
    }

    func av(_ action: String, _ fields: [(String, String)] = []) async throws -> Element {
        try await soap("AVTransport", action, [("InstanceID", "0")] + fields)
    }

    public func groups() async throws -> [RoomGroup] {
        let state = try await soap("ZoneGroupTopology", "GetZoneGroupState").value("ZoneGroupState")
        return try Self.parseGroups(state)
    }

    static func parseGroups(_ xml: String) throws -> [RoomGroup] {
        try Element.parse(xml).descendants("ZoneGroup").compactMap { group in
            guard let id = group.attributes["ID"], let coordinatorID = group.attributes["Coordinator"] else {
                throw ProbeError("Incomplete Sonos group topology.")
            }
            let members: [RoomMember] = try group.children.filter { $0.localName == "ZoneGroupMember" }.map { node in
                guard let id = node.attributes["UUID"], let name = node.attributes["ZoneName"],
                      let raw = node.attributes["Location"], let location = URL(string: raw),
                      LocalHTTP.isSpeakerAddress(location) else { throw ProbeError("Invalid room in topology.") }
                return RoomMember(id: id, name: name, location: location, invisible: node.attributes["Invisible"] == "1")
            }
            guard let coordinator = members.first(where: { $0.id == coordinatorID }) else {
                throw ProbeError("The group coordinator is missing.")
            }
            return RoomGroup(id: id, coordinator: coordinator, members: members)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func appleServiceIDs() async throws -> Set<String> {
        let xml = try await soap("MusicServices", "ListAvailableServices").value("AvailableServiceDescriptorList")
        return Set(try Element.parse(xml).descendants("Service").compactMap { service in
            service.attributes["Name"]?.caseInsensitiveCompare("Apple Music") == .orderedSame
                ? service.attributes["Id"] : nil
        })
    }

    public func volume(group: Bool = false) async throws -> Int {
        if group {
            return try await soap("GroupRenderingControl", "GetGroupVolume", [("InstanceID", "0")]).number("CurrentVolume")
        }
        return try await soap("RenderingControl", "GetVolume", [("InstanceID", "0"), ("Channel", "Master")]).number("CurrentVolume")
    }

    func requireActions(_ actions: Set<String>, for serviceName: String) async throws {
        let available = try await advertisedActions(for: serviceName)
        let missing = actions.subtracting(available).sorted()
        guard missing.isEmpty else { throw ProbeError("The speaker does not advertise \(missing.joined(separator: ", ")).") }
    }

    func advertisedActions(for serviceName: String) async throws -> Set<String> {
        guard let service = services[serviceName] else { return [] }
        let data = try await LocalHTTP.read(service.description, session: session)
        return Set(try Element.parse(data).descendants("action").compactMap { $0.child("name")?.text })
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
            throw ProbeError("The speaker advertised an invalid service address.")
        }
        return url
    }

    static func read(_ url: URL, session: URLSession) async throws -> Data {
        guard isSpeakerAddress(url) else { throw ProbeError("Invalid speaker address.") }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ProbeError("The speaker description is unavailable.")
        }
        return data
    }
}
