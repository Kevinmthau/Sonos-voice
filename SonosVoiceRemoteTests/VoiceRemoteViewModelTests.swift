import AVFoundation
import XCTest
@testable import SonosVoiceRemote

@MainActor
final class VoiceRemoteViewModelTests: XCTestCase {
    func testLoadDiscoversRoomsAndSelectsFirstAlphabetically() async {
        let viewModel = makeViewModel()

        await viewModel.loadIfNeeded()

        XCTAssertEqual(viewModel.rooms.count, 4)
        XCTAssertEqual(viewModel.selectedRoom?.name, "Bedroom")
        XCTAssertTrue(viewModel.statusText.contains("Found 4"))
    }

    func testLoadPublishesReadyConnectionState() async {
        let viewModel = makeViewModel()

        await viewModel.loadIfNeeded()

        XCTAssertTrue(viewModel.connectionState.isReady)
        XCTAssertEqual(viewModel.selectedHouseholdName, "Test Household")
    }

    func testProcessTranscriptExecutesSetVolume() async throws {
        let viewModel = makeViewModel()
        await viewModel.loadIfNeeded()

        await viewModel.processTranscript("set kitchen to 20")

        let kitchen = viewModel.rooms.first(where: { $0.name == "Kitchen" })
        XCTAssertEqual(viewModel.parsedIntent?.action, .setVolume)
        XCTAssertEqual(kitchen?.volume, 20)
        XCTAssertTrue(viewModel.statusText.contains("Kitchen"))
    }

    func testProcessTranscriptPausesEverywhere() async {
        let viewModel = makeViewModel()
        await viewModel.loadIfNeeded()
        await viewModel.processTranscript("play jazz everywhere")

        await viewModel.processTranscript("pause everywhere")

        XCTAssertEqual(viewModel.parsedIntent?.action, .pause)
        XCTAssertEqual(viewModel.parsedIntent?.scope, .allRooms)
        XCTAssertFalse(viewModel.rooms.contains(where: \.isPlaying))
    }

    func testManualVolumeUpUsesSelectedRoom() async {
        let viewModel = makeViewModel()
        await viewModel.loadIfNeeded()
        viewModel.updateSelectedRoom(id: viewModel.rooms.first(where: { $0.name == "Kitchen" })?.id ?? "")

        await viewModel.executeManual(.volumeUp)

        let kitchen = viewModel.rooms.first(where: { $0.name == "Kitchen" })
        XCTAssertEqual(kitchen?.volume, 25)
        XCTAssertTrue(viewModel.statusText.contains("Kitchen"))
    }

    func testDeferredTranscriptionExecutesReturnedTranscript() async {
        let speechRecognizer = TestSpeechRecognizer(
            stopResult: "set kitchen to 20",
            usesDeferredTranscription: true
        )
        let viewModel = makeViewModel(speechRecognizer: speechRecognizer)
        await viewModel.loadIfNeeded()

        await viewModel.toggleRecording()
        await viewModel.toggleRecording()

        let kitchen = viewModel.rooms.first(where: { $0.name == "Kitchen" })
        XCTAssertEqual(viewModel.transcript, "set kitchen to 20")
        XCTAssertEqual(viewModel.parsedIntent?.action, .setVolume)
        XCTAssertEqual(kitchen?.volume, 20)
        XCTAssertTrue(viewModel.statusText.contains("Kitchen"))
    }

    func testDeferredTranscriptionFailureDoesNotExecute() async {
        let speechRecognizer = TestSpeechRecognizer(
            stopError: SpeechRecognizerError.audioSessionFailure("Cloud transcription unavailable."),
            usesDeferredTranscription: true
        )
        let viewModel = makeViewModel(speechRecognizer: speechRecognizer)
        await viewModel.loadIfNeeded()

        await viewModel.toggleRecording()
        await viewModel.toggleRecording()

        XCTAssertNil(viewModel.parsedIntent)
        XCTAssertEqual(viewModel.statusText, "Cloud transcription unavailable.")
        XCTAssertTrue(viewModel.debugLog.contains { $0.contains("Transcription stopped. Cloud transcription unavailable.") })
    }

    func testDeferredTranscriptionBlocksNewRecordingUntilUploadFinishes() async {
        let speechRecognizer = TestSpeechRecognizer(
            stopResult: "set kitchen to 20",
            usesDeferredTranscription: true,
            stopDelay: .milliseconds(100)
        )
        let viewModel = makeViewModel(speechRecognizer: speechRecognizer)
        await viewModel.loadIfNeeded()

        await viewModel.toggleRecording()
        XCTAssertEqual(speechRecognizer.startCount, 1)

        let stopTask = Task {
            await viewModel.toggleRecording()
        }

        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(viewModel.isTranscribing)

        await viewModel.toggleRecording()
        XCTAssertEqual(speechRecognizer.startCount, 1)

        await stopTask.value
        XCTAssertFalse(viewModel.isTranscribing)
        XCTAssertEqual(speechRecognizer.startCount, 1)
    }

    func testCancelDuringPermissionNeverStartsTheMicrophone() async {
        let speech = TestSpeechRecognizer(permissionState: .unknown)
        var answer: CheckedContinuation<SpeechPermissionState, Never>?
        let requested = expectation(description: "Permission requested")
        speech.permissionRequest = {
            await withCheckedContinuation {
                answer = $0
                requested.fulfill()
            }
        }
        let model = makeViewModel(speechRecognizer: speech)
        let start = Task { await model.toggleRecording() }
        await fulfillment(of: [requested], timeout: 2)
        await model.toggleRecording()
        model.cancelRecording()
        answer?.resume(returning: .granted)
        await start.value
        XCTAssertEqual(speech.startCount, 0)
        XCTAssertFalse(model.isRecording)
    }

    func testPermissionPromptResumesCaptureOnlyWhenActive() async {
        let speech = TestSpeechRecognizer(permissionState: .unknown)
        let model = makeViewModel(speechRecognizer: speech)
        speech.permissionRequest = {
            model.scenePhaseChanged(.inactive)
            return .granted
        }
        await model.toggleRecording()
        XCTAssertEqual(speech.startCount, 0)
        model.scenePhaseChanged(.active)
        XCTAssertTrue(model.isRecording)
        model.scenePhaseChanged(.background)
        XCTAssertFalse(model.isRecording)
        XCTAssertEqual(speech.cancelCount, 1)
        XCTAssertEqual(speech.stopCount, 0)
        model.scenePhaseChanged(.active)
        XCTAssertEqual(speech.startCount, 1)
    }

    func testCancelPendingUploadDiscardsTranscriptAndCommand() async {
        let speech = TestSpeechRecognizer(stopResult: "pause", usesDeferredTranscription: true, stopDelay: .seconds(2))
        let controller = TestSonosController()
        let model = makeViewModel(speechRecognizer: speech, sonosController: controller)
        await model.loadIfNeeded()
        await model.toggleRecording()
        let uploading = expectation(description: "Transcription started")
        speech.onStop = { uploading.fulfill() }
        let stop = Task { await model.toggleRecording() }
        await fulfillment(of: [uploading], timeout: 2)
        model.cancelRecording()
        await stop.value
        let counts = await controller.commandCounts()
        XCTAssertEqual(counts.pause, 0)
        XCTAssertFalse(model.isTranscribing)
        XCTAssertTrue(model.transcript.isEmpty)
    }

