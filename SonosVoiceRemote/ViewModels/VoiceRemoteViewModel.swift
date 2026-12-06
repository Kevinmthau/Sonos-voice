import AVFoundation
import Combine
import Foundation
import SwiftUI

@MainActor
final class VoiceRemoteViewModel: ObservableObject {
    @Published private(set) var rooms: [SonosRoom] = []
    @Published private var preferredRoom: SonosRoom?
    private var localRevisionAtCloudChoice: UUID?
    @Published private(set) var connectionState = SonosConnectionState.unavailable("Checking Sonos controller...")
    @Published var selectedHouseholdID: String = ""
    @Published private(set) var transcript = ""
    @Published private(set) var parsedIntent: ParsedVoiceIntent?
    @Published private(set) var statusText = "Discovering Sonos rooms..."
    @Published private(set) var debugLog: [String] = []
    @Published private(set) var isRecording = false
    @Published private(set) var isExecuting = false
    @Published private(set) var isTranscribing = false
    @Published private(set) var permissionState: SpeechPermissionState = .unknown
    @Published private(set) var spotifyConnectionState = SpotifyConnectionState.authenticationRequired("Checking Spotify connection...")
    @Published private(set) var hasOpenAIAPIKey = false

    private let speechRecognizer: any SpeechRecognizing
    private let local: LocalSystem?
    private let intentParser: any IntentParsing
    private let connectionCoordinator: ConnectionCoordinator
    private let voiceCommandCoordinator: VoiceCommandCoordinator
    private var hasLoaded = false
    private var connectionGeneration = UUID()
    private var roomRefreshID = UUID()
    // A read started before Spotify confirmed playback may still return the old track.
    private var playbackDuringRoomRefresh: [SpotifyPlaybackUpdate]?

    private struct RecordingSession {
        let id = UUID()
        let roomID: String?
        let householdID: String?
    }
    @Published private var recording: RecordingSession?
    private var transcriptionTask: Task<String?, Error>?
    private var sceneActive = true
    private var waitingForActiveScene = false
    private var interruptionObserver: AnyCancellable?

