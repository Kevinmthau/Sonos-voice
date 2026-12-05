import Foundation

struct RealSonosConfiguration: Sendable {
    let controlBaseURL: URL
    let authBrokerBaseURL: URL?
    let iosCallbackURL: URL
    let selectedHouseholdID: String?

    static func fromAppConfiguration(_ appConfiguration: AppConfiguration = .fromBundle()) -> RealSonosConfiguration {
        return RealSonosConfiguration(
            controlBaseURL: appConfiguration.sonosControlBaseURL,
            authBrokerBaseURL: appConfiguration.sonosAuthBrokerBaseURL,
            iosCallbackURL: appConfiguration.sonosCallbackURL,
            selectedHouseholdID: nil
        )
    }

    var configurationMessage: String? {
        guard controlBaseURL.scheme != nil else {
            return "SonosControlBaseURL is invalid."
        }

        guard iosCallbackURL.scheme != nil else {
            return "SonosCallbackURL is invalid."
        }

        if let authBrokerBaseURL, authBrokerBaseURL.scheme == nil {
            return "SonosAuthBrokerBaseURL is invalid."
        }

        return nil
    }

    var authenticationMessage: String {
        "Sign in to Sonos with the configured auth broker before controlling rooms."
    }

    var iosCallbackScheme: String? {
        iosCallbackURL.scheme
    }
}

@MainActor
final class RealSonosController: SonosControlling {
    private let configuration: RealSonosConfiguration
    private let httpClient: SonosHTTPClient
    private let authBrokerClient: any SonosAuthBrokerClienting
    private var authorizationGeneration = UUID()
    private var externalAuthorizationState: String?
    private let topologyService: SonosTopologyService
    private let commandService: SonosCommandService

    init(
        configuration: RealSonosConfiguration = .fromAppConfiguration(),
        session: URLSession = .shared,
        defaults: UserDefaults = .standard,
        tokenStore: SonosTokenStore = SonosTokenStore(),
        authBrokerClient: (any SonosAuthBrokerClienting)? = nil
    ) {
        let resolvedAuthBrokerClient = authBrokerClient ?? SonosAuthBrokerClient(
            baseURL: configuration.authBrokerBaseURL,
            callbackURL: configuration.iosCallbackURL,
            session: session
        )
        let httpClient = SonosHTTPClient(
            configuration: configuration,
            session: session,
            tokenStore: tokenStore,
            refreshTokens: { refreshToken in
                try await resolvedAuthBrokerClient.refresh(refreshToken: refreshToken)
            }
        )
        let topologyService = SonosTopologyService(
            configuration: configuration,
            httpClient: httpClient,
            defaults: defaults
        )

        self.configuration = configuration
        self.httpClient = httpClient
        self.authBrokerClient = resolvedAuthBrokerClient
        self.topologyService = topologyService
        self.commandService = SonosCommandService(httpClient: httpClient, topologyService: topologyService)
    }

    func connectionState() async -> SonosConnectionState {
        if let configurationMessage = configuration.configurationMessage {
            return .configurationRequired(configurationMessage)
        }

        do {
            let households = try await topologyService.fetchHouseholds()
            let selectedHouseholdID = topologyService.resolveSelectedHouseholdID(from: households)
            return .ready(
                detail: "Connected to Sonos Control API.",
                households: households,
                selectedHouseholdID: selectedHouseholdID
            )
        } catch let error as SonosControllerError {
            switch error {
            case .notConfigured(let detail):
                return .configurationRequired(detail)
            case .authenticationRequired(let detail):
                return .authenticationRequired(detail)
            default:
                return .unavailable(
                    error.localizedDescription,
                    households: topologyService.cachedHouseholds,
                    selectedHouseholdID: topologyService.persistedSelectedHouseholdID()
                )
            }
        } catch {
            return .unavailable(
                error.localizedDescription,
                households: topologyService.cachedHouseholds,
                selectedHouseholdID: topologyService.persistedSelectedHouseholdID()
            )
        }
    }