    func testMicrophoneToggleRemainsEnabledToStopActiveRecordingWhileExecuting() async {
        let viewModel = makeViewModel()
        await viewModel.loadIfNeeded()

        await viewModel.toggleRecording()
        XCTAssertTrue(viewModel.isRecording)

        let executeTask = Task {
            await viewModel.executeManual(.pause)
        }

        for _ in 0..<20 where !viewModel.isExecuting {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(viewModel.isExecuting)
        XCTAssertFalse(viewModel.isMicrophoneToggleDisabled)

        await viewModel.toggleRecording()
        XCTAssertFalse(viewModel.isRecording)

        await executeTask.value
    }

    func testStoppingRecordingWhileExecutingCapturesTranscriptWithoutStartingSecondCommand() async {
        let speechRecognizer = TestSpeechRecognizer(stopResult: "set kitchen to 30")
        let sonosController = TestSonosController(pauseDelay: .milliseconds(200))
        let viewModel = makeViewModel(speechRecognizer: speechRecognizer, sonosController: sonosController)
        await viewModel.loadIfNeeded()

        await viewModel.toggleRecording()

        let executeTask = Task {
            await viewModel.executeManual(.pause)
        }

        for _ in 0..<20 where !viewModel.isExecuting {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(viewModel.isExecuting)

        await viewModel.toggleRecording()

        XCTAssertFalse(viewModel.isRecording)
        XCTAssertEqual(viewModel.transcript, "set kitchen to 30")
        XCTAssertEqual(viewModel.statusText, "Command captured. Wait for the current Sonos command to finish.")

        let countsWhileExecuting = await sonosController.commandCounts()
        XCTAssertEqual(countsWhileExecuting.pause, 1)
        XCTAssertEqual(countsWhileExecuting.setVolume, 0)

        await executeTask.value

        let finalCounts = await sonosController.commandCounts()
        XCTAssertEqual(finalCounts.pause, 1)
        XCTAssertEqual(finalCounts.setVolume, 0)
    }

    func testContentQueryUsesSpotifyPlaybackForSelectedRoom() async {
        let musicPlaybackService = TestMusicPlaybackService()
        let sonosController = TestSonosController()
        let viewModel = makeViewModel(
            sonosController: sonosController,
            musicPlaybackService: musicPlaybackService
        )
        await viewModel.loadIfNeeded()

        await viewModel.processTranscript("play Miles Davis in Kitchen")

        XCTAssertEqual(viewModel.parsedIntent?.action, .play)
        XCTAssertEqual(musicPlaybackService.preparedQueries, ["miles davis"])
        XCTAssertEqual(musicPlaybackService.preparedRoomNames, ["Kitchen"])
        XCTAssertEqual(musicPlaybackService.startedDeviceIDs, ["spotify-kitchen"])

        let counts = await sonosController.commandCounts()
        XCTAssertEqual(counts.play, 0)
        XCTAssertEqual(counts.playEverywhere, 0)

        let kitchen = viewModel.rooms.first(where: { $0.name == "Kitchen" })
        XCTAssertTrue(kitchen?.isPlaying == true)
        XCTAssertEqual(kitchen?.currentContent, "So What - Miles Davis")
        XCTAssertTrue(viewModel.statusText.contains("So What"))
    }

    func testNoSpotifyAuthReturnsSignInStatusAndDoesNotCallSonosPlayback() async {
        let musicPlaybackService = TestMusicPlaybackService(
            state: .authenticationRequired("Sign in to Spotify before searching music.")
        )
        let sonosController = TestSonosController()
        let viewModel = makeViewModel(
            sonosController: sonosController,
            musicPlaybackService: musicPlaybackService
        )
        await viewModel.loadIfNeeded()

        await viewModel.processTranscript("play Miles Davis in Kitchen")

        XCTAssertEqual(viewModel.statusText, "Sign in to Spotify before searching music.")
        let counts = await sonosController.commandCounts()
        XCTAssertEqual(counts.play, 0)
        XCTAssertEqual(counts.playEverywhere, 0)
    }

    func testSpotifyPlaybackAuthenticationFailureRefreshesSpotifyConnectionState() async {
        let signedOutState = SpotifyConnectionState.authenticationRequired("Sign in to Spotify before searching music.")
        let musicPlaybackService = TestMusicPlaybackService(
            playbackError: SpotifyPlaybackError.authenticationRequired(signedOutState.detail),
            stateAfterAuthenticationError: signedOutState
        )
        let sonosController = TestSonosController()
        let viewModel = makeViewModel(
            sonosController: sonosController,
            musicPlaybackService: musicPlaybackService
        )
        await viewModel.loadIfNeeded()
        XCTAssertEqual(viewModel.spotifyConnectionState.status, .connected)

        await viewModel.processTranscript("play Miles Davis in Kitchen")

        XCTAssertEqual(viewModel.statusText, signedOutState.detail)
        XCTAssertEqual(viewModel.spotifyConnectionState, signedOutState)
        let counts = await sonosController.commandCounts()
        XCTAssertEqual(counts.play, 0)
        XCTAssertEqual(counts.playEverywhere, 0)
    }

    func testNoMatchingSpotifyConnectDeviceReturnsActionableMessage() async {
        let musicPlaybackService = TestMusicPlaybackService(
            playbackError: SpotifyPlaybackError.noMatchingDevice(
                roomName: "Kitchen",
                availableDeviceNames: ["Living Room"]
            )
        )
        let viewModel = makeViewModel(musicPlaybackService: musicPlaybackService)
        await viewModel.loadIfNeeded()

        await viewModel.processTranscript("play Miles Davis in Kitchen")

        XCTAssertTrue(viewModel.statusText.contains("Kitchen is not available as a Spotify Connect device"))
        XCTAssertTrue(viewModel.statusText.contains("Open Spotify"))
    }

    func testSpotifyPremiumRequiredResponseSurfacesPremiumMessage() async {
        let musicPlaybackService = TestMusicPlaybackService(playbackError: SpotifyPlaybackError.premiumRequired)
        let viewModel = makeViewModel(musicPlaybackService: musicPlaybackService)
        await viewModel.loadIfNeeded()

        await viewModel.processTranscript("play Miles Davis in Kitchen")

        XCTAssertEqual(viewModel.statusText, "Spotify Premium is required to start playback on Spotify Connect devices.")
    }

    func testNoSearchResultsDoesNotAlterCurrentSonosPlayback() async {
        let musicPlaybackService = TestMusicPlaybackService(
            playbackError: SpotifyPlaybackError.noSearchResults("miles davis")
        )
        let sonosController = TestSonosController()
        let viewModel = makeViewModel(
            sonosController: sonosController,
            musicPlaybackService: musicPlaybackService
        )
        await viewModel.loadIfNeeded()

        await viewModel.processTranscript("play Miles Davis in Kitchen")

        let counts = await sonosController.commandCounts()
        XCTAssertEqual(counts.play, 0)
        XCTAssertEqual(counts.playEverywhere, 0)

        let kitchen = viewModel.rooms.first(where: { $0.name == "Kitchen" })
        XCTAssertFalse(kitchen?.isPlaying == true)
        XCTAssertNil(kitchen?.currentContent)
    }

    func testSpotifyPlaybackEverywhereValidatesSpotifyBeforeGroupingRooms() async {
        let musicPlaybackService = TestMusicPlaybackService(
            state: .authenticationRequired("Sign in to Spotify before searching music.")
        )
        let sonosController = TestSonosController()
        let viewModel = makeViewModel(
            sonosController: sonosController,
            musicPlaybackService: musicPlaybackService
        )
        await viewModel.loadIfNeeded()

        await viewModel.processTranscript("play Miles Davis everywhere")

        XCTAssertEqual(viewModel.parsedIntent?.action, .groupAll)
        XCTAssertEqual(viewModel.statusText, "Sign in to Spotify before searching music.")
        XCTAssertEqual(musicPlaybackService.startPlaybackCallCount, 0)

        let counts = await sonosController.commandCounts()
        XCTAssertEqual(counts.playEverywhere, 0)
        XCTAssertEqual(counts.groupEverywhere, 0)

        let sonosRooms = await sonosController.currentRooms()
        XCTAssertFalse(sonosRooms.allSatisfy { $0.groupName == "Everywhere" })
    }

    func testSpotifyPlaybackEverywhereStartFailureReturnsGroupedRooms() async {
        let musicPlaybackService = TestMusicPlaybackService(
            startPlaybackError: SpotifyPlaybackError.premiumRequired
        )
        let sonosController = TestSonosController()
        let viewModel = makeViewModel(
            sonosController: sonosController,
            musicPlaybackService: musicPlaybackService
        )
        await viewModel.loadIfNeeded()

        await viewModel.processTranscript("play Miles Davis everywhere")

        XCTAssertEqual(musicPlaybackService.startPlaybackCallCount, 1)
        XCTAssertTrue(viewModel.statusText.contains("Grouped all rooms, but Spotify playback failed"))
        XCTAssertTrue(viewModel.statusText.contains("Spotify Premium is required"))

        let counts = await sonosController.commandCounts()
        XCTAssertEqual(counts.playEverywhere, 0)
        XCTAssertEqual(counts.groupEverywhere, 1)
        XCTAssertTrue(viewModel.rooms.allSatisfy { $0.groupName == "Everywhere" })
    }

    func testSpotifyPlaybackEverywhereStartAuthenticationFailureRefreshesSpotifyConnectionState() async {
        let signedOutState = SpotifyConnectionState.authenticationRequired("Sign in to Spotify before searching music.")
        let musicPlaybackService = TestMusicPlaybackService(
            startPlaybackError: SpotifyPlaybackError.authenticationRequired(signedOutState.detail),
            stateAfterAuthenticationError: signedOutState
        )
        let sonosController = TestSonosController()
        let viewModel = makeViewModel(
            sonosController: sonosController,
            musicPlaybackService: musicPlaybackService
        )
        await viewModel.loadIfNeeded()
        XCTAssertEqual(viewModel.spotifyConnectionState.status, .connected)

        await viewModel.processTranscript("play Miles Davis everywhere")

        XCTAssertTrue(viewModel.statusText.contains("Grouped all rooms, but Spotify playback failed"))
        XCTAssertEqual(viewModel.spotifyConnectionState, signedOutState)
        let counts = await sonosController.commandCounts()
        XCTAssertEqual(counts.playEverywhere, 0)
        XCTAssertEqual(counts.groupEverywhere, 1)
    }

    func testSpotifyPlaybackEverywhereStartsPreparedPlaybackAfterGrouping() async {
        let cabin = SonosRoom(name: "Cabin", groupID: "cabin-group", householdID: "cabin", currentContent: "Local radio")
        let musicPlaybackService = TestMusicPlaybackService()
        let sonosController = TestSonosController(
            seedRooms: [SonosRoom(name: "Kitchen"), SonosRoom(name: "Bedroom"), cabin],
            playEverywhereError: SonosControllerError.transportFailure("The grouped queue had nothing to resume.")
        )
        let viewModel = makeViewModel(
            sonosController: sonosController,
            musicPlaybackService: musicPlaybackService
        )
        await viewModel.loadIfNeeded()
        XCTAssertEqual(viewModel.selectedRoom?.name, "Bedroom")

        await viewModel.processTranscript("play Miles Davis everywhere")

        XCTAssertEqual(viewModel.parsedIntent?.action, .groupAll)
        XCTAssertEqual(musicPlaybackService.preparedQueries, ["miles davis"])
        XCTAssertEqual(musicPlaybackService.preparedRoomNames, ["Bedroom"])
        XCTAssertEqual(musicPlaybackService.startedDeviceIDs, ["spotify-bedroom"])
        XCTAssertEqual(musicPlaybackService.startPlaybackCallCount, 1)

        let counts = await sonosController.commandCounts()
        XCTAssertEqual(counts.playEverywhere, 0)
        XCTAssertEqual(counts.groupEverywhere, 1)

        let sonosRooms = await sonosController.currentRooms()
        XCTAssertEqual(sonosRooms.first(where: \.isCoordinator)?.name, "Kitchen")
        XCTAssertTrue(sonosRooms.filter { $0.id != cabin.id }.allSatisfy { $0.groupName == "Everywhere" })
        XCTAssertTrue(viewModel.rooms.filter { $0.id != cabin.id }.allSatisfy { $0.currentContent == "So What - Miles Davis" })
        XCTAssertEqual(viewModel.rooms.first { $0.id == cabin.id }, cabin)
        XCTAssertTrue(viewModel.statusText.contains("Grouped all rooms. Playing So What"))
    }

    func testVoiceTranscriptionConfigurationDefaultsToDirectOpenAI() {
        let configuration = VoiceTranscriptionConfiguration.directOpenAI

        XCTAssertEqual(configuration.openAITranscriptionURL, VoiceTranscriptionConfiguration.defaultOpenAITranscriptionURL)
        XCTAssertEqual(configuration.openAIModel, VoiceTranscriptionConfiguration.defaultOpenAIModel)
    }

    private func makeViewModel(
        speechRecognizer: (any SpeechRecognizing)? = nil,
        sonosController: any SonosControlling = TestSonosController(),
        musicPlaybackService: (any MusicPlaybackServicing)? = nil
    ) -> VoiceRemoteViewModel {
        VoiceRemoteViewModel(
            speechRecognizer: speechRecognizer ?? TestSpeechRecognizer(),
            sonosController: sonosController,
            musicPlaybackService: musicPlaybackService ?? TestMusicPlaybackService(),
            intentParser: IntentParser()
        )
    }
}

private final class TestSpeechRecognizer: SpeechRecognizing {
    let sourceDescription: String
    let usesDeferredTranscription: Bool
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var cancelCount = 0
    var permissionRequest: (() async -> SpeechPermissionState)?
    var onStop: (() -> Void)?
    private let permissionState: SpeechPermissionState
    private let stopResult: String?
    private let stopError: Error?
    private let stopDelay: Duration?

    init(
        sourceDescription: String = "Test speech",
        permissionState: SpeechPermissionState = .granted,
        stopResult: String? = nil,
        stopError: Error? = nil,
        usesDeferredTranscription: Bool = false,
        stopDelay: Duration? = nil
    ) {
        self.sourceDescription = sourceDescription
        self.permissionState = permissionState
        self.stopResult = stopResult
        self.stopError = stopError
        self.usesDeferredTranscription = usesDeferredTranscription
        self.stopDelay = stopDelay
    }

    func currentPermissionState() async -> SpeechPermissionState {
        permissionState
    }

    func requestPermissions() async -> SpeechPermissionState {
        if let permissionRequest { return await permissionRequest() }
        return permissionState
    }

    func startTranscribing(
        onUpdate: @escaping @Sendable (String) -> Void,
        onError: @escaping @Sendable (String) -> Void
    ) throws {
        startCount += 1
    }

    func stopTranscribing() async throws -> String? {
        stopCount += 1
        onStop?()
        if let stopError {
            throw stopError
        }

        if let stopDelay {
            try await Task.sleep(for: stopDelay)
        }

        return stopResult
    }

    func cancelTranscribing() { cancelCount += 1 }
}

@MainActor
private final class TestMusicPlaybackService: MusicPlaybackServicing {
    var beforePreparingPlayback: (() async -> Void)?
    var beforePlayback: (() async -> Void)?
    private(set) var preparedQueries: [String] = []
    private(set) var preparedRoomNames: [String] = []
    private(set) var startedDeviceIDs: [String] = []
    private(set) var startPlaybackCallCount = 0
    private var state: SpotifyConnectionState
    private let preparePlaybackError: Error?
    private let startPlaybackError: Error?
    private let stateAfterAuthenticationError: SpotifyConnectionState?

    init(
        state: SpotifyConnectionState = .connected("Spotify is connected for tests."),
        playbackError: Error? = nil,
        preparePlaybackError: Error? = nil,
        startPlaybackError: Error? = nil,
        stateAfterAuthenticationError: SpotifyConnectionState? = nil
    ) {
        self.state = state
        self.preparePlaybackError = preparePlaybackError ?? playbackError
        self.startPlaybackError = startPlaybackError ?? playbackError
        self.stateAfterAuthenticationError = stateAfterAuthenticationError
    }

    func connectionState() async -> SpotifyConnectionState {
        state
    }

    func connect() async throws -> SpotifyConnectionState {
        state = .connected("Spotify is connected for tests.")
        return state
    }

    func disconnect() async -> SpotifyConnectionState {
        state = .authenticationRequired("Sign in to Spotify for tests.")
        return state
    }

    func canHandleAuthorizationCallback(_ url: URL) -> Bool {
        false
    }

    func handleAuthorizationCallback(_ url: URL) async throws -> SpotifyConnectionState {
        state
    }

    func preparePlayback(query: String, room: SonosRoom?) async throws -> PreparedMusicPlayback {
        await beforePreparingPlayback?()
        guard state.isConnected else {
            throw SpotifyPlaybackError.authenticationRequired(state.detail)
        }

        if let preparePlaybackError {
            applyAuthenticationErrorStateIfNeeded(preparePlaybackError)
            throw preparePlaybackError
        }

        let roomName = room?.name ?? "Kitchen"
        preparedQueries.append(query)
        preparedRoomNames.append(roomName)

        return PreparedMusicPlayback(
            query: query,
            roomName: roomName,
            track: SpotifyTrack(
                id: "track-1",
                name: "So What",
                uri: "spotify:track:so-what",
                artists: ["Miles Davis"]
            ),
            device: SpotifyDevice(
                id: "spotify-\(roomName.lowercased().replacingOccurrences(of: " ", with: "-"))",
                name: roomName
            )
        )
    }

    func startPlayback(_ preparedPlayback: PreparedMusicPlayback) async throws -> MusicPlaybackResult {
        await beforePlayback?()
        startPlaybackCallCount += 1

        if let startPlaybackError {
            applyAuthenticationErrorStateIfNeeded(startPlaybackError)
            throw startPlaybackError
        }

        if let deviceID = preparedPlayback.device.id {
            startedDeviceIDs.append(deviceID)
        }

        return MusicPlaybackResult(
            message: "Playing \(preparedPlayback.track.name) by Miles Davis on \(preparedPlayback.device.name).",
            trackTitle: preparedPlayback.track.name,
            artistName: "Miles Davis",
            deviceName: preparedPlayback.device.name
        )
    }

    func play(query: String, in room: SonosRoom?) async throws -> MusicPlaybackResult {
        let preparedPlayback = try await preparePlayback(query: query, room: room)
        return try await startPlayback(preparedPlayback)
    }

    private func applyAuthenticationErrorStateIfNeeded(_ error: Error) {
        guard let spotifyError = error as? SpotifyPlaybackError,
              case .authenticationRequired = spotifyError,
              let stateAfterAuthenticationError else {
            return
        }

        state = stateAfterAuthenticationError
    }
}

private actor TestSonosController: SonosControlling {
    private var rooms: [SonosRoom]
    private var groups: [SonosGroup]
    private var playCallCount = 0
    private var pauseCallCount = 0
    private var setVolumeCallCount = 0
    private var playEverywhereCallCount = 0
    private var groupEverywhereCallCount = 0
    private var nextDiscoveryDelay: (@MainActor () async throws -> Void)?
    private let pauseDelay: Duration
    private let onDiscovery: (@Sendable () -> Void)?
    private let playEverywhereError: SonosControllerError?
    private let household = SonosHousehold(
        id: "test-household",
        name: "Test Household",
        roomNames: ["Kitchen", "Living Room", "Bedroom", "Dining Room"]
    )

    init(seedRooms: [SonosRoom] = [
        SonosRoom(name: "Kitchen", volume: 20, isCoordinator: true, groupName: "Kitchen"),
        SonosRoom(name: "Living Room", volume: 25, isCoordinator: true, groupName: "Living Room"),
        SonosRoom(name: "Bedroom", volume: 15, isCoordinator: true, groupName: "Bedroom"),
        SonosRoom(name: "Dining Room", volume: 18, isCoordinator: true, groupName: "Dining Room")
    ], pauseDelay: Duration = .milliseconds(60), playEverywhereError: SonosControllerError? = nil,
       onDiscovery: (@Sendable () -> Void)? = nil) {
        self.rooms = seedRooms
        self.groups = seedRooms.map { SonosGroup(id: $0.id, name: $0.name, roomNames: [$0.name]) }
        self.pauseDelay = pauseDelay
        self.onDiscovery = onDiscovery
        self.playEverywhereError = playEverywhereError
    }

    func commandCounts() -> (pause: Int, setVolume: Int, play: Int, playEverywhere: Int, groupEverywhere: Int) {
        (pauseCallCount, setVolumeCallCount, playCallCount, playEverywhereCallCount, groupEverywhereCallCount)
    }

    func currentRooms() -> [SonosRoom] {
        rooms
    }

    func replaceDiscoveredRooms(_ updated: [SonosRoom]) {
        rooms = updated
    }

    func delayNextDiscovery(_ delay: @escaping @MainActor () async throws -> Void) {
        nextDiscoveryDelay = delay
    }

    func connectionState() async -> SonosConnectionState {
        .ready(detail: "Connected to the test Sonos controller.", households: [household], selectedHouseholdID: household.id)
    }

    func connect() async throws -> SonosConnectionState {
        .ready(detail: "Connected to the test Sonos controller.", households: [household], selectedHouseholdID: household.id)
    }

    func disconnect() async -> SonosConnectionState {
        .unavailable("Disconnected from the test Sonos controller.")
    }

    func selectHousehold(id: String) async throws -> SonosConnectionState {
        guard id == household.id else {
            throw SonosControllerError.householdNotFound(id)
        }

        return .ready(detail: "Connected to the test Sonos controller.", households: [household], selectedHouseholdID: household.id)
    }

    func authorizationURL() async -> URL? {
        nil
    }

    func handleAuthorizationCallback(_ url: URL) async throws -> SonosConnectionState {
        .ready(detail: "Connected to the test Sonos controller.", households: [household], selectedHouseholdID: household.id)
    }

    func discoverRooms() async throws -> [SonosRoom] {
        onDiscovery?()
        let response = rooms.sorted { $0.name < $1.name }
        if let delay = nextDiscoveryDelay {
            nextDiscoveryDelay = nil
            try await delay()
        } else {
            try await Task.sleep(for: .milliseconds(120))
        }
        return response
    }

    func play(room: SonosRoom?, query: String?) async throws -> SonosCommandResult {
        playCallCount += 1
        let target = try resolveRoom(from: room)
        try await Task.sleep(for: .milliseconds(80))

        updateRoom(named: target.name) { room in
            room.isPlaying = true
            if let query, !query.isEmpty {
                room.currentContent = query.capitalized
            }
        }

        let message: String
        if let query, !query.isEmpty {
            message = "Test Sonos is playing \(query) in \(target.name)."
        } else {
            message = "Test Sonos resumed playback in \(target.name)."
        }

        return SonosCommandResult(message: message, updatedRooms: rooms)
    }

    func pause(room: SonosRoom?) async throws -> SonosCommandResult {
        pauseCallCount += 1
        let target = try resolveRoom(from: room)
        try await Task.sleep(for: pauseDelay)

        updateRoom(named: target.name) { room in
            room.isPlaying = false
        }

        return SonosCommandResult(
            message: "Test Sonos paused \(target.name).",
            updatedRooms: rooms
        )
    }

    func resume(room: SonosRoom?) async throws -> SonosCommandResult {
        let target = try resolveRoom(from: room)
        try await Task.sleep(for: .milliseconds(60))

        updateRoom(named: target.name) { room in
            room.isPlaying = true
        }

        return SonosCommandResult(
            message: "Test Sonos resumed \(target.name).",
            updatedRooms: rooms
        )
    }

    func skip(room: SonosRoom?) async throws -> SonosCommandResult {
        let target = try resolveRoom(from: room)
        try await Task.sleep(for: .milliseconds(60))

        updateRoom(named: target.name) { room in
            room.isPlaying = true
            if let current = room.currentContent, !current.isEmpty {
                room.currentContent = "\(current) (next)"
            } else {
                room.currentContent = "Next Track"
            }
        }

        return SonosCommandResult(
            message: "Test Sonos skipped in \(target.name).",
            updatedRooms: rooms
        )
    }

    func setVolume(room: SonosRoom?, value: Int) async throws -> SonosCommandResult {
        setVolumeCallCount += 1
        let target = try resolveRoom(from: room)
        try await Task.sleep(for: .milliseconds(50))

        let clampedValue = max(0, min(100, value))
        updateRoom(named: target.name) { room in
            room.volume = clampedValue
        }

        return SonosCommandResult(
            message: "Test Sonos set \(target.name) to volume \(clampedValue).",
            updatedRooms: rooms
        )
    }

    func volumeUp(room: SonosRoom?) async throws -> SonosCommandResult {
        let target = try resolveRoom(from: room)
        try await Task.sleep(for: .milliseconds(40))

        var finalVolume = target.volume
        updateRoom(named: target.name) { room in
            room.volume = min(100, room.volume + 5)
            finalVolume = room.volume
        }

        return SonosCommandResult(
            message: "Test Sonos raised \(target.name) to \(finalVolume).",
            updatedRooms: rooms
        )
    }

    func volumeDown(room: SonosRoom?) async throws -> SonosCommandResult {
        let target = try resolveRoom(from: room)
        try await Task.sleep(for: .milliseconds(40))

        var finalVolume = target.volume
        updateRoom(named: target.name) { room in
            room.volume = max(0, room.volume - 5)
            finalVolume = room.volume
        }

        return SonosCommandResult(
            message: "Test Sonos lowered \(target.name) to \(finalVolume).",
            updatedRooms: rooms
        )
    }

    func groupEverywhere(from room: SonosRoom?) async throws -> SonosCommandResult {
        groupEverywhereCallCount += 1
        try await Task.sleep(for: .milliseconds(90))

        let members = rooms.filter { $0.householdID == room?.householdID }
        groups = [SonosGroup(id: "everywhere", name: "Everywhere", roomNames: members.map(\.name))]
        rooms = rooms.map { member in
            guard member.householdID == room?.householdID else { return member }
            return SonosRoom(id: member.id, name: member.name, playerID: member.playerID, groupID: "everywhere",
                             householdID: member.householdID, volume: member.volume, isCoordinator: member.id == members.first?.id,
                             groupName: "Everywhere", isPlaying: member.isPlaying, currentContent: member.currentContent)
        }

        return SonosCommandResult(message: "Test Sonos grouped all rooms.", updatedRooms: rooms)
    }

    func playEverywhere(query: String?, from room: SonosRoom?) async throws -> SonosCommandResult {
        playEverywhereCallCount += 1
        if let playEverywhereError {
            throw playEverywhereError
        }

        try await Task.sleep(for: .milliseconds(90))

        let currentRooms = rooms
        groups = [SonosGroup(id: "everywhere", name: "Everywhere", roomNames: currentRooms.map(\.name))]
        let content = query?.trimmingCharacters(in: .whitespacesAndNewlines)

        rooms = currentRooms.map { room in
            var updated = room
            updated.isPlaying = true
            updated.groupName = "Everywhere"
            updated.isCoordinator = room.name == currentRooms.first?.name
            if let content, !content.isEmpty {
                updated.currentContent = content.capitalized
            }
            return updated
        }

        let message: String
        if let content, !content.isEmpty {
            message = "Test Sonos grouped all rooms and started \(content)."
        } else {
            message = "Test Sonos grouped all rooms and resumed playback."
        }

        return SonosCommandResult(message: message, updatedRooms: rooms)
    }

    func pauseEverywhere(from room: SonosRoom?) async throws -> SonosCommandResult {
        try await Task.sleep(for: .milliseconds(70))

        rooms = rooms.map { room in
            var updated = room
            updated.isPlaying = false
            return updated
        }

        return SonosCommandResult(
            message: "Test Sonos paused playback in every room.",
            updatedRooms: rooms
        )
    }

    private func resolveRoom(from room: SonosRoom?) throws -> SonosRoom {
        guard let room else {
            throw SonosControllerError.noRoomSelected
        }

        guard let resolved = rooms.first(where: { $0.id == room.id }) else {
            throw SonosControllerError.roomNotFound(room.name)
        }

        return resolved
    }

    private func updateRoom(named roomName: String, update: (inout SonosRoom) -> Void) {
        guard let index = rooms.firstIndex(where: { $0.name.caseInsensitiveCompare(roomName) == .orderedSame }) else {
            return
        }

        update(&rooms[index])
    }
}

@MainActor
final class VoiceRoutingRegressionTests: XCTestCase {
    func testVoiceUsesRememberedLocalSelection() async throws {
        let defaults = UserDefaults.standard
        let old = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var arguments = old
        arguments["localSonos.lastCoordinator"] = "office"
        let storedGroups: [[String: Any]] = ["bedroom", "office"].map { room in
            let member: [String: Any] = ["id": room, "name": room.capitalized, "location": "http://fixture.invalid/device", "invisible": false]
            return ["id": room + "-group", "coordinator": member, "members": [member]]
        }
        arguments["localSonos.groups"] = try JSONSerialization.data(withJSONObject: storedGroups)
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(old, forName: UserDefaults.argumentDomain) }
        let local = LocalSystem()
        XCTAssertEqual(local.selected?.name, "Office")
        let rooms = ["bedroom", "office"].map { SonosRoom(id: $0, name: $0.capitalized, playerID: $0, groupID: $0 + "-group", householdID: "lan") }
        let model = VoiceRemoteViewModel(speechRecognizer: TestSpeechRecognizer(), sonosController: TestSonosController(seedRooms: rooms), musicPlaybackService: TestMusicPlaybackService(), intentParser: IntentParser(), local: local)
        await model.loadIfNeeded()
        XCTAssertEqual(model.selectedRoomID, local.selectedID)
    }

    func testAppleMusicRequestWithCloudControllerDoesNotStartSpotify() async {
        let music = TestMusicPlaybackService()
        let model = VoiceRemoteViewModel(speechRecognizer: TestSpeechRecognizer(), sonosController: TestSonosController(), musicPlaybackService: music, intentParser: IntentParser())
        await model.loadIfNeeded()
        await model.processTranscript("Play Road Trip on Apple Music")
        XCTAssertEqual(music.startPlaybackCallCount, 0)
    }

    func testSignInStaysConnectedAfterNextSonosCommand() async {
        let music = TestMusicPlaybackService(state: .authenticationRequired("expired"))
        let model = VoiceRemoteViewModel(speechRecognizer: TestSpeechRecognizer(), sonosController: TestSonosController(), musicPlaybackService: music, intentParser: IntentParser())
        await model.loadIfNeeded()
        await model.processTranscript("play jazz on Spotify")
        await model.connectSpotify()
        XCTAssertEqual(model.spotifyConnectionState.status, .connected)
        await model.executeManual(.pause)
        XCTAssertEqual(model.spotifyConnectionState.status, .connected)
    }
}

extension VoiceRoutingRegressionTests {
    func testInFlightDiscoveryCannotRepopulateRoomsAfterDisconnect() async {
        let started = expectation(description: "Room discovery started")
        let cloud = TestSonosController(onDiscovery: { started.fulfill() })
        let model = VoiceRemoteViewModel(speechRecognizer: TestSpeechRecognizer(), sonosController: cloud,
                                         musicPlaybackService: TestMusicPlaybackService(), intentParser: IntentParser())
        let discovery = Task { await model.refreshRooms() }
        await fulfillment(of: [started], timeout: 2)
        await model.disconnectSonos()
        await discovery.value
        XCTAssertTrue(model.rooms.isEmpty)
        XCTAssertFalse(model.connectionState.isReady)
    }

