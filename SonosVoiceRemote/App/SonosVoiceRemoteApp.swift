import SwiftUI

@main
struct SonosVoiceRemoteApp: App {
    @State private var remote: Remote
    @Environment(\.scenePhase) private var scenePhase
    /// Unit tests are hosted by the app. They bring their own speakers, so the app itself stays idle.
    private let hostingTests = ProcessInfo.processInfo.environment["SONOS_UNIT_TEST_HOST"] == "1"

    init() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-sample") {
            _remote = State(initialValue: .sample())
            return
        }
        #endif
        _remote = State(initialValue: Remote())
    }

    var body: some Scene {
        WindowGroup {
            if hostingTests {
                Color.clear
            } else {
                HomeView().environment(remote)
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active, !hostingTests { remote.activate() } else { remote.deactivate() }
        }
    }
}
