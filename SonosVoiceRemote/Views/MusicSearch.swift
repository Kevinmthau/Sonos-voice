import MusicKit
import SwiftUI

/// What Apple Music has for the text typed on the home screen. Tapping an item plays it in the chosen rooms and closes the
/// search. Until something is typed, the saved custom stations are here.
struct MusicSearch: View {
    @Environment(Remote.self) private var remote
    @Environment(\.openURL) private var openURL
    let query: String
    @Binding var editor: CustomStation?
    let close: () -> Void
    @State private var browser = MusicBrowser()
    /// The text the results are for.
    @State private var completed = ""

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        List {
            if browser.authorization == .authorized {
                if !term.isEmpty {
                    results
                } else if !remote.customStations.isEmpty {
                    Section("Your Custom Stations") {
                        ForEach(remote.customStations) { CustomStationRow(station: $0, editor: $editor, onPlay: close) }
                    }
                }
            }
        }
        .overlay { message }
        .task(id: "\(browser.authorization) \(term)") {
            // Wait for a pause in typing before asking Apple Music.
            if !term.isEmpty { try? await Task.sleep(for: .milliseconds(350)) }
            guard !Task.isCancelled else { return }
            await browser.search(term)
            if !Task.isCancelled { completed = term }
        }
    }

    @ViewBuilder private var results: some View {
        if let problem = browser.searchProblem { ProblemLabel(problem) }
        section("Stations and Playlists", browser.found)
        section("Albums", browser.foundAlbums)
        if !browser.foundSongs.isEmpty {
            Section("Songs") {
                ForEach(browser.foundSongs) { SongRow(song: $0, editor: $editor, onPlay: close) }
            }
        }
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
                if remote.customStations.isEmpty {
                    ContentUnavailableView("Search Apple Music", systemImage: "magnifyingglass",
                                           description: Text("Find a playlist, album, song or station, then tap it to play it."))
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