    func testCloudFallbackRequiresTheSamePlayerIdentity() async throws {
        let other = SonosRoom(id: "cloud-office", name: "Office", playerID: "other-player", householdID: "other-house")
        let cloud = TestSonosController(seedRooms: [other])
        let controller = LocalFirstSonosController(local: LocalSystem(), cloud: cloud)
        let localRoom = SonosRoom(id: "local-office", name: "Office", playerID: "original-player", householdID: "lan")
        do {
            _ = try await controller.pause(room: localRoom)
            XCTFail("Controlled a different speaker with the same name")
        } catch SonosControllerError.unavailableLocalRoom { }
        let counts = await cloud.commandCounts()
        XCTAssertEqual(counts.pause, 0)
    }
}

extension VoiceRoutingRegressionTests {
    func testSpotifyCompletionKeepsNewlyDiscoveredRooms() async {
        let office = SonosRoom(name: "Office")
        let replacement = SonosRoom(name: "Bedroom")
        let cloud = TestSonosController(seedRooms: [office])
        let music = TestMusicPlaybackService()
        let playbackStarted = expectation(description: "Playback started")
        var finish: CheckedContinuation<Void, Never>?
        music.beforePlayback = {
            await withCheckedContinuation {
                finish = $0
                playbackStarted.fulfill()
            }
        }
        let model = VoiceRemoteViewModel(speechRecognizer: TestSpeechRecognizer(), sonosController: cloud,
                                         musicPlaybackService: music, intentParser: IntentParser())
        await model.refreshRooms()
        let command = Task { await model.processTranscript("play jazz on Spotify") }
        await fulfillment(of: [playbackStarted], timeout: 2)
        await cloud.replaceDiscoveredRooms([replacement])
        await model.refreshRooms()
        XCTAssertEqual(model.rooms.map(\.id), [replacement.id])
        finish?.resume()
        await command.value
        XCTAssertEqual(model.rooms.map(\.id), [replacement.id])
        XCTAssertTrue(model.statusText.contains("Playing So What"))
    }

