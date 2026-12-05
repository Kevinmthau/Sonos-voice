import Foundation
import XCTest
@testable import SonosVoiceRemote

@MainActor
final class SonosAuthBrokerClientTests: XCTestCase {
    func testAuthorizationURLIncludesStateAndCallbackURL() throws {
        let client = makeClient()

        let url = try client.authorizationURL(state: "state-123")
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).compactMap { item in
            item.value.map { (item.name, $0) }
        })

        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "broker.test")
        XCTAssertEqual(components.path, "/sonos/oauth/start")
        XCTAssertEqual(query["state"], "state-123")
        XCTAssertEqual(query["callback_url"], "sonosvoiceremote://auth/sonos")
    }

    func testCallbackMatchingRequiresConfiguredPath() {
        let client = makeClient()

        XCTAssertTrue(client.canHandleAuthorizationCallback(URL(string: "sonosvoiceremote://auth/sonos?code=broker-code")!))
        XCTAssertFalse(client.canHandleAuthorizationCallback(URL(string: "sonosvoiceremote://auth/spotify?code=spotify-code")!))
        XCTAssertFalse(client.canHandleAuthorizationCallback(URL(string: "sonosvoiceremote://wrong/sonos?code=broker-code")!))
        XCTAssertFalse(client.canHandleAuthorizationCallback(URL(string: "otherapp://auth/sonos?code=broker-code")!))
    }

    func testCallbackExchangePostsCodeToBroker() async throws {
        let session = makeMockSession { request in
            XCTAssertEqual(request.url?.absoluteString, "https://broker.test/sonos/oauth/exchange")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")

            let body = try XCTUnwrap(request.testJSONBody)
            XCTAssertEqual(body["code"] as? String, "broker-code")
            XCTAssertEqual(body["state"] as? String, "state-123")
            XCTAssertEqual(body["callback_url"] as? String, "sonosvoiceremote://auth/sonos")

            return Self.response(
                request: request,
                statusCode: 200,
                body: #"{"access_token":"sonos-access","refresh_token":"sonos-refresh","expires_in":3600}"#
            )
        }
        let client = makeClient(session: session)

        let tokens = try await client.handleAuthorizationCallback(
            URL(string: "sonosvoiceremote://auth/sonos?code=broker-code&state=state-123")!,
            expectedState: "state-123"
        )

        XCTAssertEqual(tokens.accessToken, "sonos-access")
        XCTAssertEqual(tokens.refreshToken, "sonos-refresh")
        XCTAssertGreaterThan(try XCTUnwrap(tokens.expiresAt).timeIntervalSinceNow, 3500)
    }

    func testDeniedCallbackDoesNotCallBroker() async {
        let client = makeClient(session: makeUnexpectedSession())

        do {
            _ = try await client.handleAuthorizationCallback(
                URL(string: "sonosvoiceremote://auth/sonos?state=state-123&error=access_denied&error_description=Nope")!,
                expectedState: "state-123"
            )
            XCTFail("Expected authenticationRequired error.")
        } catch SonosControllerError.authenticationRequired(let message) {
            XCTAssertEqual(message, "Nope")
        } catch {
            XCTFail("Expected authenticationRequired error, got \(error).")
        }
    }

    func testStateMismatchDoesNotCallBroker() async {
        let client = makeClient(session: makeUnexpectedSession())

        do {
            _ = try await client.handleAuthorizationCallback(
                URL(string: "sonosvoiceremote://auth/sonos?code=broker-code&state=wrong-state")!,
                expectedState: "state-123"
            )
            XCTFail("Expected authenticationRequired error.")
        } catch SonosControllerError.authenticationRequired(let message) {
            XCTAssertEqual(message, "Sonos sign-in state did not match. Sign in again to continue.")
        } catch {
            XCTFail("Expected authenticationRequired error, got \(error).")
        }
    }

    func testRefreshFailureSurfacesBrokerMessage() async {
        let session = makeMockSession { request in
            XCTAssertEqual(request.url?.absoluteString, "https://broker.test/sonos/oauth/refresh")

            let body = try XCTUnwrap(request.testJSONBody)
            XCTAssertEqual(body["refresh_token"] as? String, "stale-refresh")

            return Self.response(
                request: request,
                statusCode: 401,
                body: #"{"message":"refresh token expired"}"#
            )
        }
        let client = makeClient(session: session)

        do {
            _ = try await client.refresh(refreshToken: "stale-refresh")
            XCTFail("Expected authenticationRequired error.")
        } catch SonosControllerError.authenticationRequired(let message) {
            XCTAssertEqual(message, "Sonos auth broker failed: refresh token expired")
        } catch {
            XCTFail("Expected authenticationRequired error, got \(error).")
        }
    }

    private func makeClient(session: URLSession = .shared) -> SonosAuthBrokerClient {
        SonosAuthBrokerClient(
            baseURL: URL(string: "https://broker.test")!,
            callbackURL: URL(string: "sonosvoiceremote://auth/sonos")!,
            session: session
        )
    }

    private func makeUnexpectedSession() -> URLSession {
        makeMockSession { request in
            XCTFail("Broker should not be called, got \(request).")
            return Self.response(request: request, statusCode: 500, body: "")
        }
    }

    private func makeMockSession(
        handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    ) -> URLSession {
        SonosBrokerMockURLProtocol.requestHandler = handler
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SonosBrokerMockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    nonisolated private static func response(
        request: URLRequest,
        statusCode: Int,
        body: String
    ) -> (HTTPURLResponse, Data) {
        (
            HTTPURLResponse(
                url: request.url!,
                statusCode: statusCode,
                httpVersion: nil,
                headerFields: nil
            )!,
            Data(body.utf8)
        )
    }
}

