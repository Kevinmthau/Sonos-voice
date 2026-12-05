import MusicKit
import SonosLAN
import SwiftUI

struct MusicLibraryView: View {
    @Environment(LocalSystem.self) private var local
    @Environment(AppleMusicLibrary.self) private var library
    @State private var query = ""
    @State private var results: MusicCatalogSearchResponse?
    @State private var searchError: String?

    var body: some View {
        List {
            if !searchTerm.isEmpty {
                let saved = local.favorites.filter { $0.title.localizedStandardContains(searchTerm) }
                let personal = library.playlists.filter { $0.name.localizedStandardContains(searchTerm) }
                if !saved.isEmpty { favoriteSection(saved) }
                if !personal.isEmpty {
                    Section("Your playlists") { ForEach(personal) { playlistLink($0, librarySource: true) } }
                }
                if library.authorization != .authorized { access }
                else if let results {
                    if !results.playlists.isEmpty {
                        Section("Catalog playlists") { ForEach(results.playlists) { playlistLink($0, librarySource: false) } }
                    }
                    if !results.songs.isEmpty { Section("Songs") { ForEach(results.songs) { SongRow(song: $0) } } }
                    if !results.albums.isEmpty { Section("Albums") { ForEach(results.albums) { albumLink($0, librarySource: false) } } }
                    if !results.artists.isEmpty { Section("Artists") { ForEach(results.artists) { artistLink($0, librarySource: false) } } }
                    if saved.isEmpty && personal.isEmpty && results.playlists.isEmpty && results.songs.isEmpty && results.albums.isEmpty && results.artists.isEmpty {
                        ContentUnavailableView.search(text: searchTerm)
                    }
                } else if let searchError { Text(searchError) } else { ProgressView("Searching Apple Music…") }
            } else {
                if !local.favorites.isEmpty { favoriteSection(local.favorites) }
                if library.authorization == .authorized {
                    Section("Library") {
                        NavigationLink { PlaylistsList() } label: { Label("Playlists", systemImage: "music.note.list") }
                        NavigationLink { LibraryCollection(kind: .albums) } label: { Label("Albums", systemImage: "square.stack") }
                        NavigationLink { LibraryCollection(kind: .artists) } label: { Label("Artists", systemImage: "music.mic") }
                    }
                    if library.loading { ProgressView("Loading library…") }
                    if let message = library.error {
                        Section {
                            Text(message).foregroundStyle(.secondary)
                            Button("Retry Apple Music") { Task { await library.load(force: true) } }
                        }
                    }
                    if !library.recentlyAdded.isEmpty {
                        Section("Recently added songs") { ForEach(library.recentlyAdded) { SongRow(song: $0) } }
                    }
                } else { access }
            }
        }
        .navigationDestination(for: DirectoryItem.self) { FavoriteDetail(item: $0) }
        .navigationTitle("Music")
        .toolbar { ToolbarItem(placement: .topBarTrailing) { RoomMenu() } }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search playlists and Apple Music")
        .task { await library.load() }
        .task(id: query + String(describing: library.authorization)) {
            results = nil
            searchError = nil
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty, library.authorization == .authorized else { return }
            do {
                try await Task.sleep(for: .milliseconds(300))
                var request = MusicCatalogSearchRequest(term: term, types: [Playlist.self, Song.self, Album.self, Artist.self])
                request.limit = 20
                let response = try await request.response()
                try Task.checkCancellation()
                results = response
            } catch { if !Task.isCancelled { searchError = error.localizedDescription } }
        }
        .refreshable { await local.discover(force: true); await library.load(force: true) }
    }

    private var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func favoriteSection(_ favorites: [DirectoryItem]) -> some View {
        Section("Sonos favorites") {
            ForEach(favorites, id: \.id) { item in
                NavigationLink(value: item) {
                    MusicLabel(title: item.title, subtitle: "Apple Music playlist", art: artURL(item.artwork, room: local.selected), icon: "music.note.list")
                }
            }
        }
    }