    func testSpotifyGroupPlaybackSurvivesOverlappingRoomRefresh() async throws {
        for refreshFinishesFirst in [true, false] {
            let kitchen = SonosRoom(name: "Kitchen", playerID: "kitchen", householdID: "home")
            let office = SonosRoom(name: "Office", playerID: "office", householdID: "home")
            let den = SonosRoom(name: "Den", playerID: "den", householdID: "home")
            var cabin = SonosRoom(name: "Cabin", playerID: "cabin", groupID: "everywhere", householdID: "vacation")
            let cloud = TestSonosController(seedRooms: [kitchen, office, den, cabin])
            let music = TestMusicPlaybackService()
            let model = VoiceRemoteViewModel(speechRecognizer: TestSpeechRecognizer(), sonosController: cloud,
                                             musicPlaybackService: music, intentParser: IntentParser())
            await model.refreshRooms()
            model.updateSelectedRoom(id: kitchen.id)
            let started = expectation(description: "Grouped rooms and started Spotify request")
            var confirmPlayback: CheckedContinuation<Void, Never>?
            music.beforePlayback = { await withCheckedContinuation { confirmPlayback = $0; started.fulfill() } }
            let command = Task { await model.processTranscript("play jazz everywhere on Spotify") }
            await fulfillment(of: [started], timeout: 2)

            var refreshed = await cloud.currentRooms().filter { $0.id == kitchen.id || $0.id == office.id }
            XCTAssertEqual(refreshed.count, 2)
            for index in refreshed.indices { refreshed[index].volume = 41 }
            cabin.currentContent = "Cabin radio"
            let movedDen = SonosRoom(name: "Den", playerID: den.playerID, groupID: "detached", householdID: "home", currentContent: "Podcast")
            let newRoom = SonosRoom(name: "New Room", playerID: "new", groupID: "new-group", householdID: "home")
            refreshed.append(contentsOf: [movedDen, cabin, newRoom])
            await cloud.replaceDiscoveredRooms(refreshed)
            model.updateSelectedRoom(id: cabin.id)

            if refreshFinishesFirst {
                await model.refreshRooms()
                confirmPlayback?.resume()
                await command.value
            } else {
                let reading = expectation(description: "Reading the pre-playback state")
                var finishReading: CheckedContinuation<Void, Never>?
                await cloud.delayNextDiscovery { await withCheckedContinuation { finishReading = $0; reading.fulfill() } }
                let refresh = Task { await model.refreshRooms() }
                await fulfillment(of: [reading], timeout: 2)
                confirmPlayback?.resume()
                await command.value
                finishReading?.resume()
                await refresh.value
            }
            XCTAssertEqual(model.selectedRoom?.id, cabin.id)
            XCTAssertEqual(Set(model.rooms.map(\.id)), Set(refreshed.map(\.id)))
            for id in [kitchen.id, office.id] {
                let room = try XCTUnwrap(model.rooms.first { $0.id == id })
                XCTAssertEqual(room.volume, 41)
                XCTAssertTrue(room.isPlaying)
                XCTAssertEqual(room.currentContent, "So What - Miles Davis")
            }
            for room in [movedDen, cabin, newRoom] {
                XCTAssertEqual(model.rooms.first { $0.id == room.id }, room)
            }
        }
    }

