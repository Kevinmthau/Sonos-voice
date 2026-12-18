import MusicKit
import SwiftUI

/// Finds playlists and stations in Apple Music. Tapping one saves it, and tapping it again removes it.
/// Tapping a song offers to play or save the station Apple Music makes from it.
struct AddMusicView: View {
    @Environment(Remote.self) private var remote
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var browser = MusicBrowser()
    @State private var query = ""

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Add Music")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
                // The home screen's alert cannot show over this sheet.
                .alert("Sonos", isPresented: Binding(get: { remote.notice != nil }, set: { if !$0 { remote.notice = nil } })) {
                    Button("OK") {}
                } message: {
                    Text(remote.notice ?? "")
                }
        }
    }

    @ViewBuilder private var content: some View {
        switch browser.authorization {
        case .authorized:
            results
        case .notDetermined:
            ContentUnavailableView {
                Label("Connect Apple Music", systemImage: "music.note.list")
            } description: {
                Text("Allow access to find your playlists and stations. The music itself plays from the Apple Music account linked in Sonos.")
            } actions: {
                Button("Connect") { Task { await browser.connect() } }.buttonStyle(.borderedProminent)
            }
        default:
            ContentUnavailableView {
                Label("Apple Music Access Is Off", systemImage: "music.note.list")
            } description: {
                Text("Allow Media & Apple Music for this app in Settings to find your playlists and stations.")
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
                Label(problem, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.secondary)
            }
            if term.isEmpty, !browser.recent.isEmpty {
                Section("Recently Played") { rows(browser.recent) }
            }
            if term.isEmpty, !browser.recentSongs.isEmpty {
                Section("Recently Played Songs") { songRows(browser.recentSongs) }
            }
            if !mine.isEmpty {
                Section("Your Playlists") { rows(mine) }
            }
            if !term.isEmpty {
                Section("Apple Music") {
                    rows(browser.found)
                    if browser.searching {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Searching…").foregroundStyle(.secondary)
                        }
                    } else if browser.found.isEmpty, browser.foundSongs.isEmpty, browser.searchProblem == nil {
                        Text("Nothing in Apple Music matches “\(term)”.").foregroundStyle(.secondary)
                    }
                }
                if !browser.foundSongs.isEmpty {
                    Section("Songs") { songRows(browser.foundSongs) }
                }
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Playlists, stations and songs")
        .overlay {
            if browser.loading, browser.playlists.isEmpty, browser.recent.isEmpty, browser.recentSongs.isEmpty, term.isEmpty {
                ProgressView("Loading your music…")
            } else if !browser.loading, mine.isEmpty, browser.recent.isEmpty, browser.recentSongs.isEmpty, term.isEmpty, browser.loadProblem == nil {
                ContentUnavailableView("No Playlists Yet", systemImage: "music.note.list", description: Text("Search for a playlist, station or song."))
            }
        }
        .task { await browser.load() }
        .task(id: query) {
            // Wait for a pause in typing before asking Apple Music.
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled { await browser.search(query) }
        }
    }

    /// A song row opens a menu: play its station now, or keep the station in Music for later.
    private func songRows(_ songs: [SongChoice]) -> some View {
        ForEach(songs) { song in
            let saved = remote.isStationSaved(ofSong: song.catalogID)
            Menu {
                Button("Create Station", systemImage: "dot.radiowaves.left.and.right") {
                    remote.playStation(ofSong: song.catalogID, title: song.title)
                    if !remote.selection.isEmpty { dismiss() }
                }
                Button(saved ? "Remove Station from Music" : "Save Station to Music", systemImage: saved ? "minus.circle" : "plus.circle") {
                    Task { await remote.toggleStation(ofSong: song.catalogID) }
                }
            } label: {
                HStack(spacing: 12) {
                    Group {
                        if let artwork = song.artwork {
                            ArtworkImage(artwork, width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 7))
                        } else {
                            ArtworkTile(address: nil, size: 44)
                        }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(song.title).lineLimit(1)
                        Text(song.artist.isEmpty ? "Song" : "Song · \(song.artist)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: saved ? "checkmark.circle.fill" : "dot.radiowaves.left.and.right")
                        .font(.title3)
                        .foregroundStyle(saved ? AnyShapeStyle(.green) : AnyShapeStyle(.tint))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(saved ? "Station saved" : "")
            .accessibilityHint("Shows Create Station")
        }
    }

    private func rows(_ choices: [MusicChoice]) -> some View {
        ForEach(choices) { choice in
            let saved = remote.isSaved(choice.item)
            Button { remote.toggleSaved(choice.item) } label: {
                HStack(spacing: 12) {
                    Group {
                        if let artwork = choice.artwork {
                            ArtworkImage(artwork, width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 7))
                        } else {
                            ArtworkTile(kind: choice.item.kind, address: nil, size: 44)
                        }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(choice.item.title).lineLimit(1)
                        Text(choice.item.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: saved ? "checkmark.circle.fill" : "plus.circle")
                        .font(.title3)
                        .foregroundStyle(saved ? AnyShapeStyle(.green) : AnyShapeStyle(.tint))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(saved ? "Saved" : "Not saved")
        }
    }
}
