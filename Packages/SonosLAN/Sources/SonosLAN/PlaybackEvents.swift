import Darwin
import Foundation
import Network

/// A foreground AVTransport subscription. Each notification invalidates cached state;
/// consumers read the current speaker state, which also handles coalesced or missed sequence numbers.
public actor PlaybackEvents {
    public nonisolated let updates: AsyncThrowingStream<UInt32, Error>
    private let continuation: AsyncThrowingStream<UInt32, Error>.Continuation
    private let receiver: EventReceiver
    private let url: URL
    private let session: URLSession
    private var sid: String?
    private var renewal: Task<Void, Never>?

    private init(player: Speaker, url: URL, address: String) throws {
        let (stream, continuation) = AsyncThrowingStream<UInt32, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        updates = stream
        self.continuation = continuation
        self.url = url
        session = player.session
        receiver = try EventReceiver(address: address) { continuation.yield($0) }
    }

    public static func subscribe(to player: Speaker) async throws -> PlaybackEvents {
        guard let url = player.services["AVTransport"]?.events, let host = url.host else {
            throw ProbeError("The speaker does not advertise transport events.")
        }
        let subscription = try PlaybackEvents(player: player, url: url, address: EventReceiver.localAddress(toward: host))
        do { try await subscription.start(); return subscription }
        catch { await subscription.close(); throw error }
    }

    private func start() async throws {
        let callback = try await receiver.start()
        let (id, seconds) = try await subscribe(headers: ["CALLBACK": "<\(callback)>", "NT": "upnp:event"])
        sid = id
        receiver.accept(subscriptionID: id)
        renew(in: seconds)
    }

    private func subscribe(headers: [String: String]) async throws -> (String, Int) {
        var request = URLRequest(url: url)
        request.httpMethod = "SUBSCRIBE"
        request.setValue("Second-300", forHTTPHeaderField: "TIMEOUT")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let id = http.value(forHTTPHeaderField: "SID"), !id.isEmpty else { throw ProbeError("Sonos declined the event subscription.") }
        let timeout = http.value(forHTTPHeaderField: "TIMEOUT")?.split(separator: "-").last.flatMap { Int($0) } ?? 300
        return (id, max(1, min(86400, timeout)))
    }

    private func renew(in seconds: Int) {
        renewal = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(seconds * 750)); try await self?.renewNow() }
            catch is CancellationError { return }
            catch { await self?.failed(error) }
        }
    }

    private func renewNow() async throws {
        guard let sid else { return }
        let (id, seconds) = try await subscribe(headers: ["SID": sid])
        guard self.sid != nil else { return }
        guard sid == id else { throw ProbeError("Sonos replaced the event subscription. Reconnect to the room.") }
        renew(in: seconds)
    }

    private func failed(_ error: Error) async {
        continuation.finish(throwing: error)
        await close()
    }

    public func close() async {
        renewal?.cancel()
        renewal = nil
        continuation.finish()
        receiver.stop()
        guard let sid else { return }
        self.sid = nil
        var request = URLRequest(url: url)
        request.httpMethod = "UNSUBSCRIBE"
        request.setValue(sid, forHTTPHeaderField: "SID")
        _ = try? await session.data(for: request)
    }
}

// All mutable listener and connection state is confined to queue.
private final class EventReceiver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "SonosLAN.events")
    private let listener: NWListener
    private let address: String
    private let path = "/notify/\(UUID().uuidString)"
    private let update: (UInt32) -> Void
    private var opening: CheckedContinuation<String, Error>?
    private var sid: String?
    private var earlyEvent: (id: String, sequence: UInt32)?
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    init(address: String, update: @escaping (UInt32) -> Void) throws {
        self.address = address
        self.update = update
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .init(address), port: .any)
        listener = try NWListener(using: parameters)
    }

    static func localAddress(toward host: String) throws -> String {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw ProbeError("Cannot determine the event callback interface.") }
        defer { close(fd) }
        var destination: UnsafeMutablePointer<addrinfo>?
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        guard getaddrinfo(host, "1400", &hints, &destination) == 0, let destination else { throw ProbeError("Cannot resolve the coordinator.") }
        defer { freeaddrinfo(destination) }
        guard connect(fd, destination.pointee.ai_addr, destination.pointee.ai_addrlen) == 0 else { throw ProbeError("No route to the speaker.") }
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &local) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard result == 0, inet_ntop(AF_INET, &local.sin_addr, &buffer, socklen_t(buffer.count)) != nil else {
            throw ProbeError("Cannot determine the event callback address.")
        }
        return String(cString: buffer)
    }

    func start() async throws -> String {
        try await withCheckedThrowingContinuation { c in
            queue.async { [self] in
                self.opening = c
                self.listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        if let port = self.listener.port { self.opening?.resume(returning: "http://\(self.address):\(port.rawValue)\(self.path)"); self.opening = nil }
                    case .failed(let error):
                        self.opening?.resume(throwing: error)
                        self.opening = nil
                    default: break
                    }
                }
                self.listener.newConnectionHandler = { [weak self] connection in self?.receive(connection) }
                self.listener.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + 5) {
                    self.opening?.resume(throwing: ProbeError("The event callback listener could not start."))
                    self.opening = nil
                }
            }
        }
    }

    func accept(subscriptionID: String) {
        queue.async {
            self.sid = subscriptionID
            if let early = self.earlyEvent, early.id == subscriptionID { self.update(early.sequence) }
            self.earlyEvent = nil
        }
    }

    func stop() {
        queue.async {
            self.listener.cancel()
            for connection in self.connections.values { connection.cancel() }
            self.connections.removeAll()
        }
    }

    private func receive(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { [weak self, weak connection] in
            connection?.cancel()
            self?.connections.removeValue(forKey: key)
        }
        func read(_ prior: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { [weak self] chunk, _, done, error in
                guard let self, error == nil, let chunk, !chunk.isEmpty else { connection.cancel(); return }
                let data = prior + chunk
                guard data.count <= 256 * 1024 else { connection.cancel(); return }
                guard let split = data.range(of: Data("\r\n\r\n".utf8)) else {
                    if !done && data.count <= 16 * 1024 { read(data) } else { connection.cancel() }
                    return
                }
                let lines = String(decoding: data[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    let pair = line.split(separator: ":", maxSplits: 1)
                    if pair.count == 2 { headers[pair[0].lowercased()] = pair[1].trimmingCharacters(in: .whitespaces) }
                }
                guard lines.first == "NOTIFY \(self.path) HTTP/1.1", headers["nt"] == "upnp:event",
                      headers["nts"] == "upnp:propchange", let id = headers["sid"],
                      self.sid == nil || self.sid == id, let sequence = headers["seq"].flatMap(UInt32.init),
                      let length = headers["content-length"].flatMap(Int.init), (1...256 * 1024).contains(length) else {
                    connection.cancel()
                    return
                }
                guard data.count - split.upperBound >= length else {
                    if done { connection.cancel() } else { read(data) }
                    return
                }
                if self.sid == nil { self.earlyEvent = (id, sequence) } else { self.update(sequence) }
                connection.send(content: Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), completion: .contentProcessed { _ in
                    self.connections.removeValue(forKey: key)
                    connection.cancel()
                })
            }
        }
        read(Data())
    }
}
