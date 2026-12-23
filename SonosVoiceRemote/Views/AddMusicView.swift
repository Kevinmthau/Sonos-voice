import MusicKit
import SwiftUI

/// Finds playlists, albums, songs and stations in Apple Music, to save them for the home screen.
struct AddMusicView: View {
    @Environment(Remote.self) private var remote
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var browser = MusicBrowser()
    @State private var query = ""
    @State private var selectedSong: SongChoice?
    @State private var draft: CustomStation?
    @State private var startingStation = false

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Add Music")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
        .overlay {
            if selectedSong != nil {
                ProgressView("Finding song in Apple Music…")
                    .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .task(id: selectedSong?.id) {
            guard let song = selectedSong else { return }
            let station = await remote.customStationOfLibrarySong(song)
            guard !Task.isCancelled else { return }
            selectedSong = nil
            draft = station
        }
        .sheet(item: $draft, onDismiss: { if startingStation { dismiss() } }) { station in
            CustomStationEditor(station: station) { startingStation = true }
        }
        .modifier(SonosNotice(active: !startingStation, editor: $draft))
    }

    private func makeStation(_ song: SongChoice) { selectedSong = song }

    @ViewBuilder private var content: some View {
        switch browser.authorization {
        case .authorized:
            results
        case .notDetermined:
            ContentUnavailableView {
                Label("Connect Apple Music", systemImage: "music.note.list")
            } description: {
                Text("Allow access to find your playlists, albums, songs and stations. The music itself plays from the Apple Music account linked in Sonos.")
            } actions: {
                Button("Connect") { Task { await browser.connect() } }.buttonStyle(.borderedProminent)
            }
        default:
            ContentUnavailableView {
                Label("Apple Music Access Is Off", systemImage: "music.note.list")
            } description: {
                Text("Allow Media & Apple Music for this app in Settings to find your playlists, albums, songs and stations.")
            } actions: {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
        }
    }

    private var results: some View {
        let term = query.trimmingCharacters(in: .whitespaces)
        let mine = term.isEmpty ? browser.playlists : browser.playlists.filter { $0.item.title.localizedCaseInsensitiveContains(term) }
        return List {
            // A search looks through the listener's own playlists too, so it matters there as well that they could not be loaded.
            ForEach([browser.loadProblem, term.isEmpty ? nil : browser.searchProblem].compactMap { $0 }, id: \.self) { problem in
                ProblemLabel(problem)
            }
            if term.isEmpty {
                Section("Your Library") {
                    NavigationLink { LibraryView(.albums, createCustomStation: makeStation) { dismiss() } } label: { Label("Albums", systemImage: "square.stack") }
                    NavigationLink { LibraryView(.songs, createCustomStation: makeStation) { dismiss() } } label: { Label("Songs", systemImage: "music.note") }
                }
            }
            if term.isEmpty, browser.playlists.isEmpty, browser.recent.isEmpty, browser.recentSongs.isEmpty {
                if browser.loading {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Loading your music…").foregroundStyle(.secondary)
                    }
                } else if browser.loadProblem == nil {
                    Text("You have no playlists yet. Search for a playlist, album, song or station.").foregroundStyle(.secondary)
                }
            }
            if term.isEmpty, !browser.recent.isEmpty {
                Section("Recently Played") { ChoiceRows(choices: browser.recent) }
            }
            if term.isEmpty, !browser.recentSongs.isEmpty {
                Section("Recently Played Songs") { SongRows(songs: browser.recentSongs, createCustomStation: makeStation) { dismiss() } }
            }
            if !mine.isEmpty {
                Section("Your Playlists") { ChoiceRows(choices: mine) }
            }
            if !term.isEmpty {
                let limit = MusicBrowser.ownMatchLimit
                if !browser.ownAlbums.albums.isEmpty || browser.ownAlbums.count > limit {
                    Section("Your Albums") {
                        ChoiceRows(choices: Array(browser.ownAlbums.albums.prefix(limit)))
                        if browser.ownAlbums.count > limit {
                            NavigationLink("All Matching Albums") { LibraryView(.albums, matching: term, createCustomStation: makeStation) { dismiss() } }
                        }
                    }
                }
                // The first few may all be songs Sonos cannot be asked for, with others behind them.
                if !browser.ownSongs.songs.isEmpty || browser.ownSongs.count > limit {
                    Section("Your Songs") {
                        SongRows(songs: Array(browser.ownSongs.songs.prefix(limit)), createCustomStation: makeStation) { dismiss() }
                        if browser.ownSongs.count > limit {
                            NavigationLink("All Matching Songs") { LibraryView(.songs, matching: term, createCustomStation: makeStation) { dismiss() } }
                        }
                    }
                }
                let hasNoMatches = browser.found.isEmpty && browser.foundAlbums.isEmpty && browser.foundSongs.isEmpty && browser.searchProblem == nil
                if browser.searching || hasNoMatches || !browser.found.isEmpty {
                    Section("Apple Music") {
                        ChoiceRows(choices: browser.found)
                        if browser.searching {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("Searching…").foregroundStyle(.secondary)
                            }
                        } else if hasNoMatches {
                            Text("Nothing in Apple Music matches “\(term)”.").foregroundStyle(.secondary)
                        }
                    }
                }
                if !browser.foundAlbums.isEmpty {
                    Section("Albums on Apple Music") { ChoiceRows(choices: browser.foundAlbums) }
                }
                if !browser.foundSongs.isEmpty {
                    Section("Songs on Apple Music") { SongRows(songs: browser.foundSongs, createCustomStation: makeStation) { dismiss() } }
                }
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Playlists, albums, songs and stations")
        .task { await browser.load() }
        .task(id: query) {
            // Wait for a pause in typing before asking Apple Music.
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled { await browser.search(query) }
        }
    }
}