    func testRefreshBeforeGroupingReadsTheNewTopologyAfterSpotifyConfirms() async {
        let kitchen = SonosRoom(name: "Kitchen", playerID: "kitchen", groupID: "kitchen-group", householdID: "home")
        let office = SonosRoom(name: "Office", playerID: "office", groupID: "office-group", householdID: "home")
        let cabin = SonosRoom(name: "Cabin", playerID: "cabin", groupID: "cabin-group", householdID: "vacation", currentContent: "Cabin radio")
        let cloud = TestSonosController(seedRooms: [kitchen, office, cabin])
        let music = TestMusicPlaybackService()
        let model = VoiceRemoteViewModel(speechRecognizer: TestSpeechRecognizer(), sonosController: cloud,
                                         musicPlaybackService: music, intentParser: IntentParser())
        await model.refreshRooms()
        model.updateSelectedRoom(id: kitchen.id)
        music.beforePreparingPlayback = { [weak model] in await model?.refreshRooms() }
        await model.processTranscript("play jazz everywhere on Spotify")
        XCTAssertEqual(model.selectedRoom?.id, kitchen.id)
        let players = model.rooms.filter { $0.householdID == "home" }
        XCTAssertEqual(players.count, 2)
        XCTAssertTrue(players.allSatisfy { $0.groupID == "everywhere" && $0.isPlaying && $0.currentContent == "So What - Miles Davis" })
        XCTAssertEqual(model.rooms.first { $0.id == cabin.id }, cabin)
    }