    init(
        speechRecognizer: any SpeechRecognizing,
        sonosController: any SonosControlling,
        musicPlaybackService: any MusicPlaybackServicing,
        intentParser: any IntentParsing,
        openAIAPIKeyStore: any OpenAIAPIKeyStoring = OpenAIAPIKeyStore(),
        local: LocalSystem? = nil
    ) {
        self.local = local
        self.speechRecognizer = speechRecognizer
        self.intentParser = intentParser
        self.connectionCoordinator = ConnectionCoordinator(
            sonosController: sonosController,
            musicPlaybackService: musicPlaybackService,
            openAIAPIKeyStore: openAIAPIKeyStore
        )
        self.voiceCommandCoordinator = VoiceCommandCoordinator(
            sonosController: sonosController,
            musicPlaybackService: musicPlaybackService,
            local: local
        )
        if let member = local?.selectedMember, UserDefaults.standard.string(forKey: "voice.speakerConnection") != "cloud" {
            preferredRoom = SonosRoom(name: member.name, playerID: member.id, householdID: "lan")
        }
        interruptionObserver = NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      type == AVAudioSession.InterruptionType.began.rawValue else { return }
                self?.cancelRecording(reason: "Recording interrupted. Record the command again.")
            }
    }

    var selectedRoomID: String { selectedRoom?.id ?? "" }

    var selectedRoom: SonosRoom? {
        if let local, rooms.contains(where: { $0.householdID == "lan" }) {
            // Wait for a physical match or a newer local choice before enabling this target.
            guard localRevisionAtCloudChoice != local.roomChoiceRevision else { return nil }
            return rooms.first { $0.id == local.selectedMemberID }
        }
        guard let preferredRoom else { return rooms.first }
        if preferredRoom.householdID == "lan" {
            guard let playerID = preferredRoom.playerID else { return nil }
            let matches = rooms.filter { $0.playerID == playerID }
            return matches.count == 1 ? matches[0] : nil
        }
        return rooms.first { $0.id == preferredRoom.id && $0.householdID == preferredRoom.householdID }
    }

    var selectedRoomName: String {
        selectedRoom?.name ?? "No room selected"
    }

    var households: [SonosHousehold] {
        connectionState.households.sorted { $0.name < $1.name }
    }

    var selectedHouseholdName: String {
        connectionState.selectedHouseholdName
    }

    var householdSummaryText: String {
        if households.isEmpty {
            return connectionState.detail
        }

        return households.map(\.summary).joined(separator: "\n")
    }

    var authorizationURL: URL? {
        connectionState.authorizationURL
    }

    var spotifyStatusText: String {
        spotifyConnectionState.status.displayName
    }

    var roomSummaryText: String {
        if rooms.isEmpty {
            return "No Sonos rooms discovered yet."
        }

        return rooms.map(\.name).joined(separator: ", ")
    }

    var parsedIntentSummary: String {
        parsedIntent?.summary ?? "No parsed command yet."
    }

    var transcriptionSummaryText: String {
        let keyStatus = hasOpenAIAPIKey ? "OpenAI key saved." : "OpenAI key missing."
        return "\(speechRecognizer.sourceDescription). \(permissionState.statusMessage) \(keyStatus)"
    }

    var isMicrophoneToggleDisabled: Bool {
        (isExecuting || recording != nil) && !isRecording
    }

    func loadIfNeeded() async {
        guard !hasLoaded else { return }
        hasLoaded = true
        appendLog("App started with the real Sonos controller.")
        refreshOpenAIAPIKeyState()
        permissionState = await speechRecognizer.currentPermissionState()
        await refreshConnection()
        await refreshRooms()
        await refreshSpotifyConnection(updateStatus: false)
    }

    func refreshConnection() async {
        let generation = connectionGeneration
        let refresh = roomRefreshID
        let state = await connectionCoordinator.sonosConnectionState()
        guard generation == connectionGeneration, refresh == roomRefreshID else { return }
        applyConnectionState(state)
    }

    private enum RoomRefreshResult {
        case refreshed
        case unavailable(String)
        case superseded
    }

    func refreshRooms() async {
        _ = await refreshRooms(id: UUID(), applying: nil)
    }

    private func refreshRooms(id refresh: UUID, applying confirmedPlayback: SpotifyPlaybackUpdate?) async -> RoomRefreshResult {
        roomRefreshID = refresh
        playbackDuringRoomRefresh = confirmedPlayback.map { [$0] } ?? []
        defer {
            if roomRefreshID == refresh { playbackDuringRoomRefresh = nil }
        }
        let state = await connectionCoordinator.sonosConnectionState()
        guard refresh == roomRefreshID else { return .superseded }
        applyConnectionState(state, updateStatus: false)

        guard state.isReady else {
            replaceRooms([])
            statusText = state.detail
            appendLog(state.detail)
            return .unavailable(state.detail)
        }

        do {
            var discoveredRooms = try await connectionCoordinator.discoverRooms()
            guard refresh == roomRefreshID else { return .superseded }
            for playback in playbackDuringRoomRefresh ?? [] { playback.apply(to: &discoveredRooms) }
            replaceRooms(discoveredRooms)

            statusText = rooms.isEmpty
                ? "No Sonos rooms discovered."
                : "Ready. Found \(rooms.count) Sonos room\(rooms.count == 1 ? "" : "s")."
            if !rooms.isEmpty, selectedRoom == nil {
                statusText = "The selected speaker is unavailable. Choose a room."
            }
            appendLog(statusText)
            return .refreshed
        } catch {
            guard refresh == roomRefreshID else { return .superseded }
            // Preserve confirmed tracks only for players still displayed in the same group.
            for playback in playbackDuringRoomRefresh ?? [] { playback.apply(to: &rooms) }
            statusText = error.localizedDescription
            appendLog("Room discovery failed: \(error.localizedDescription)")
            return .unavailable(error.localizedDescription)
        }
    }

    func saveOpenAIAPIKey(_ apiKey: String) {
        connectionCoordinator.saveOpenAIAPIKey(apiKey)
        refreshOpenAIAPIKeyState()
        statusText = hasOpenAIAPIKey ? "OpenAI API key saved." : "OpenAI API key cleared."
        appendLog(statusText)
    }

    func clearOpenAIAPIKey() {
        connectionCoordinator.clearOpenAIAPIKey()
        refreshOpenAIAPIKeyState()
        statusText = "OpenAI API key cleared."
        appendLog(statusText)
    }

    func refreshSpotifyConnection(updateStatus: Bool = false) async {
        let state = await connectionCoordinator.spotifyConnectionState()
        applySpotifyConnectionState(state, updateStatus: updateStatus)
    }

    private func beginConnectionChange() -> UUID {
        cancelRecording()
        connectionGeneration = UUID()
        roomRefreshID = UUID()
        playbackDuringRoomRefresh = nil
        return connectionGeneration
    }

    func connectSonos() async {
        let generation = beginConnectionChange()
        do {
            let state = try await connectionCoordinator.connectSonos()
            guard generation == connectionGeneration else { return }
            applyConnectionState(state)
            statusText = state.detail
            appendLog(state.detail)
            await refreshRooms()
        } catch {
            guard generation == connectionGeneration else { return }
            statusText = error.localizedDescription
            appendLog("Sonos connection failed: \(error.localizedDescription)")
            let state = await connectionCoordinator.sonosConnectionState()
            guard generation == connectionGeneration else { return }
            applyConnectionState(state, updateStatus: false)
        }
    }

    func disconnectSonos() async {
        let generation = beginConnectionChange()
        let state = await connectionCoordinator.disconnectSonos()
        guard generation == connectionGeneration else { return }
        roomRefreshID = UUID()
        rooms = []
        preferredRoom = nil
        localRevisionAtCloudChoice = nil
        applyConnectionState(state)
        statusText = state.detail
        appendLog(state.detail)
    }

    func connectSpotify() async {
        do {
            statusText = "Starting Spotify sign-in..."
            let state = try await connectionCoordinator.connectSpotify()
            applySpotifyConnectionState(state)
            statusText = "Spotify authorization completed."
            appendLog(statusText)
        } catch {
            statusText = error.localizedDescription
            appendLog("Spotify authorization failed: \(error.localizedDescription)")
            await refreshSpotifyConnection(updateStatus: false)
        }
    }

    func disconnectSpotify() async {
        let state = await connectionCoordinator.disconnectSpotify()
        applySpotifyConnectionState(state)
        statusText = state.detail
        appendLog(state.detail)
    }

    func updateSelectedHousehold(id: String) async {
        let generation = beginConnectionChange()
        do {
            let state = try await connectionCoordinator.selectHousehold(id: id)
            guard generation == connectionGeneration else { return }
            rooms = []
            preferredRoom = nil
            localRevisionAtCloudChoice = nil
            applyConnectionState(state)
            appendLog("Selected Sonos household: \(state.selectedHouseholdName)")
            await refreshRooms()
        } catch {
            guard generation == connectionGeneration else { return }
            statusText = error.localizedDescription
            appendLog("Household selection failed: \(error.localizedDescription)")
        }
    }

    func handleIncomingURL(_ url: URL) async {
        if connectionCoordinator.canHandleSpotifyCallback(url) {
            do {
                let state = try await connectionCoordinator.handleSpotifyCallback(url)
                applySpotifyConnectionState(state)
                statusText = "Spotify authorization completed."
                appendLog(statusText)
            } catch {
                statusText = error.localizedDescription
                appendLog("Spotify authorization failed: \(error.localizedDescription)")
                await refreshSpotifyConnection(updateStatus: false)
            }
            return
        }

        let generation = connectionGeneration
        do {
            let state = try await connectionCoordinator.handleSonosCallback(url)
            guard generation == connectionGeneration else { return }
            applyConnectionState(state)
            statusText = "Sonos authorization completed."
            appendLog(statusText)
            await refreshRooms()
        } catch {
            guard generation == connectionGeneration else { return }
            statusText = error.localizedDescription
            appendLog("Sonos authorization failed: \(error.localizedDescription)")
            let state = await connectionCoordinator.sonosConnectionState()
            guard generation == connectionGeneration else { return }
            applyConnectionState(state, updateStatus: false)
        }
    }

    func toggleRecording() async {
        guard !isTranscribing else {
            statusText = "Transcription is still in progress."
            return
        }

        if isRecording {
            await stopRecordingAndExecute()
        } else {
            await startRecording()
        }
    }

    func executeManual(_ action: SonosAction) async {
        let intent = ParsedVoiceIntent(
            originalTranscript: action.displayName,
            action: action,
            targetRoom: selectedRoom?.name,
            contentQuery: nil,
            volumeValue: nil,
            scope: .singleRoom
        )

        parsedIntent = intent
        transcript = ""
        await execute(intent)
    }

    func processTranscript(_ transcript: String) async {
        let cleanedTranscript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        self.transcript = cleanedTranscript
        if let local, local.canControlVoiceLocally, !isExecuting {
            isExecuting = true
            do {
                if let message = try await local.specificVoiceCommand(cleanedTranscript, selectedPlayerID: selectedRoom?.playerID) {
                    await refreshRooms()
                    parsedIntent = nil
                    statusText = message
                    isExecuting = false
                    return
                }
            } catch {
                statusText = error.localizedDescription
                isExecuting = false
                return
            }
            isExecuting = false
        }
        parsedIntent = intentParser.parse(cleanedTranscript, availableRooms: rooms, selectedRoom: selectedRoom)

        guard let parsedIntent else {
            statusText = "I couldn't interpret that command."
            appendLog("Parser could not understand: \(cleanedTranscript)")
            return
        }

        await execute(parsedIntent)
    }

    func updateSelectedRoom(id: String) {
        guard let room = rooms.first(where: { $0.id == id }) else { return }
        if let local, room.householdID == "lan" {
            local.selectRoom(id)
        } else {
            preferredRoom = room
            localRevisionAtCloudChoice = local?.roomChoiceRevision
        }
        if let selectedRoom {
            appendLog("Selected room: \(selectedRoom.name)")
        }
    }

    func cancelRecording(reason: String? = nil) {
        guard recording != nil else { return }
        if let reason { appendLog("\(isTranscribing ? "Transcription" : "Recording") stopped. \(reason)") }
        recording = nil
        waitingForActiveScene = false
        transcriptionTask?.cancel()
        transcriptionTask = nil
        speechRecognizer.cancelTranscribing()
        isRecording = false
        isTranscribing = false
        transcript = ""
        parsedIntent = nil
        statusText = reason ?? "Voice command canceled."
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        sceneActive = phase == .active
        if sceneActive, waitingForActiveScene, let recording {
            beginCapture(recording)
        } else if phase == .background || (phase == .inactive && (isRecording || isTranscribing)) {
            cancelRecording()
        }
    }

    private func startRecording() async {
        guard recording == nil, !isExecuting else { return }
        let session = RecordingSession(roomID: selectedRoom?.id, householdID: selectedRoom?.householdID)
        recording = session
        if permissionState != .granted {
            let state = await speechRecognizer.requestPermissions()
            guard recording?.id == session.id else { return }
            permissionState = state
        }
        guard permissionState == .granted else {
            cancelRecording(reason: permissionState.statusMessage)
            return
        }
        // iOS can return permission before dismissing its prompt. Resume only on this same screen.
        if sceneActive {
            beginCapture(session)
        } else {
            waitingForActiveScene = true
        }
    }

    private func beginCapture(_ session: RecordingSession) {
        waitingForActiveScene = false
        transcript = ""
        parsedIntent = nil
        statusText = speechRecognizer.usesDeferredTranscription ? "Recording command..." : "Listening..."
        updateSpeechCommandContext()
        do {
            try speechRecognizer.startTranscribing(
                onUpdate: { [weak self] partial in
                    Task { @MainActor in
                        guard let self, self.recording?.id == session.id, self.isRecording else { return }
                        self.transcript = partial
                        self.parsedIntent = self.intentParser.parse(partial, availableRooms: self.rooms, selectedRoom: self.selectedRoom)
                    }
                },
                onError: { [weak self] message in
                    Task { @MainActor in
                        guard let self, self.recording?.id == session.id else { return }
                        self.cancelRecording(reason: message)
                    }
                }
            )
            isRecording = true
            appendLog("Speech recognition started with \(speechRecognizer.sourceDescription).")
        } catch {
            cancelRecording(reason: error.localizedDescription)
        }
    }

    private func stopRecordingAndExecute() async {
        guard let session = recording else { return }
        isRecording = false
        isTranscribing = true
        if speechRecognizer.usesDeferredTranscription { statusText = "Transcribing..." }

        let task = Task {
            try Task.checkCancellation()
            return try await speechRecognizer.stopTranscribing()
        }
        transcriptionTask = task
        do {
            let final = try await task.value
            guard recording?.id == session.id else { return }
            if let text = final?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                transcript = text
            }
        } catch {
            guard recording?.id == session.id else { return }
            cancelRecording(reason: error.localizedDescription)
            return
        }
        guard selectedRoom?.id == session.roomID, selectedRoom?.householdID == session.householdID else {
            cancelRecording(reason: "The selected room changed. Record the command again.")
            return
        }
        recording = nil
        transcriptionTask = nil
        isTranscribing = false
        appendLog("Speech recognition stopped.")

        let finalTranscript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !finalTranscript.isEmpty else {
            statusText = "No speech captured."
            return
        }
        guard !isExecuting else {
            statusText = "Command captured. Wait for the current Sonos command to finish."
            return
        }
        await processTranscript(finalTranscript)
    }

    private func execute(_ intent: ParsedVoiceIntent) async {
        guard !isExecuting else {
            statusText = "Wait for the current Sonos command to finish."
            appendLog("Skipped command while another command was running: \(intent.summary)")
            return
        }

        isExecuting = true
        defer { isExecuting = false }
        let generation = connectionGeneration
        let refresh = roomRefreshID
        let sourceRooms = rooms
        statusText = "Executing \(intent.action.displayName)..."
        appendLog("Executing intent: \(intent.summary)")

        do {
            let result = try await voiceCommandCoordinator.perform(
                intent,
                rooms: rooms,
                selectedRoom: selectedRoom
            )
            let spotifyState = voiceCommandCoordinator.takePendingSpotifyConnectionState()
            guard generation == connectionGeneration else { return }
            if let spotifyState {
                applySpotifyConnectionState(spotifyState, updateStatus: false)
            }
            var message = result.message
            let overlap = refresh != roomRefreshID || rooms != sourceRooms || playbackDuringRoomRefresh != nil
            if overlap, !result.updatedRooms.isEmpty {
                // Grouping or transport may have changed the speakers after the earlier read.
                let readback = UUID()
                let outcome = await refreshRooms(id: readback, applying: result.spotifyPlayback)
                guard generation == connectionGeneration else { return }
                switch readback == roomRefreshID ? outcome : .superseded {
                case .refreshed:
                    break
                case .unavailable(let detail):
                    message += " The latest room status is unavailable. \(detail)"
                case .superseded:
                    appendLog(message)
                    return
                }
            } else {
                if !result.updatedRooms.isEmpty { replaceRooms(result.updatedRooms) }
                if let playback = result.spotifyPlayback {
                    playback.apply(to: &rooms)
                    playbackDuringRoomRefresh?.append(playback)
                }
            }
            statusText = message
            appendLog(message)
        } catch {
            guard generation == connectionGeneration else { return }
            statusText = error.localizedDescription
            appendLog("Execution failed: \(error.localizedDescription)")
            if let spotifyState = await voiceCommandCoordinator.refreshSpotifyConnectionIfAuthenticationRequired(error) {
                applySpotifyConnectionState(spotifyState, updateStatus: false)
            }
        }

    }

    private func replaceRooms(_ newRooms: [SonosRoom]) {
        // Keep the physical player across temporary unavailability and repeated cloud refreshes.
        if let selectedRoom, selectedRoom.householdID == "lan" { preferredRoom = selectedRoom }
        rooms = newRooms.sorted { $0.name < $1.name }
        reconcileCloudRoomOnLAN()
        if preferredRoom == nil { preferredRoom = selectedRoom }
        updateSpeechCommandContext()
    }

    func reconcileCloudRoomOnLAN() {
        guard let revision = localRevisionAtCloudChoice, let local,
              rooms.contains(where: { $0.householdID == "lan" }) else { return }
        // A room picked in Music or Rooms after the cloud choice takes precedence.
        if revision != local.roomChoiceRevision {
            localRevisionAtCloudChoice = nil
            return
        }
        guard let playerID = preferredRoom?.playerID else { return }
        let matches = rooms.filter { $0.playerID == playerID }
        guard matches.count == 1, let room = matches.first else { return }
        if local.selectedMemberID != room.id { local.selectRoom(room.id) }
        if local.selectedMemberID == room.id {
            localRevisionAtCloudChoice = nil
            preferredRoom = room
        }
    }

    private func applyConnectionState(_ state: SonosConnectionState, updateStatus: Bool = true) {
        connectionState = state
        selectedHouseholdID = state.selectedHouseholdID ?? state.households.first?.id ?? ""

        if updateStatus {
            statusText = state.detail
        }
    }

    private func applySpotifyConnectionState(_ state: SpotifyConnectionState, updateStatus: Bool = true) {
        spotifyConnectionState = state

        if updateStatus {
            statusText = state.detail
        }
    }

    private func refreshOpenAIAPIKeyState() {
        hasOpenAIAPIKey = connectionCoordinator.hasOpenAIAPIKey()
    }

    private func updateSpeechCommandContext() {
        (speechRecognizer as? VoiceCommandContextUpdating)?.updateCommandContext(roomNames: rooms.map(\.name))
    }

    private func appendLog(_ message: String) {
        let line = AppLogger.makeLine(message)
        AppLogger.write(line)
        debugLog.insert(line, at: 0)
        debugLog = Array(debugLog.prefix(8))
    }
}