    func connect() async throws -> SonosConnectionState {
        let generation = UUID()
        authorizationGeneration = generation
        externalAuthorizationState = nil
        do {
            return try await validateConnection(detail: "Connected to Sonos Control API.")
        } catch let error as SonosControllerError {
            switch error {
            case .authenticationRequired:
                guard generation == authorizationGeneration else { throw CancellationError() }
                let tokens = try await authBrokerClient.authorize()
                guard generation == authorizationGeneration else { throw CancellationError() }
                await httpClient.replaceTokens(with: tokens)
                return try await validateConnection(detail: "Sonos authorization completed.")
            default:
                throw error
            }
        }
    }

    func disconnect() async -> SonosConnectionState {
        authorizationGeneration = UUID()
        externalAuthorizationState = nil
        await httpClient.replaceTokens(with: nil)
        topologyService.reset()

        return .authenticationRequired(configuration.authenticationMessage)
    }

    func selectHousehold(id: String) async throws -> SonosConnectionState {
        let households = try await topologyService.fetchHouseholds()
        guard households.contains(where: { $0.id == id }) else {
            throw SonosControllerError.householdNotFound(id)
        }

        topologyService.persistSelectedHouseholdID(id)
        _ = try await topologyService.discoverRooms()
        return .ready(
            detail: "Selected Sonos household \(households.first(where: { $0.id == id })?.name ?? id).",
            households: topologyService.cachedHouseholds,
            selectedHouseholdID: id
        )
    }

    func authorizationURL() async -> URL? {
        let state = UUID().uuidString
        guard let url = try? authBrokerClient.authorizationURL(state: state) else { return nil }
        authorizationGeneration = UUID()
        externalAuthorizationState = state
        return url
    }

    func handleAuthorizationCallback(_ url: URL) async throws -> SonosConnectionState {
        // ASWebAuthenticationSession handles its own callback. Only a URL issued for an
        // external browser can complete through the app's onOpenURL entry point.
        let states = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "state" }
        guard let state = externalAuthorizationState, authBrokerClient.canHandleAuthorizationCallback(url),
              states?.count == 1, states?.first?.value == state else {
            throw SonosControllerError.authenticationRequired("No matching Sonos sign-in is pending.")
        }
        let generation = authorizationGeneration
        externalAuthorizationState = nil
        let tokens = try await authBrokerClient.handleAuthorizationCallback(url, expectedState: state)
        guard authorizationGeneration == generation else { throw CancellationError() }
        await httpClient.replaceTokens(with: tokens)
        return try await validateConnection(detail: "Sonos authorization completed.")
    }

    func discoverRooms() async throws -> [SonosRoom] {
        try await topologyService.discoverRooms()
    }

    func play(room: SonosRoom?, query: String?) async throws -> SonosCommandResult {
        try await commandService.play(room: room, query: query)
    }

    func pause(room: SonosRoom?) async throws -> SonosCommandResult {
        try await commandService.pause(room: room)
    }

    func resume(room: SonosRoom?) async throws -> SonosCommandResult {
        try await commandService.resume(room: room)
    }

    func skip(room: SonosRoom?) async throws -> SonosCommandResult {
        try await commandService.skip(room: room)
    }

    func setVolume(room: SonosRoom?, value: Int) async throws -> SonosCommandResult {
        try await commandService.setVolume(room: room, value: value)
    }

    func volumeUp(room: SonosRoom?) async throws -> SonosCommandResult {
        try await commandService.volumeUp(room: room)
    }

    func volumeDown(room: SonosRoom?) async throws -> SonosCommandResult {
        try await commandService.volumeDown(room: room)
    }

    func groupEverywhere(from room: SonosRoom?) async throws -> SonosCommandResult {
        try await commandService.groupEverywhere(from: room)
    }

    func playEverywhere(query: String?, from room: SonosRoom?) async throws -> SonosCommandResult {
        try await commandService.playEverywhere(query: query, from: room)
    }

    func pauseEverywhere(from room: SonosRoom?) async throws -> SonosCommandResult {
        try await commandService.pauseEverywhere(from: room)
    }

    private func validateConnection(detail: String) async throws -> SonosConnectionState {
        let households = try await topologyService.fetchHouseholds()
        let selectedHouseholdID = topologyService.resolveSelectedHouseholdID(from: households)
        return .ready(
            detail: detail,
            households: households,
            selectedHouseholdID: selectedHouseholdID
        )
    }
}
