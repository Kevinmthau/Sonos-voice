import Foundation

/// The stream quality a speaker reports for the track it is playing, from its local control API.
public struct TrackQuality: Equatable, Sendable {
    public let bitDepth: Int?
    public let sampleRate: Int?
    public let lossless: Bool
    public let immersive: Bool

    public init(bitDepth: Int?, sampleRate: Int?, lossless: Bool, immersive: Bool) {
        self.bitDepth = bitDepth
        self.sampleRate = sampleRate
        self.lossless = lossless
        self.immersive = immersive
    }

    /// The format name: Dolby Atmos, Hi-Res Lossless, Lossless or Standard.
    public var label: String {
        if immersive { return "Dolby Atmos" }
        guard lossless else { return "Standard" }
        if (bitDepth ?? 0) > 16 || (sampleRate ?? 0) > 48_000 { return "Hi-Res Lossless" }
        return "Lossless"
    }

    /// Bit depth and sample rate, such as "24-bit/96 kHz", when the speaker reports them.
    public var detail: String? {
        guard let bitDepth, let sampleRate, bitDepth > 0, sampleRate > 0 else { return nil }
        let rate = Double(sampleRate) / 1000
        let kHz = rate.rounded() == rate ? String(Int(rate)) : String(format: "%.1f", rate)
        return "\(bitDepth)-bit/\(kHz) kHz"
    }

    /// Reads `currentItem.track.quality` from a `playbackMetadata` response. Nil when the track reports no quality,
    /// or when `trackURI` is given and the reported track is a different one, as happens while a track changes.
    static func parse(playbackMetadata data: Data, trackURI: String? = nil) -> TrackQuality? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let item = root["currentItem"] as? [String: Any], let track = item["track"] as? [String: Any],
              let quality = track["quality"] as? [String: Any] else { return nil }
        if let trackURI, let object = (track["id"] as? [String: Any])?["objectId"] as? String, !object.isEmpty,
           !(trackURI.removingPercentEncoding ?? trackURI).contains(object) { return nil }
        let lossless = quality["lossless"] as? Bool
        let immersive = quality["immersive"] as? Bool
        let bitDepth = quality["bitDepth"] as? Int
        let sampleRate = quality["sampleRate"] as? Int
        guard lossless != nil || immersive != nil || bitDepth != nil || sampleRate != nil else { return nil }
        return TrackQuality(bitDepth: bitDepth, sampleRate: sampleRate, lossless: lossless ?? false, immersive: immersive ?? false)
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
        guard let expected = certificateName(playerID: playerID) else { throw ProbeError("The speaker ID is invalid.") }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.port = 1443
        components.percentEncodedPath = "/api/v1/" + path
        guard let url = components.url else { throw ProbeError("The speaker address is invalid.") }
        var request = URLRequest(url: url)
        request.setValue(key, forHTTPHeaderField: "X-Sonos-Api-Key")
        let (data, response) = try await session.data(for: request, delegate: SpeakerTrust(expected: expected))
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ProbeError("The speaker's control API is unavailable.")
        }
        return data
    }
}

extension Speaker {
    /// The control API is reached on the real network only. A speaker built with an injected session,
    /// as tests do, has no port 1443 to ask.
    var reachesControlAPI: Bool { session === LocalHTTP.session }

    /// The quality of the track this coordinator's group is playing, or nil when the speaker does not report one.
    public func trackQuality(trackURI: String? = nil) async throws -> TrackQuality? {
        guard reachesControlAPI, let host = location.host, !host.isEmpty else { throw ProbeError("The speaker's control API is unavailable.") }
        let info = try await LocalControlAPI.get("players/local/info", host: host, playerID: id)
        guard let object = try JSONSerialization.jsonObject(with: info) as? [String: Any],
              object["playerId"] as? String == id, let groupID = object["groupId"] as? String,
              let encoded = groupID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) else {
            throw ProbeError("The speaker did not report its group.")
        }
        return TrackQuality.parse(playbackMetadata: try await LocalControlAPI.get("groups/\(encoded)/playbackMetadata", host: host, playerID: id),
                                 trackURI: trackURI)
    }
}
