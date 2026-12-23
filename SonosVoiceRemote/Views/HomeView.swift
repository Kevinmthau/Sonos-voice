import SwiftUI

/// The whole app: the rooms to play in, the saved music, and what is playing.
struct HomeView: View {
    @Environment(Remote.self) private var remote
    @State private var addingMusic = false
    @State private var editor: CustomStation?

    var body: some View {
        NavigationStack {
            List {
                RoomsSection()
                MusicSection(addingMusic: $addingMusic, editor: $editor)
            }
            .navigationTitle("Sonos")
            .refreshable { await remote.retry() }
            .safeAreaInset(edge: .bottom) {
                if !remote.selection.isEmpty { PlayerBar(editor: $editor) }
            }
            .sheet(isPresented: $addingMusic) { AddMusicView() }
            .sheet(item: $editor) { CustomStationEditor(station: $0) }
            .modifier(SonosNotice(active: !addingMusic, editor: $editor))
        }
    }
}

/// Add Music can be open when a refill runs out of songs. Offer to edit the station on either screen.
struct SonosNotice: ViewModifier {
    @Environment(Remote.self) private var remote
    let active: Bool
    @Binding var editor: CustomStation?

    func body(content: Content) -> some View {
        content.alert("Sonos", isPresented: Binding(get: {
            active && editor == nil && remote.notice != nil
        }, set: { shown in
            if !shown {
                remote.notice = nil
                remote.stationToEdit = nil
            }
        })) {
            if let station = remote.stationToEdit {
                Button("Edit Station") { editor = station }
            }
            Button("OK") {}
        } message: {
            Text(remote.notice ?? "")
        }
    }
}

#if DEBUG
#Preview { HomeView().environment(Remote.sample()) }
#endif
