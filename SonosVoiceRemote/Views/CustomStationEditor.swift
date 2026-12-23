import MusicKit
import SwiftUI

/// A private draft keeps edits out of the playing station until the listener saves them.
struct CustomStationEditor: View {
    @Environment(Remote.self) private var remote
    @Environment(\.dismiss) private var dismiss
    @State private var station: CustomStation
    @State private var size = PresentationDetent.fraction(0.74)
    @State private var expanded = false
    @State private var confirmingClear = false
    /// Add Music closes as well when the listener chooses Play.
    private let onPlay: () -> Void

    init(station: CustomStation, onPlay: @escaping () -> Void = {}) {
        _station = State(initialValue: station)
        self.onPlay = onPlay
    }

    private var saved: Bool { remote.customStations.contains { $0.id == station.id } }
    private var name: String { station.name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var incomplete: Bool { station.seeds.isEmpty || name.isEmpty }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Station name", text: $station.name)
                        .accessibilityLabel("Station name")
                        .submitLabel(.done)
                }
                Section {
                    ForEach(station.seeds) { seed in
                        HStack {
                            SeedLabel(seed: seed)
                            Button {
                                station.seeds.removeAll { $0.id == seed.id }
                            } label: {
                                Image(systemName: "minus.circle").foregroundStyle(.red).frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(seed.title)")
                        }
                    }
                    NavigationLink {
                        SeedSearch(seeds: $station.seeds)
                            .onAppear { size = .large }
                    } label: {
                        Label("Add Song or Artist", systemImage: "plus")
                    }
                } header: {
                    Text("Based on")
                } footer: {
                    if station.seeds.isEmpty { Text("Choose at least one song or artist.") }
                }
                Section {
                    DisclosureGroup("Station Settings", isExpanded: $expanded) { settings }
                        .onChange(of: expanded) { _, open in if open { size = .large } }
                } footer: {
                    Text("Sonos keeps playing queued songs while you’re away. History covers only plays this iPhone could observe.")
                }
                Section {
                    Button(saved ? "Save & Play" : "Play Now", systemImage: "play.fill") { finish(play: true) }
                        .disabled(incomplete || remote.selection.isEmpty)
                } footer: {
                    if remote.selection.isEmpty { Text("Choose a room on the home screen to play.") }
                    else if saved { Text("Tap Save above to change future picks and keep the current queue.") }
                    else { Text("Play once, or tap Save above to keep this station without playing it.") }
                }
            }
            .navigationTitle(saved ? "Edit Station" : "Custom Station")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { finish(play: false) }.disabled(incomplete)
                }
            }
        }
        .presentationDetents([.fraction(0.74), .large], selection: $size)
    }

    @ViewBuilder private var settings: some View {
        Picker("Variety", selection: $station.variety) {
            ForEach(StationVariety.allCases, id: \.self) { Text($0.rawValue.capitalized) }
        }
        VStack(alignment: .leading, spacing: 4) {
            Text("Discovery")
            Slider(value: $station.discovery, in: 0...1, step: 0.05)
                .accessibilityLabel("Discovery")
                .accessibilityValue("\(Int((station.discovery * 100).rounded())) percent toward new to me")
            HStack {
                Text("Familiar")
                Spacer()
                Text("New to Me")
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        Picker("Avoid repeats", selection: $station.repeatDays) {
            ForEach([7, 30, 90], id: \.self) { Text("\($0) days") }
        }
        .accessibilityLabel("Avoid repeating a recording")
        Picker("Same artist gap", selection: $station.artistMinutes) {
            ForEach([30, 60, 120], id: \.self) { Text("\($0) min") }
        }
        .accessibilityLabel("Space out the same artist")
        Button("Clear Listening History", role: .destructive) { confirmingClear = true }
            .confirmationDialog("Clear listening history?", isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("Clear History", role: .destructive) { remote.clearStationHistory() }
            } message: {
                Text("This clears history on this iPhone for all custom stations and Sonos systems. Your stations and ratings stay saved.")
            }
    }

    private func finish(play: Bool) {
        guard !incomplete else { return }
        station.name = name
        if saved || !play { remote.saveCustomStation(station) }
        if play {
            onPlay()
            remote.playCustomStation(station)
        }
        dismiss()
    }
}

private struct SeedLabel: View {
    let seed: StationSeed

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: seed.kind == .artist ? "person.fill" : "music.note")
                .frame(width: 24).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(seed.title.isEmpty ? "Apple Music Song" : seed.title).lineLimit(2)
                Text(seed.kind == .artist ? "Artist" : seed.artist.isEmpty ? "Song" : seed.artist)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }
}