    @ViewBuilder private var access: some View {
        Section("Apple Music library") {
            if library.authorization == .notDetermined {
                Button { Task { await library.connect() } } label: { Label("Connect Apple Music", systemImage: "music.note") }
            } else {
                Text("Allow Music access in Settings to browse your library and search the catalog.")
                if let settings = URL(string: UIApplication.openSettingsURLString) { Link("Open Settings", destination: settings) }
            }
        }
    }
}

private func playlistLink(_ playlist: Playlist, librarySource: Bool) -> some View {
    NavigationLink { MusicPlaylistDetail(playlist: playlist, librarySource: librarySource) } label: {
        MusicLabel(title: playlist.name, subtitle: playlist.curatorName, art: playlist.artwork?.url(width: 120, height: 120), icon: "music.note.list")
    }
}
private func albumLink(_ album: Album, librarySource: Bool) -> some View {
    NavigationLink { AlbumDetail(album: album, librarySource: librarySource) } label: {
        MusicLabel(title: album.title, subtitle: album.artistName, art: album.artwork?.url(width: 120, height: 120), icon: "opticaldisc")
    }
}
private func artistLink(_ artist: Artist, librarySource: Bool) -> some View {
    NavigationLink { ArtistDetail(artist: artist, librarySource: librarySource) } label: {
        MusicLabel(title: artist.name, subtitle: nil, art: artist.artwork?.url(width: 120, height: 120), icon: "music.mic")
    }
}

struct MusicLabel: View {
    let title: String
    let subtitle: String?
    let art: URL?
    let icon: String
    var body: some View {
        HStack(spacing: 12) {
            ArtworkTile(url: art, icon: icon).frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                if let subtitle, !subtitle.isEmpty { Text(subtitle).font(.subheadline).foregroundStyle(.secondary) }
            }
        }.padding(.vertical, 2)
    }
}

struct ArtworkTile: View {
    let url: URL?
    var icon = "music.note"
    var body: some View {
        AsyncImage(url: url) { phase in
            if let image = phase.image { image.resizable().aspectRatio(contentMode: .fill) } else {
                ZStack { Color(.secondarySystemFill); Image(systemName: icon).foregroundStyle(.secondary) }
            }
        }.clipShape(RoundedRectangle(cornerRadius: 8)).accessibilityHidden(true)
    }
}

func artURL(_ value: String?, room: RoomGroup?) -> URL? {
    guard let value, !value.isEmpty else { return nil }
    return URL(string: value, relativeTo: room?.coordinator.location)?.absoluteURL
}

private struct PlaylistsList: View {
    @Environment(AppleMusicLibrary.self) private var library
    @State private var query = ""
    var body: some View {
        let filtered = library.playlists.filter { query.isEmpty || $0.name.localizedStandardContains(query) }
        List {
            ForEach(filtered) { playlistLink($0, librarySource: true) }
            if library.loading && filtered.isEmpty { ProgressView("Loading playlists…") }
            if let error = library.error {
                Text(error)
                Button("Retry Apple Music") { Task { await library.load(force: true) } }
            }
        }
        .navigationTitle("Playlists")
        .searchable(text: $query, prompt: "Search your playlists")
        .overlay {
            if filtered.isEmpty && !library.loading && library.error == nil {
                if query.isEmpty { ContentUnavailableView("No personal playlists", systemImage: "music.note.list") }
                else { ContentUnavailableView.search(text: query) }
            }
        }
    }
}

