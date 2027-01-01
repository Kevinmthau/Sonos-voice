import MusicKit
import SwiftUI

/// What Apple Music has for the text typed on the home screen. Tapping an item plays it in the chosen rooms and closes the
/// search. Until something is typed, the last searches and the saved custom stations are here.
struct MusicSearch: View {
    @Environment(Remote.self) private var remote
    @Environment(\.openURL) private var openURL
    @Binding var query: String
    @Binding var editor: CustomStation?
    let close: () -> Void
    @State private var browser = MusicBrowser()
    /// The text the results are for.
    @State private var completed = ""
    /// The text last typed. It stays when the field is emptied.
    @State private var typed = ""

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        List {
            if browser.authorization == .authorized {
                if !term.isEmpty {
                    results
                } else {
                    suggestions
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .overlay { message }
        .task(id: "\(browser.authorization) \(term)") {
            // The field can change before this search is cancelled, so the results are kept for the text they were asked for.
            let text = term
            // Wait for a pause in typing before asking Apple Music.
            if !text.isEmpty { try? await Task.sleep(for: .milliseconds(350)) }
            guard !Task.isCancelled else { return }
            await browser.search(text)
            if !Task.isCancelled { completed = text }
        }
        // Results come while the listener types, so a search is kept only once it is over: the field is empty again, or the
        // search has closed.
        .onChange(of: term) { _, text in if text.isEmpty { keepSearch() } else { typed = text } }
        .onDisappear { keepSearch() }
    }

    /// Remembers the text last typed, if Apple Music had anything for it. While its results are still to come, those of an
    /// earlier text are listed, which can be the beginning of a word.
    private func keepSearch() {
        if completed == typed, !browser.isEmpty { remote.noteSearch(typed) }
    }

    /// What to choose from before anything is typed.
    @ViewBuilder private var suggestions: some View {
        if !remote.recentSearches.isEmpty {
            Section("Recent Searches") {
                ForEach(remote.recentSearches, id: \.self) { text in
                    Button { query = text } label: {
                        Label {
                            Text(text).lineLimit(1)
                        } icon: {
                            Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Searches again")
                }
            }
        }
        if !remote.customStations.isEmpty {
            Section("Your Custom Stations") {
                ForEach(remote.customStations) { CustomStationRow(station: $0, editor: $editor, onPlay: close) }
            }
        }
    }

    @ViewBuilder private var results: some View {
        if let problem = browser.searchProblem { ProblemLabel(problem) }
        // Only the best match is shown, so the songs stay in view above the keyboard.
        if let artist = browser.foundArtists.first {
            Section("Artist") {
                ArtistRow(catalogID: artist.id.rawValue, name: artist.name, artwork: artist.artwork, editor: $editor, onPlay: close)
            }
        }
        if !browser.foundSongs.isEmpty {
            Section("Top Songs") {
                ForEach(browser.foundSongs.prefix(10)) { SongRow(song: $0, editor: $editor, onPlay: close) }
            }
        }
        section("Playlists", browser.foundPlaylists)
        section("Albums", browser.foundAlbums)
        section("Stations", browser.foundStations)
    }

    @ViewBuilder private func section(_ title: String, _ choices: [MusicChoice]) -> some View {
        if !choices.isEmpty {
            Section(title) {
                ForEach(choices) { choice in
                    MusicRow(item: choice.item, onPlay: close) { FoundArtwork(kind: choice.item.kind, artwork: choice.artwork) }
                }
            }
        }
    }

    /// What to show while there is nothing to list.
    @ViewBuilder private var message: some View {
        switch browser.authorization {
        case .authorized:
            if term.isEmpty {
                if remote.customStations.isEmpty, remote.recentSearches.isEmpty {
                    ContentUnavailableView("Search Apple Music", systemImage: "magnifyingglass",
                                           description: Text("Find a song, playlist or album to play, or an artist to make a station from."))
                }
            } else if browser.isEmpty, browser.searchProblem == nil {
                if completed == term { ContentUnavailableView.search(text: term) } else { ProgressView("Searching…") }
            }
        case .notDetermined:
            ContentUnavailableView {
                Label("Connect Apple Music", systemImage: "music.note.list")
            } description: {
                Text("Allow access to search Apple Music. The music itself plays from the Apple Music account linked in Sonos.")
            } actions: {
                Button("Connect") { Task { await browser.authorize() } }.buttonStyle(.borderedProminent)
            }
        default:
            ContentUnavailableView {
                Label("Apple Music Access Is Off", systemImage: "music.note.list")
            } description: {
                Text("Allow Media & Apple Music for this app in Settings to search Apple Music.")
            } actions: {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
        }
    }
}