/// Uses the same library and Apple Music search as Add Music. More than one result can be picked.
private struct SeedSearch: View {
    @Environment(Remote.self) private var remote
    @Environment(\.dismiss) private var dismiss
    @Binding var seeds: [StationSeed]
    @State private var browser = MusicBrowser()
    @State private var query = ""
    @State private var completed = ""
    @State private var artists = false

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        List {
            Picker("Search for", selection: $artists) {
                Text("Songs").tag(false)
                Text("Artists").tag(true)
            }
            .pickerStyle(.segmented)
            if remote.isSample {
                sampleMatches
            } else if browser.authorization != .authorized {
                ProblemLabel("Allow Media & Apple Music in Settings to search for songs and artists.")
            } else if term.isEmpty {
                Text("Search Apple Music, then tap the songs or artists you want to add.").foregroundStyle(.secondary)
            } else if term != completed {
                ProgressView("Searching…")
            } else {
                if let problem = browser.searchProblem { ProblemLabel(problem) }
                matches
            }
        }
        .navigationTitle("Add to Station")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Songs and artists")
        .task(id: term) {
            guard !remote.isSample else { return }
            completed = ""
            if browser.authorization == .notDetermined { await browser.authorize() }
            let wanted = term
            guard browser.authorization == .authorized, !wanted.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await browser.search(wanted, forStation: true)
            if !Task.isCancelled { completed = wanted }
        }
    }

    private var sampleMatches: some View {
        let sample = [
            StationSeed(kind: .song, catalogID: "268443131", title: "Blue in Green", artist: "Miles Davis"),
            StationSeed(kind: .song, catalogID: "sample-song", title: "My Favorite Things", artist: "John Coltrane"),
            StationSeed(kind: .artist, catalogID: "sample-miles", title: "Miles Davis"),
            StationSeed(kind: .artist, catalogID: "sample-john", title: "John Coltrane")
        ]
        let filtered = sample.filter {
            ($0.kind == .artist) == artists && (term.isEmpty || ($0.title + " " + $0.artist).localizedCaseInsensitiveContains(term))
        }
        return ForEach(filtered) { row($0) }
    }

    @ViewBuilder private var matches: some View {
        let own = browser.ownSongs.songs.compactMap(songSeed)
        let songs = browser.foundSongs.compactMap(songSeed)
        let performers = browser.foundArtists.map { StationSeed(kind: .artist, catalogID: $0.id.rawValue, title: $0.name) }
        if artists {
            ForEach(performers) { row($0) }
        } else {
            if !own.isEmpty { Section("Your Songs") { ForEach(own) { row($0) } } }
            if !songs.isEmpty { Section("Songs on Apple Music") { ForEach(songs) { row($0) } } }
        }
        if browser.searchProblem == nil, artists ? performers.isEmpty : own.isEmpty && songs.isEmpty {
            Text(artists ? "No matching artists." : "No matching songs.").foregroundStyle(.secondary)
        }
    }

    private func songSeed(_ song: SongChoice) -> StationSeed? {
        guard let id = song.catalogID else { return nil }
        return StationSeed(kind: .song, catalogID: id, title: song.item.title, artist: song.artist)
    }

    private func row(_ seed: StationSeed) -> some View {
        let selected = seeds.contains { $0.id == seed.id }
        return Button {
            if selected { seeds.removeAll { $0.id == seed.id } }
            else { seeds.append(seed) }
        } label: {
            HStack {
                SeedLabel(seed: seed)
                Image(systemName: selected ? "checkmark.circle.fill" : "plus.circle").foregroundStyle(.tint)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

#if DEBUG
#Preview("Custom station") {
    CustomStationEditor(station: CustomStation(name: "Blue in Green", seeds: [
        StationSeed(kind: .song, catalogID: "268443131", title: "Blue in Green", artist: "Miles Davis")
    ])).environment(Remote.sample())
}
#Preview("Needs a song or artist") {
    CustomStationEditor(station: CustomStation(name: "New Station", seeds: [])).environment(Remote.sample())
}
#endif