private struct PlaybackRoomRow: View {
    @Environment(LocalSystem.self) private var local
    var body: some View {
        RoomMenu(showsPlayIn: true)
        if !local.online {
            Text("Connect to your speakers’ Wi-Fi, then choose Find rooms. You can also enter a speaker address in Rooms.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        if let group = local.selected, group.roomNames.count > 1 {
            Text("Grouped with " + group.members.filter { !$0.invisible && $0.id != local.selectedMemberID }.map(\.name).sorted().joined(separator: ", "))
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

private struct FavoriteDetail: View {
    @Environment(LocalSystem.self) private var local
    @Environment(AppleMusicLibrary.self) private var library
    @State private var datedEntries: [Playlist.Entry] = []
    let item: DirectoryItem
    @AppStorage private var order: PlaylistOrder
    init(item: DirectoryItem) {
        self.item = item
        _order = AppStorage(wrappedValue: .reverse, "localSonos.playlist.sort.\(item.applePlaylistID ?? item.identity)")
    }
    var body: some View {
        Form {
            Section {
                PlaybackRoomRow()
                Picker("Order", selection: $order) {
                    ForEach(PlaylistOrder.allCases.filter { mode in
                        mode != .newest && mode != .oldest || mode == order || !datedEntries.isEmpty
                    }, id: \.self) { Text($0.title).tag($0) }
                }
                Button {
                    do {
                        let native: NativePlaylistOrder
                        switch order {
                        case .original: native = .original
                        case .reverse: native = .reverse
                        case .shuffle: native = .shuffle
                        case .newest, .oldest:
                            native = .matchedEntries(identifiers: datedEntries.map(AppleMusicLibrary.identifiers),
                                positions: try order.indices(dates: datedEntries.map(\.libraryAddedDate)))
                        }
                        Task {
                            await local.prepare { snapshot in
                                if let id = item.applePlaylistID, let nativeID = ApplePlaylistID(id),
                                   !local.favorites.contains(where: { $0.identity == item.identity }) {
                                    return .playlist(snapshot, .library(nativeID, title: item.title, musicID: id), native, order.title)
                                }
                                return .playlist(snapshot, .favorite(item), native, order.title)
                            }
                        }
                    } catch { local.notice = error.localizedDescription }
                } label: { Label("Play on Sonos", systemImage: "play.fill") }
                .disabled(local.selected == nil || local.busy)
                if let reason = local.snapshot?.playlistTrialUnavailable { Text(reason).font(.footnote).foregroundStyle(.secondary) }
            }
        }.navigationTitle(item.title)
        .task(id: library.playlists.count) {
            if let id = item.applePlaylistID,
               let playlist = library.playlists.first(where: { AppleMusicLibrary.identifiers($0).contains(id) }),
               let entries = try? await AppleMusicLibrary.entries(playlist, library: true),
               entries.contains(where: { $0.libraryAddedDate != nil }) { datedEntries = entries }
        }
    }
}

private struct MusicPlaylistDetail: View {
    @Environment(LocalSystem.self) private var local
    let playlist: Playlist
    let librarySource: Bool
    @AppStorage private var order: PlaylistOrder
    @State private var entries: [Playlist.Entry] = []
    @State private var positions: [Int] = []
    @State private var error: String?
    @State private var loading = true

    init(playlist: Playlist, librarySource: Bool) {
        self.playlist = playlist
        self.librarySource = librarySource
        _order = AppStorage(wrappedValue: .reverse, "localSonos.playlist.sort.\(playlist.id.rawValue)")
    }
    private func sort() {
        do {
            let dates = entries.map(\.libraryAddedDate)
            if (order == .newest || order == .oldest) && !dates.contains(where: { $0 != nil }) { order = .original }
            positions = try order.indices(dates: dates)
        } catch { self.error = error.localizedDescription }
    }
    var body: some View {
        List {
            if loading { ProgressView("Reading playlist…") }
            if let error { Text(error).foregroundStyle(.secondary) }
            Section {
                PlaybackRoomRow()
                Picker("Order", selection: $order) {
                    ForEach(PlaylistOrder.allCases.filter { mode in
                        mode != .newest && mode != .oldest || mode == order || entries.contains { $0.libraryAddedDate != nil }
                    }, id: \.self) { Text($0.title).tag($0) }
                }
                Button {
                    let ids = AppleMusicLibrary.identifiers(playlist)
                    let trackIDs = entries.map(AppleMusicLibrary.identifiers)
                    Task { await local.preparePlaylist(title: playlist.name, musicID: playlist.id.rawValue, playlistIDs: ids, entries: trackIDs, positions: positions, order: order) }
                } label: { Label("Play on Sonos", systemImage: "play.fill") }
                .disabled(local.selected == nil || local.busy)
                if order == .newest || order == .oldest {
                    Text("Uses Apple Music’s library-added dates. Tracks without dates appear last.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            if !entries.isEmpty {
                Section("\(entries.count) tracks") {
                    ForEach(positions, id: \.self) { index in
                        let entry = entries[index]
                        MusicLabel(title: entry.title, subtitle: entry.artistName, art: entry.artwork?.url(width: 96, height: 96), icon: "music.note")
                    }
                }
            } else if !loading && error == nil { Text("Apple Music returned an empty track list.") }
        }.navigationTitle(playlist.name)
        .task { do { entries = try await AppleMusicLibrary.entries(playlist, library: librarySource); sort() } catch { self.error = error.localizedDescription }; loading = false }
        .onChange(of: order) { _, _ in sort() }
    }
}

private struct SongRow: View {
    @Environment(LocalSystem.self) private var local
    let song: Song
    var body: some View {
        let ids = AppleMusicLibrary.identifiers(song)
        let index = local.snapshot?.listing.items.firstIndex { item in
            item.serviceID.map { local.snapshot?.appleIDs.contains($0) == true } == true && item.appleSongID.map(ids.contains) == true
        }
        HStack {
            MusicLabel(title: song.title, subtitle: song.artistName, art: song.artwork?.url(width: 96, height: 96), icon: "music.note")
            if let index, let snapshot = local.snapshot, snapshot.hasSelectedQueue {
                Spacer()
                Button { Task { await local.playTrack(index + 1, from: snapshot) } } label: {
                    Image(systemName: "play.circle")
                }.buttonStyle(.borderless).accessibilityLabel("Play \(song.title) on Sonos")
            }
        }
    }
}

private struct LibraryCollection: View {
    enum Kind { case albums, artists }
    let kind: Kind
    @State private var albums: [Album] = []
    @State private var artists: [Artist] = []
    @State private var error: String?
    @State private var loading = true
    var body: some View {
        List {
            if loading { ProgressView() }
            if let error { Text(error) }
            ForEach(albums) { albumLink($0, librarySource: true) }
            ForEach(artists) { artistLink($0, librarySource: true) }
            if !loading && error == nil && albums.isEmpty && artists.isEmpty { Text("Your library has no items here.") }
        }.navigationTitle(kind == .albums ? "Albums" : "Artists").task {
            defer { loading = false }
            do {
                if kind == .albums { albums = try await AppleMusicLibrary.libraryPages(MusicLibraryRequest<Album>()) }
                else { artists = try await AppleMusicLibrary.libraryPages(MusicLibraryRequest<Artist>()) }
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct AlbumDetail: View {
    let album: Album
    let librarySource: Bool
    @State private var tracks: [Track] = []
    @State private var error: String?
    var body: some View {
        List {
            if let error { Text(error) }
            ForEach(tracks) { track in
                switch track {
                case .song(let song): SongRow(song: song)
                case .musicVideo(let video): Text(video.title)
                @unknown default: Text(track.title)
                }
            }
        }.navigationTitle(album.title).task {
            do {
                let loaded = try await album.with([.tracks], preferredSource: librarySource ? .library : .catalog)
                var page = loaded.tracks
                var all: [Track] = []
                while let batch = page { try Task.checkCancellation(); all += Array(batch); page = batch.hasNextBatch ? try await batch.nextBatch() : nil }
                tracks = all
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct ArtistDetail: View {
    let artist: Artist
    let librarySource: Bool
    @State private var albums: [Album] = []
    @State private var error: String?
    var body: some View {
        List {
            if let error { Text(error) }
            ForEach(albums) { albumLink($0, librarySource: librarySource) }
        }.navigationTitle(artist.name).task {
            do {
                let loaded = try await artist.with([.albums], preferredSource: librarySource ? .library : .catalog)
                var page = loaded.albums
                var all: [Album] = []
                while let batch = page { try Task.checkCancellation(); all += Array(batch); page = batch.hasNextBatch ? try await batch.nextBatch() : nil }
                albums = all
            } catch { self.error = error.localizedDescription }
        }
    }
}