private final class SonosBrokerMockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var requestHandler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let requestHandler = Self.requestHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        do {
            let (response, data) = try requestHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() { }
}

private extension URLRequest {
    var testJSONBody: [String: Any]? {
        guard let data = testBodyData else {
            return nil
        }

        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private var testBodyData: Data? {
        if let httpBody {
            return httpBody
        }

        guard let httpBodyStream else {
            return nil
        }

        httpBodyStream.open()
        defer { httpBodyStream.close() }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while httpBodyStream.hasBytesAvailable {
            let count = httpBodyStream.read(&buffer, maxLength: buffer.count)
            if count <= 0 {
                break
            }
            data.append(buffer, count: count)
        }
        return data
    }
}

extension SonosAuthBrokerClientTests {
    func testRefreshKeepsExistingTokenWhenBrokerOmitsReplacement() async throws {
        let session = makeMockSession { request in
            Self.response(request: request, statusCode: 200, body: #"{"access_token":"fresh-test-access","expires_in":3600}"#)
        }
        let result = try await makeClient(session: session).refresh(refreshToken: "test-old-refresh")
        XCTAssertEqual(result.refreshToken, "test-old-refresh")
    }

    func testConcurrentRequestsShareAnExpiredTokenRefresh() async throws {
        let refreshed = expectation(description: "One refresh for both requests")
        refreshed.assertForOverFulfill = true
        let session = makeMockSession { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer new-access")
            return Self.response(request: request, statusCode: 200, body: #"{"households":[]}"#)
        }
        let store = SonosTokenStore(store: .init(service: "test.sonos-shared-refresh.\(UUID())"))
        defer { store.delete() }
        store.save(.init(accessToken: nil, refreshToken: "old-refresh", expiresAt: nil))
        let client = SonosHTTPClient(configuration: .fromAppConfiguration(), session: session, tokenStore: store) { token in
            XCTAssertEqual(token, "old-refresh")
            refreshed.fulfill()
            try await Task.sleep(for: .milliseconds(50))
            return StoredAuthTokens(accessToken: "new-access", refreshToken: "new-refresh", expiresAt: nil)
        }
        async let first: SonosAPIHouseholdsResponse = client.send(path: "households", method: "GET")
        async let second: SonosAPIHouseholdsResponse = client.send(path: "households", method: "GET")
        _ = try await (first, second)
        await fulfillment(of: [refreshed], timeout: 1)
        XCTAssertEqual(store.load()?.refreshToken, "new-refresh")
    }

    func testCompletedRefreshCannotRestoreTokensAfterDisconnect() async throws {
        let started = expectation(description: "Refresh started")
        let (release, signal) = AsyncStream<Void>.makeStream()
        let store = SonosTokenStore(store: .init(service: "test.sonos-late-refresh.\(UUID())"))
        defer { store.delete() }
        store.save(.init(accessToken: nil, refreshToken: "old-refresh", expiresAt: nil))
        let client = SonosHTTPClient(configuration: .fromAppConfiguration(), session: makeUnexpectedSession(), tokenStore: store) { _ in
            started.fulfill()
            for await _ in release { break }
            return StoredAuthTokens(accessToken: "late-access", refreshToken: "late-refresh", expiresAt: nil)
        }
        let pending = Task { () -> SonosAPIHouseholdsResponse in try await client.send(path: "households", method: "GET") }
        await fulfillment(of: [started], timeout: 2)
        await client.replaceTokens(with: nil)
        signal.finish()
        do {
            _ = try await pending.value
            XCTFail("The disconnected request continued")
        } catch is CancellationError { }
        XCTAssertNil(store.load())
    }
}

extension SonosAuthBrokerClientTests {
    func testExternalBrowserSignInConsumesStateOnceAndDisconnectInvalidatesIt() async throws {
        let exchanged = expectation(description: "One broker exchange")
        exchanged.assertForOverFulfill = true
        let session = makeMockSession { request in
            if request.url?.path.hasSuffix("/exchange") == true {
                exchanged.fulfill()
                return Self.response(request: request, statusCode: 200, body: #"{"access_token":"test-access","expires_in":3600}"#)
            }
            XCTAssertEqual(request.url?.path, "/households")
            return Self.response(request: request, statusCode: 200, body: #"{"households":[{"id":"test-household"}]}"#)
        }
        let store = SonosTokenStore(store: .init(service: "test.sonos-callback.\(UUID())"))
        defer { store.delete() }
        let controller = isolatedController(session: session, store: store)

        func callbackForNewSignIn() async throws -> URL {
            let issued = await controller.authorizationURL()
            let url = try XCTUnwrap(issued)
            let state = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value)
            return try XCTUnwrap(URL(string: "sonosvoiceremote://auth/sonos?code=test-code&state=\(state)"))
        }
        let first = try await callbackForNewSignIn()
        let result = try await controller.handleAuthorizationCallback(first)
        XCTAssertTrue(result.isReady)
        await fulfillment(of: [exchanged], timeout: 1)
        do {
            _ = try await controller.handleAuthorizationCallback(first)
            XCTFail("Completed sign-in was reused")
        } catch SonosControllerError.authenticationRequired { }

        let canceled = try await callbackForNewSignIn()
        _ = await controller.disconnect()
        do {
            _ = try await controller.handleAuthorizationCallback(canceled)
            XCTFail("Disconnected sign-in was accepted")
        } catch SonosControllerError.authenticationRequired { }
        XCTAssertNil(store.load())
    }

    func testCloudPlayEverywherePreservesSelectedRoomsMusic() async throws {
        let recorder = GroupContextRecorder()
        let session = makeMockSession { request in
            let body: String
            switch request.url?.path {
            case "/households":
                body = #"{"households":[{"id":"house"}]}"#
            case "/households/house/groups":
                let groups = recorder.context == nil
                    ? #"[{"id":"first","coordinatorId":"a","playerIds":["a"]},{"id":"chosen","coordinatorId":"b","playerIds":["b"]}]"#
                    : #"[{"id":"all","coordinatorId":"b","playerIds":["a","b"]}]"#
                body = #"{"players":[{"id":"a","name":"Bedroom"},{"id":"b","name":"Office"}],"groups":\#(groups)}"#
            case "/households/house/groups/createGroup":
                let context = try XCTUnwrap(request.testJSONBody?["musicContextGroupId"] as? String)
                recorder.set(context)
                body = "{}"
            case "/groups/all/playback/play": body = "{}"
            case "/players/a/playerVolume", "/players/b/playerVolume": body = #"{"volume":20}"#
            default:
                XCTFail("Unexpected route \(request.url?.path ?? "")")
                body = "{}"
            }
            return Self.response(request: request, statusCode: 200, body: body)
        }
        let store = SonosTokenStore(store: .init(service: "test.sonos-context.\(UUID())"))
        defer { store.delete() }
        store.save(.init(accessToken: "test", refreshToken: nil, expiresAt: nil))
        let controller = isolatedController(session: session, store: store)
        let room = SonosRoom(id: "b", name: "Office", playerID: "b", groupID: "stale", householdID: "house")
        let result = try await controller.playEverywhere(query: nil, from: room)
        XCTAssertEqual(recorder.context, "chosen")
        XCTAssertTrue(result.updatedRooms.allSatisfy { $0.groupID == "all" })
    }

    func testCloudTransportUsesCurrentGroupAndRejectsAChangedHousehold() async throws {
        let paused = expectation(description: "Paused the selected player's current group")
        let session = makeMockSession { request in
            let body: String
            switch request.url?.path {
            case "/households": body = #"{"households":[{"id":"house"}]}"#
            case "/households/house/groups":
                body = #"{"players":[{"id":"b","name":"Office"}],"groups":[{"id":"current","coordinatorId":"b","playerIds":["b"]}]}"#
            case "/players/b/playerVolume": body = #"{"volume":20}"#
            case "/groups/current/playback/pause":
                paused.fulfill()
                body = "{}"
            default:
                XCTFail("Unexpected route \(request.url?.path ?? "")")
                body = "{}"
            }
            return Self.response(request: request, statusCode: 200, body: body)
        }
        let store = SonosTokenStore(store: .init(service: "test.sonos-transport.\(UUID())"))
        defer { store.delete() }
        store.save(.init(accessToken: "test", refreshToken: nil, expiresAt: nil))
        let controller = isolatedController(session: session, store: store)
        let moved = SonosRoom(id: "b", name: "Office", playerID: "b", groupID: "stale", householdID: "house")
        _ = try await controller.pause(room: moved)
        await fulfillment(of: [paused], timeout: 1)
        let other = SonosRoom(id: "b", name: "Office", playerID: "b", groupID: "current", householdID: "other")
        do {
            _ = try await controller.pauseEverywhere(from: other)
            XCTFail("Paused a household other than the one selected")
        } catch SonosControllerError.roomNotFound { }
    }

    private func isolatedController(session: URLSession, store: SonosTokenStore) -> RealSonosController {
        let configuration = RealSonosConfiguration(controlBaseURL: URL(string: "https://control.test")!,
                                                   authBrokerBaseURL: URL(string: "https://broker.test")!,
                                                   iosCallbackURL: AppConfiguration.defaultSonosCallbackURL, selectedHouseholdID: nil)
        return RealSonosController(configuration: configuration, session: session,
                                   defaults: UserDefaults(suiteName: "review-tests.\(UUID())")!, tokenStore: store)
    }
}

private final class GroupContextRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    var context: String? { lock.withLock { value } }
    func set(_ context: String) { lock.withLock { value = context } }
}
