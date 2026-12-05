import Darwin
import Foundation

public enum Discovery {
    public static func address(_ host: String) throws -> URL {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var ipv4 = in_addr()
        let isLocalName = host.hasSuffix(".local") || host.hasSuffix(".local.")
        guard !host.isEmpty, !host.contains(where: { "/@:?#".contains($0) }),
              inet_pton(AF_INET, host, &ipv4) == 1 || isLocalName,
              let url = URL(string: "http://\(host):1400/xml/device_description.xml") else {
            throw ProbeError("Enter a speaker's IPv4 address or .local hostname.")
        }
        return url
    }

    public static func coordinator(for group: RoomGroup, seed: URL? = nil, session: URLSession = LocalHTTP.session) async throws -> Speaker {
        if seed == nil, let speaker = try? await Speaker.connect(group.coordinator.location, session: session), speaker.id == group.coordinator.id {
            return speaker
        }
        let found = try await households(seed: seed, session: session).flatMap { $0 }
        guard let current = found.first(where: { $0.hasSamePlayers(as: group) }) else {
            throw ProbeError("The original group and coordinator are unavailable. Inspect the rooms again.")
        }
        let speaker = try await Speaker.connect(current.coordinator.location, session: session)
        guard speaker.id == group.coordinator.id else { throw ProbeError("The original coordinator changed address.") }
        return speaker
    }

    /// Each successfully described seed supplies its whole household. A sleeping member can fail independently.
    public static func groups(seed: URL? = nil) async throws -> [RoomGroup] {
        try await households(seed: seed).flatMap { $0 }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func households(seed: URL? = nil, session: URLSession = LocalHTTP.session) async throws -> [[RoomGroup]] {
        let locations: [URL]
        if let seed { locations = [seed] } else {
            #if os(iOS)
            locations = try await BonjourDiscovery().locate()
            #else
            locations = try await Task.detached { try ssdp() }.value
            #endif
        }
        guard !locations.isEmpty else {
            throw ProbeError("No Sonos speakers replied. Check Wi-Fi and Local Network access, or enter a speaker address.")
        }
        // Process each household once where possible. Keep trying other responders when a seed is offline.
        var households: [[RoomGroup]] = []
        var members = Set<String>()
        var lastError: Error?
        for location in locations {
            if members.contains(location.absoluteString) { continue }
            do {
                let speaker = try await Speaker.connect(location, session: session)
                let found = try await speaker.groups()
                guard !found.isEmpty, !households.contains(where: { $0.contains { $0.members.contains { $0.id == speaker.id } } }) else { continue }
                households.append(found)
                for group in found { members.formUnion(group.members.map { $0.location.absoluteString }) }
            } catch { lastError = error }
        }
        if households.isEmpty { throw lastError ?? ProbeError("Sonos returned no groups.") }
        return households
    }

    #if os(macOS)
    static func ssdp() throws -> [URL] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw ProbeError("Could not open an SSDP discovery socket.") }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(1900).bigEndian
        inet_pton(AF_INET, "239.255.255.250", &address.sin_addr)
        let request = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: urn:schemas-upnp-org:device:ZonePlayer:1\r\n\r\n"
        let bytes = Array(request.utf8)
        for _ in 0..<2 {
            let sent = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard sent == bytes.count else { throw ProbeError("SSDP discovery failed. Check Local Network access or supply --speaker.") }
        }
        var urls = Set<URL>()
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let deadline = ProcessInfo.processInfo.systemUptime + 2.5
        var buffer = [UInt8](repeating: 0, count: 8192)
        while ProcessInfo.processInfo.systemUptime < deadline {
            guard poll(&descriptor, 1, 150) > 0 else { continue }
            var sender = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &sender) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buffer, buffer.count, 0, $0, &length)
                }
            }
            guard count > 0 else { continue }
            let packet = String(decoding: buffer.prefix(count), as: UTF8.self)
            var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sender.sin_addr, &host, socklen_t(host.count)) != nil else { continue }
            if let url = responseLocation(packet, sender: String(cString: host)) { urls.insert(url) }
        }
        return urls.sorted { $0.absoluteString < $1.absoluteString }
    }
    #endif

    static func responseLocation(_ packet: String, sender: String) -> URL? {
        let lines = packet.components(separatedBy: "\r\n")
        guard lines.first?.uppercased().hasPrefix("HTTP/1.1 200 ") == true else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1)
            if pair.count == 2 { headers[pair[0].lowercased()] = pair[1].trimmingCharacters(in: .whitespaces) }
        }
        guard headers["st"]?.lowercased() == "urn:schemas-upnp-org:device:zoneplayer:1",
              let location = headers["location"].flatMap(URL.init(string:)), location.host == sender,
              LocalHTTP.isSpeakerAddress(location) else { return nil }
        return location
    }
}

#if os(iOS)
/// Browsing the declared Bonjour service works on iOS without a raw multicast entitlement.
/// The advertised service can use a different port. Validate the ZonePlayer description on port 1400.
@MainActor
private final class BonjourDiscovery: NSObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var resolving: [NetService] = []
    private var locations = Set<URL>()
    private var result: CheckedContinuation<[URL], Error>?

    func locate() async throws -> [URL] {
        try await withCheckedThrowingContinuation { continuation in
            result = continuation
            browser.delegate = self
            browser.searchForServices(ofType: "_sonos._tcp.", inDomain: "local.")
            Task {
                try? await Task.sleep(for: .seconds(3))
                finish(.success(Array(locations)))
            }
        }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        resolving.append(service)
        service.delegate = self
        service.resolve(withTimeout: 2)
    }

    func netServiceDidResolveAddress(_ service: NetService) {
        // Use the IPv4 endpoint also reported in group topology to deduplicate discovery responses.
        for data in service.addresses ?? [] where data.count >= MemoryLayout<sockaddr_in>.size {
            var addr = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
            guard addr.sin_family == AF_INET else { continue }
            var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr.sin_addr, &host, socklen_t(host.count)) != nil else { continue }
            if let url = try? Discovery.address(String(cString: host)) { locations.insert(url); return }
        }
        if let host = service.hostName, let url = try? Discovery.address(host) { locations.insert(url) }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        finish(.failure(ProbeError("Bonjour discovery failed. Allow Local Network access in Settings or enter a speaker address.")))
    }

    private func finish(_ outcome: Result<[URL], Error>) {
        guard let result else { return }
        self.result = nil
        browser.stop()
        resolving.forEach { $0.stop() }
        result.resume(with: outcome)
    }
}
#endif
