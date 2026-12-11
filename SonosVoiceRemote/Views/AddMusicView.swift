import MusicKit
import SwiftUI

/// Finds playlists and stations in Apple Music. Tapping one saves it, and tapping it again removes it.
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
            if let problem = browser.problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.secondary)
            }
            if term.isEmpty, !browser.recent.isEmpty {
                Section("Recently Played") { rows(browser.recent) }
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
                    } else if browser.found.isEmpty, browser.problem == nil {
                        Text("No playlists or stations match “\(term)”.").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Playlists and stations")
        .overlay {
            if browser.loading, browser.playlists.isEmpty, browser.recent.isEmpty, term.isEmpty {
                ProgressView("Loading your music…")
            } else if !browser.loading, mine.isEmpty, browser.recent.isEmpty, term.isEmpty, browser.problem == nil {
                ContentUnavailableView("No Playlists Yet", systemImage: "music.note.list", description: Text("Search for a playlist or station to save."))
            }
        }
        .task { await browser.load() }
        .task(id: query) {
            // Wait for a pause in typing before asking Apple Music.
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled { await browser.search(query) }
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