    func testNewDiscoveryAfterPlaybackConfirmationReadsSubsequentExternalChanges() async {
        var office = SonosRoom(name: "Office", playerID: "office", groupID: "office-group", householdID: "home")
        let cloud = TestSonosController(seedRooms: [office])
        let model = VoiceRemoteViewModel(speechRecognizer: TestSpeechRecognizer(), sonosController: cloud,
                                         musicPlaybackService: TestMusicPlaybackService(), intentParser: IntentParser())
        await model.refreshRooms()
        let reading = expectation(description: "Discovery began before Spotify playback")
        var finishReading: CheckedContinuation<Void, Never>?
        await cloud.delayNextDiscovery { await withCheckedContinuation { finishReading = $0; reading.fulfill() } }
        let oldRead = Task { await model.refreshRooms() }
        await fulfillment(of: [reading], timeout: 2)
        await model.processTranscript("play jazz on Spotify")
        XCTAssertEqual(model.selectedRoom?.currentContent, "So What - Miles Davis")

        office.currentContent = "Changed in another controller"
        office.isPlaying = false
        await cloud.replaceDiscoveredRooms([office])
        await model.refreshRooms()
        finishReading?.resume()
        await oldRead.value
        XCTAssertEqual(model.selectedRoom, office)
    }

    func testPauseWithAnOlderDiscoveryInFlightKeepsTheFreshReadback() async {
        let office = SonosRoom(name: "Office", isPlaying: true)
        let cloud = TestSonosController(seedRooms: [office])
        let model = VoiceRemoteViewModel(speechRecognizer: TestSpeechRecognizer(), sonosController: cloud,
                                         musicPlaybackService: TestMusicPlaybackService(), intentParser: IntentParser())
        await model.refreshRooms()
        let reading = expectation(description: "Discovery captured the playing state")
        var finishReading: CheckedContinuation<Void, Never>?
        await cloud.delayNextDiscovery { await withCheckedContinuation { finishReading = $0; reading.fulfill() } }
        let refresh = Task { await model.refreshRooms() }
        await fulfillment(of: [reading], timeout: 2)
        await model.executeManual(.pause)
        finishReading?.resume()
        await refresh.value
        XCTAssertEqual(model.rooms.first?.isPlaying, false)
        XCTAssertTrue(model.statusText.contains("paused Office"))
    }

