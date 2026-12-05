import SwiftUI

@main
@MainActor
struct SonosVoiceRemoteApp: App {
    @State private var local: LocalSystem
    @State private var music = AppleMusicLibrary()
    @StateObject private var viewModel: VoiceRemoteViewModel

    init() {
        let system = LocalSystem()
        _local = State(initialValue: system)
        _viewModel = StateObject(wrappedValue: AppEnvironment.makeViewModel(local: system))
    }

    var body: some Scene {
        WindowGroup {
            if ProcessInfo.processInfo.environment["SONOS_UNIT_TEST_HOST"] == "1" {
                Color.clear
            } else {
                LocalPlaybackView(voice: viewModel)
                    .environment(local)
                    .environment(music)
                    .onOpenURL { url in
                        Task {
                            await viewModel.handleIncomingURL(url)
                        }
                    }
            }
        }
    }
}
