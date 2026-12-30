import SwiftUI

/// The whole app: a search of Apple Music, the rooms to play in, the music played last, and what is playing.
struct HomeView: View {
    @Environment(Remote.self) private var remote
    @State private var query = ""
    @State private var searching = false
    @State private var editor: CustomStation?

    var body: some View {
        NavigationStack {
            List {
                RoomsSection()
                MusicSection(editor: $editor)
            }
            .animation(.default, value: remote.recentPlays.map(\.id))
            .refreshable { await remote.retry() }
            .safeAreaInset(edge: .bottom) {
                if !remote.selection.isEmpty { PlayerBar(editor: $editor) }
            }
            .accessibilityHidden(searching)
            // The search lies over the rooms and the music, which stay as they were.
            .overlay {
                if searching { MusicSearch(query: query, editor: $editor) { searching = false } }
            }
            .navigationTitle("Sonos")
            .searchable(text: $query, isPresented: $searching, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Apple Music")
            .onChange(of: searching) { _, isOpen in if !isOpen { query = "" } }
            .sheet(item: $editor) { station in
                CustomStationEditor(station: station) { searching = false }
            }
            .alert("Sonos", isPresented: Binding(get: { editor == nil && remote.notice != nil }, set: { shown in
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
}

#if DEBUG
#Preview { HomeView().environment(Remote.sample()) }
#endif