    func testConfirmedPauseReportsFailedReadbackAndKeepsLastKnownRooms() async {
        let office = SonosRoom(name: "Office", isPlaying: true)
        let cloud = TestSonosController(seedRooms: [office])
        let model = VoiceRemoteViewModel(speechRecognizer: TestSpeechRecognizer(), sonosController: cloud,
                                         musicPlaybackService: TestMusicPlaybackService(), intentParser: IntentParser())
        await model.refreshRooms()
        let reading = expectation(description: "An older room refresh is pending")
        var finishReading: CheckedContinuation<Void, Never>?
        await cloud.delayNextDiscovery { await withCheckedContinuation { finishReading = $0; reading.fulfill() } }
        let oldRead = Task { await model.refreshRooms() }
        await fulfillment(of: [reading], timeout: 2)
        await cloud.delayNextDiscovery { throw SonosControllerError.transportFailure("Speaker lookup timed out.") }
        await model.executeManual(.pause)
        finishReading?.resume()
        await oldRead.value

        let actual = await cloud.currentRooms()
        XCTAssertEqual(actual.first?.isPlaying, false)
        XCTAssertEqual(model.selectedRoom, office)
        XCTAssertEqual(model.statusText, "Test Sonos paused Office. The latest room status is unavailable. Speaker lookup timed out.")
    }

