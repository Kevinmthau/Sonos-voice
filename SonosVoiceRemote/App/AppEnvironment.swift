import Foundation

enum AppEnvironment {
    @MainActor
    static func makeViewModel(local: LocalSystem? = nil) -> VoiceRemoteViewModel {
        let appConfiguration = AppConfiguration.fromBundle()
        let openAIAPIKeyStore = OpenAIAPIKeyStore()

        let cloud = makeSonosController(appConfiguration: appConfiguration)
        return VoiceRemoteViewModel(
            speechRecognizer: makeSpeechRecognizer(openAIAPIKeyStore: openAIAPIKeyStore),
            sonosController: local.map { LocalFirstSonosController(local: $0, cloud: cloud) } ?? cloud,
            musicPlaybackService: makeMusicPlaybackService(appConfiguration: appConfiguration),
            intentParser: IntentParser(),
            openAIAPIKeyStore: openAIAPIKeyStore,
            local: local
        )
    }

    @MainActor
    static func makeSpeechRecognizer(openAIAPIKeyStore: any OpenAIAPIKeyStoring) -> any SpeechRecognizing {
        OpenAITranscriptionService(
            configuration: .directOpenAI,
            apiKeyStore: openAIAPIKeyStore
        )
    }

    @MainActor
    static func makeSonosController(appConfiguration: AppConfiguration) -> any SonosControlling {
        RealSonosController(configuration: .fromAppConfiguration(appConfiguration))
    }

    @MainActor
    static func makeMusicPlaybackService(appConfiguration: AppConfiguration) -> any MusicPlaybackServicing {
        SpotifyMusicPlaybackService(
            configuration: .fromAppConfiguration(appConfiguration)
        )
    }
}
