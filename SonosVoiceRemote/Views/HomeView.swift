import SwiftUI

/// The whole app: the rooms to play in, a search of Apple Music, the music played last, and what is playing.
struct HomeView: View {
    @Environment(Remote.self) private var remote
    @State private var query = ""
    @State private var searching = false
    @State private var editor: CustomStation?

    var body: some View {
        NavigationStack {
            List {
                RoomsSection()
                Section { searchButton }
                MusicSection(editor: $editor)
            }
            .animation(.default, value: remote.recentPlays.map(\.id))
            .animation(.default, value: remote.showsAllRooms)
            .refreshable { await remote.retry() }
            .safeAreaInset(edge: .bottom) {
                if !remote.selection.isEmpty { PlayerBar(editor: $editor) }
            }
            .navigationTitle("Sonos")
        }
        .accessibilityHidden(searching)
        // The search lies over the rooms and the music, which stay as they were.
        .overlay {
            if searching { search.transition(.opacity) }
        }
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

    /// Looks like a search field. The field to type in is at the top of the search, where the keyboard leaves room for results.
    private var searchButton: some View {
        Button { withAnimation(.easeOut(duration: 0.2)) { searching = true } } label: {
            Label("Search Apple Music", systemImage: "magnifyingglass")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var search: some View {
        NavigationStack {
            MusicSearch(query: $query, editor: $editor) { searching = false }
                .navigationTitle("Search").navigationBarTitleDisplayMode(.inline)
                .searchable(text: $query, isPresented: $searching, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Apple Music")
        }
    }
}

#if DEBUG
#Preview { HomeView().environment(Remote.sample()) }
#endif