    func testFailedSpotifyReadbackAppliesConfirmedTrackOnlyToCurrentGroupMembers() async throws {
        let kitchen = SonosRoom(name: "Kitchen", playerID: "kitchen", groupID: "first", householdID: "home")
        let office = SonosRoom(name: "Office", playerID: "office", groupID: "second", householdID: "home")
        let cloud = TestSonosController(seedRooms: [kitchen, office])
        let music = TestMusicPlaybackService()
        let model = VoiceRemoteViewModel(speechRecognizer: TestSpeechRecognizer(), sonosController: cloud,
                                         musicPlaybackService: music, intentParser: IntentParser())
        await model.refreshRooms()
        model.updateSelectedRoom(id: kitchen.id)
        let movedOffice = SonosRoom(name: "Office", playerID: "office", groupID: "detached", householdID: "home", currentContent: "Office radio")
        let cabin = SonosRoom(name: "Cabin", playerID: "cabin", groupID: "everywhere", householdID: "vacation", currentContent: "Cabin radio")
        music.beforePlayback = { [weak model] in
            guard var groupedKitchen = await cloud.currentRooms().first(where: { $0.id == kitchen.id }) else {
                return XCTFail("The grouped readback was missing Kitchen")
            }
            groupedKitchen.volume = 47
            await cloud.replaceDiscoveredRooms([groupedKitchen, movedOffice, cabin])
            await model?.refreshRooms()
            model?.updateSelectedRoom(id: cabin.id)
            await cloud.delayNextDiscovery { throw SonosControllerError.transportFailure("Speaker lookup timed out.") }
        }
        await model.processTranscript("play jazz everywhere on Spotify")

        let updated = try XCTUnwrap(model.rooms.first { $0.id == kitchen.id })
        XCTAssertEqual(updated.volume, 47)
        XCTAssertEqual(updated.currentContent, "So What - Miles Davis")
        XCTAssertTrue(updated.isPlaying)
        XCTAssertEqual(model.rooms.first { $0.id == office.id }, movedOffice)
        XCTAssertEqual(model.selectedRoom, cabin)
        XCTAssertTrue(model.statusText.contains("Grouped all rooms. Playing So What"))
        XCTAssertTrue(model.statusText.contains("The latest room status is unavailable. Speaker lookup timed out."))
    }

    func testSupersededReadbackFailureKeepsNewerRoomStatus() async {
        let office = SonosRoom(name: "Office", playerID: "office", householdID: "home")
        let cloud = TestSonosController(seedRooms: [office])
        let music = TestMusicPlaybackService()
        let model = VoiceRemoteViewModel(speechRecognizer: TestSpeechRecognizer(), sonosController: cloud,
                                         musicPlaybackService: music, intentParser: IntentParser())
        await model.refreshRooms()
        let reading = expectation(description: "The post-command readback started")
        var finishReading: CheckedContinuation<Void, Never>?
        music.beforePlayback = { [weak model] in
            await model?.refreshRooms()
            await cloud.delayNextDiscovery {
                await withCheckedContinuation { finishReading = $0; reading.fulfill() }
                throw SonosControllerError.transportFailure("Old read failed.")
            }
        }
        let command = Task { await model.processTranscript("play jazz everywhere on Spotify") }
        await fulfillment(of: [reading], timeout: 2)
        let changed = SonosRoom(name: "Office", playerID: "office", groupID: "new", householdID: "home", currentContent: "Office radio")
        await cloud.replaceDiscoveredRooms([changed])
        await model.refreshRooms()
        let newerStatus = model.statusText
        finishReading?.resume()
        await command.value

        XCTAssertEqual(model.selectedRoom, changed)
        XCTAssertEqual(model.statusText, newerStatus)
        XCTAssertTrue(model.debugLog.contains { $0.contains("Grouped all rooms. Playing So What") })
        XCTAssertFalse(model.debugLog.contains { $0.contains("Old read failed.") })
    }

    func testCloudFallbackRetainsLocalPlayerOrRequiresASelection() async throws {
        for matchingPlayer in [true, false] {
            let bedroom = SpeakerFixture(playerID: "RINCON_BEDROOM", name: "Bedroom")
            let office = SpeakerFixture(playerID: "RINCON_OFFICE", name: "Office")
            _ = FixtureHousehold([[bedroom], [office]])
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let history = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: history)
            }
            defaults.set(office.host, forKey: "localSonos.seed")
            let local = LocalSystem(defaults: defaults, session: office.session(), backupDirectory: history)
            let cloudRooms = [
                SonosRoom(id: "cloud-bedroom", name: "Bedroom", playerID: bedroom.playerID, householdID: "cloud", isPlaying: true),
                SonosRoom(id: "cloud-office", name: "Office", playerID: matchingPlayer ? office.playerID : "other-player",
                          householdID: "cloud", isPlaying: true)
            ]
            let cloud = TestSonosController(seedRooms: cloudRooms)
            let model = VoiceRemoteViewModel(speechRecognizer: TestSpeechRecognizer(),
                                             sonosController: LocalFirstSonosController(local: local, cloud: cloud),
                                             musicPlaybackService: TestMusicPlaybackService(), intentParser: IntentParser(), local: local)
            await local.discover()
            await model.refreshRooms()
            model.updateSelectedRoom(id: office.playerID)
            XCTAssertEqual(model.selectedRoom?.id, office.playerID)

            local.seed = "unreachable speaker"
            await local.discover(force: true)
            XCTAssertFalse(local.online)
            await model.refreshRooms()
            await model.refreshRooms()
            XCTAssertEqual(model.selectedRoom?.id, matchingPlayer ? "cloud-office" : nil)
            await model.processTranscript("pause")
            let rooms = await cloud.currentRooms()
            XCTAssertEqual(rooms.first { $0.id == "cloud-bedroom" }?.isPlaying, true)
            XCTAssertEqual(rooms.first { $0.id == "cloud-office" }?.isPlaying, !matchingPlayer)
            // This explicit choice must also survive in the opposite direction.
            let cloudChoice = matchingPlayer ? "cloud-bedroom" : "cloud-office"
            model.updateSelectedRoom(id: cloudChoice)
            await model.refreshRooms()
            XCTAssertEqual(model.selectedRoom?.id, cloudChoice)
            local.seed = office.host
            await local.discover(force: true)
            await model.refreshRooms()
            await model.refreshRooms()
            if matchingPlayer {
                XCTAssertEqual(local.selectedMemberID, bedroom.playerID)
                XCTAssertEqual(model.selectedRoom?.id, bedroom.playerID)
            } else {
                XCTAssertNil(model.selectedRoom)
                await model.processTranscript("reverse queue")
                XCTAssertNil(local.confirmation)
                local.selectRoom(office.playerID)
                XCTAssertEqual(model.selectedRoom?.id, office.playerID)
            }

            // A later explicit choice in Rooms wins, even when it reselects a highlighted room.
            local.seed = "unreachable speaker"
            await local.discover(force: true)
            await model.refreshRooms()
            model.updateSelectedRoom(id: "cloud-bedroom")
            local.selectRoom(office.playerID)
            local.seed = office.host
            await local.discover(force: true)
            await model.refreshRooms()
            XCTAssertEqual(model.selectedRoom?.id, office.playerID)
        }
    }
}
