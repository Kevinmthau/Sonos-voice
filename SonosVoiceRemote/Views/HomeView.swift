import SwiftUI

/// The whole app: the rooms to play in, the saved music, and what is playing.
struct HomeView: View {
    @Environment(Remote.self) private var remote
    @State private var addingMusic = false

    var body: some View {
        @Bindable var remote = remote
        NavigationStack {
            List {
                RoomsSection()
                MusicSection(addingMusic: $addingMusic)
            }
            .navigationTitle("Sonos")
            .refreshable { await remote.retry() }
            .safeAreaInset(edge: .bottom) {
                if !remote.selection.isEmpty { PlayerBar() }
            }
            .sheet(isPresented: $addingMusic) { AddMusicView() }
            // While Add Music is open, its own alert shows the notice.
            .alert("Sonos", isPresented: Binding(get: { remote.notice != nil && !addingMusic }, set: { if !$0 { remote.notice = nil } })) {
                Button("OK") {}
            } message: {
                Text(remote.notice ?? "")
            }
        }
    }
}

#if DEBUG
#Preview { HomeView().environment(Remote.sample()) }
#endif
