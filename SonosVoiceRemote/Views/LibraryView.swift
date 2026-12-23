import SwiftUI

/// All albums or songs in the listener's library, to save from.
struct LibraryView: View {
    @State private var library: LibraryMusic
    @State private var query: String
    private let createCustomStation: (SongChoice) -> Void
    private let close: () -> Void

    /// `query` is what to look for at first. `close` closes the Add Music sheet.
    init(_ kind: LibraryMusic.Kind, matching query: String = "", createCustomStation: @escaping (SongChoice) -> Void, close: @escaping () -> Void) {
        _library = State(initialValue: LibraryMusic(kind))
        _query = State(initialValue: query)
        self.createCustomStation = createCustomStation
        self.close = close
    }

    private var title: String { library.kind == .albums ? "Your Albums" : "Your Songs" }
    private var isEmpty: Bool { library.items.albums.isEmpty && library.items.songs.isEmpty }

    var body: some View {
        List {
            if let problem = library.problem { retry(problem) { await library.load(matching: query) } }
            ChoiceRows(choices: library.items.albums)
            SongRows(songs: library.items.songs, createCustomStation: createCustomStation, close: close)
            if let problem = library.pageProblem {
                retry(problem) { await library.loadMore() }
            } else if !library.isComplete, library.problem == nil || library.items.count > 0 {
                // Coming into view, this reads the next page. It is a new row for each, so that it does so again.
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .id("\(library.items.count) \(library.term)")
                    .task { await library.loadMore() }
            }
        }
        .overlay {
            if library.isComplete, isEmpty, library.problem == nil {
                if library.items.count > 0 {
                    ContentUnavailableView("Nothing Sonos Can Play", systemImage: "music.note.list",
                                           description: Text("The songs found here are not from Apple Music, so Sonos cannot be asked for them."))
                } else if library.term.isEmpty {
                    ContentUnavailableView(library.kind == .albums ? "No Albums in Your Library" : "No Songs in Your Library", systemImage: "music.note.list",
                                           description: Text("What you add to your library in Apple Music appears here."))
                } else {
                    ContentUnavailableView.search(text: library.term)
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done", action: close) }
        }
        .refreshable { await library.load(matching: query) }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: title)
        .task(id: query) {
            // Wait for a pause in typing. The first time there is nothing to wait for.
            if library.items.count > 0 || library.isComplete { try? await Task.sleep(for: .milliseconds(350)) }
            if !Task.isCancelled { await library.load(matching: query) }
        }
    }

    private func retry(_ problem: String, _ action: @escaping () async -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ProblemLabel(problem)
            Button("Try Again") { Task { await action() } }
        }
    }
}

/// Says why music could not be loaded.
struct ProblemLabel: View {
    private let problem: String
    init(_ problem: String) { self.problem = problem }

    var body: some View {
        Label(problem, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.secondary)
    }
}
