import MusicKit
import SonosLAN
import SwiftUI

struct MusicLibraryView: View {
    @Environment(LocalSystem.self) private var local
    @Environment(AppleMusicLibrary.self) private var library
    @Environment(\.scenePhase) private var scenePhase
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
                NowPlayingSection()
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
        .task(id: scenePhase) { if scenePhase == .active { await library.load() } }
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
    NavigationLink { PlaylistDetail(title: playlist.name, playlist: playlist, librarySource: librarySource) } label: {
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
    /// Marks the track the selected room is playing.
    var playing = false
    var body: some View {
        HStack(spacing: 12) {
            ArtworkTile(url: art, icon: icon).frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline).foregroundStyle(playing ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                if let subtitle, !subtitle.isEmpty { Text(subtitle).font(.subheadline).foregroundStyle(.secondary) }
            }
            if playing {
                Spacer(minLength: 0)
                PlayingIndicator()
            }
        }.padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityValue(playing ? "Now playing" : "")
    }
}

/// The speaker shown beside the track the selected room is playing.
struct PlayingIndicator: View {
    var body: some View {
        Image(systemName: "speaker.wave.2.fill")
            .foregroundStyle(.tint)
            .accessibilityHidden(true)
    }
}

/// Two text rows that stay the same height when the string wraps or is missing.
struct ReservedLines<Content: View>: View {
    var font: Font
    var lines: Int
    @ViewBuilder var content: () -> Content

    var body: some View {
        ZStack(alignment: .topLeading) {
            Text(Array(repeating: " ", count: max(lines, 1)).joined(separator: "\n"))
                .font(font)
                .lineLimit(lines)
                .fixedSize(horizontal: false, vertical: true)
                .hidden()
                .accessibilityHidden(true)
                .frame(maxWidth: .infinity, alignment: .leading)
            content()
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}

/// A quality badge row that keeps its height before the speaker has reported a format.
struct QualitySlot: View {
    let quality: TrackQuality?

    var body: some View {
        ZStack(alignment: .leading) {
            QualityBadge(quality: TrackQuality(bitDepth: 24, sampleRate: 96_000, lossless: true, immersive: false))
                .hidden()
                .accessibilityHidden(true)
            if let quality { QualityBadge(quality: quality) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The stream format the speaker reports, such as "Lossless 16-bit/44.1 kHz".
struct QualityBadge: View {
    let quality: TrackQuality
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: quality.immersive ? "airpodspro" : "waveform")
            Text(quality.label).fontWeight(.semibold)
            if let detail = quality.detail { Text(detail).foregroundStyle(.secondary) }
        }
        .font(.caption2)
        .lineLimit(1)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(.quaternary, in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Stream quality: " + [quality.label, quality.detail].compactMap { $0 }.joined(separator: ", "))
    }
}

/// Starts an Apple Music station in the selected room. The room's queue is kept.
struct StationButton: View {
    @Environment(LocalSystem.self) private var local
    @Environment(AppleMusicLibrary.self) private var library
    var label = "Create Station"
    /// What the station is based on, for the message when Apple Music has none.
    let subject: String
    let resolve: @Sendable () async throws -> Station?
    @State private var working = false

    var body: some View {
        Button { Task { await start() } } label: {
            HStack {
                Label(label, systemImage: "dot.radiowaves.left.and.right")
                if working { Spacer(); ProgressView() }
            }
        }
        .disabled(working || local.busy || local.selected == nil || !local.online || library.authorization != .authorized)
    }

    private func start() async {
        working = true
        defer { working = false }
        do {
            guard let station = try await resolve(), let id = AppleStationID(station.id.rawValue) else {
                local.notice = "Apple Music has no station for \(subject)."
                return
            }
            await local.playStation(id, title: station.name)
        } catch { local.notice = error.localizedDescription }
    }
}

/// The selected room's current track, with its stream quality and a station built from it.
private struct NowPlayingSection: View {
    @Environment(LocalSystem.self) private var local
    var body: some View {
        if let group = local.selected, let title = local.title {
            Section("Now playing in \(local.selectedMember?.name ?? group.name)") {
                HStack(spacing: 12) {
                    ArtworkTile(url: local.artwork, icon: "hifispeaker").frame(width: 56, height: 56)
                    VStack(alignment: .leading, spacing: 4) {
                        ReservedLines(font: .headline, lines: 2) {
                            Text(title).font(.headline).lineLimit(2)
                        }
                        ReservedLines(font: .subheadline, lines: 1) {
                            Text(local.artist ?? "").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        }
                        QualitySlot(quality: local.trackQuality)
                    }
                    Spacer(minLength: 0)
                    PlayingIndicator().opacity(local.isPlaying ? 1 : 0).accessibilityHidden(!local.isPlaying)
                }
                if let id = local.playingSongID {
                    StationButton(label: "Create Station from This Song", subject: title) {
                        try await AppleMusicLibrary.station(songID: id)
                    }
                }
            }
        }
    }
}

struct ArtworkTile: View {
    let url: URL?
    var icon = "music.note"
    var body: some View {
        ZStack {
            Color(.secondarySystemFill)
            Image(systemName: icon).foregroundStyle(.secondary)
            AsyncImage(url: url) { phase in
                if let image = phase.image { image.resizable().scaledToFill() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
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
    @Environment(AppleMusicLibrary.self) private var library
    @Environment(\.scenePhase) private var scenePhase
    let item: DirectoryItem

    var body: some View {
        PlaylistDetail(title: item.title, playlist: AppleMusicLibrary.matchingPlaylist(for: item, in: library.playlists),
                       librarySource: true, favorite: item)
            .task(id: scenePhase) { if scenePhase == .active { await library.load() } }
    }
}

private struct PlaylistDetail: View {
    /// Where the track list comes from: the matched library playlist, or the favorite's own
    /// Apple Music playlist ID when no playlist on this iPhone matches the favorite.
    private enum TrackSource: Equatable {
        case playlist(Playlist)
        case favorite(String)
    }

    @Environment(LocalSystem.self) private var local
    @Environment(AppleMusicLibrary.self) private var library
    let title: String
    let playlist: Playlist?
    let librarySource: Bool
    let favorite: DirectoryItem?
    @AppStorage private var order: PlaylistOrder
    @State private var songs: [PlaylistSong] = []
    @State private var positions: [Int] = []
    @State private var error: String?
    @State private var loading: Bool

    init(title: String, playlist: Playlist?, librarySource: Bool, favorite: DirectoryItem? = nil) {
        self.title = title
        self.playlist = playlist
        self.librarySource = librarySource
        self.favorite = favorite
        let key = favorite?.applePlaylistID ?? favorite?.identity ?? playlist?.id.rawValue ?? title
        _order = AppStorage(wrappedValue: .reverse, "localSonos.playlist.sort.\(key)")
        _loading = State(initialValue: playlist != nil || favorite?.applePlaylistID != nil)
    }

    private var source: TrackSource? {
        if let playlist { return .playlist(playlist) }
        // Wait for the library so a matching playlist on this iPhone is preferred.
        guard let id = favorite?.applePlaylistID, library.authorization == .authorized, !library.loading else { return nil }
        return .favorite(id)
    }

    private var usesDates: Bool { order == .newest || order == .oldest }
    private var hasDates: Bool { songs.contains { $0.added != nil } }

    private func sort() {
        positions = (try? order.indices(dates: songs.map(\.added))) ?? Array(songs.indices)
    }

    private func play() {
        var playlistIDs = playlist.map(AppleMusicLibrary.identifiers) ?? []
        if let id = favorite?.applePlaylistID { playlistIDs.insert(id) }
        let musicID = playlist?.id.rawValue ?? favorite?.applePlaylistID ?? ""
        let orderedPositions = positions
        let selectedOrder = order
        let playlistTracks = songs.map(\.track)
        let uniqueLibraryTitle = librarySource && playlist != nil &&
            library.playlists.filter { $0.name.localizedCaseInsensitiveCompare(title) == .orderedSame }.count == 1
        Task {
            await local.preparePlaylist(title: title, musicID: musicID, playlistIDs: playlistIDs, tracks: playlistTracks,
                                        positions: orderedPositions, order: selectedOrder, preferredFavorite: favorite,
                                        uniqueLibraryTitle: uniqueLibraryTitle)
        }
    }
    var body: some View {
        List {
            let reading = loading || (favorite != nil && playlist == nil && library.loading)
            if reading { ProgressView("Reading playlist…") }
            if let error { Text(error).foregroundStyle(.secondary) }
            Section {
                PlaybackRoomRow()
                Picker("Order", selection: $order) {
                    ForEach(PlaylistOrder.allCases.filter { mode in
                        mode != .newest && mode != .oldest || mode == order || hasDates
                    }, id: \.self) { Text($0.title).tag($0) }
                }
                if let progress = local.playlistProgress {
                    PlaylistLoadStatus(progress: progress)
                } else if local.busy {
                    ProgressView("Updating playback…")
                } else {
                    Button(action: play) { Label("Play on Sonos", systemImage: "play.fill") }
                        .disabled(local.selected == nil || reading || (usesDates && !hasDates))
                }
                if usesDates && !loading {
                    Text(hasDates ? "Uses Apple Music’s library-added dates. Tracks without dates appear last."
                         : "Added dates are unavailable. Choose another order to play this playlist.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let reason = local.snapshot?.playlistTrialUnavailable {
                    Text(reason).font(.footnote).foregroundStyle(.secondary)
                }
            }
            if favorite != nil, library.authorization != .authorized {
                Section {
                    Text("Connecting Apple Music lets Sonos use individual tracks if it cannot open this favorite.")
                    if library.authorization == .notDetermined {
                        Button("Connect Apple Music") { Task { await library.connect() } }
                    } else if let settings = URL(string: UIApplication.openSettingsURLString) {
                        Link("Allow Apple Music in Settings", destination: settings)
                    }
                }
            }
            if !songs.isEmpty {
                let preview = songs
                Section("\(preview.count) tracks") {
                    ForEach(positions, id: \.self) { index in
                        let song = preview[index]
                        MusicLabel(title: song.track.title, subtitle: song.track.artist, art: song.artwork?.url(width: 96, height: 96), icon: "music.note",
                                   playing: local.playingSongID.map(song.track.identifiers.contains) == true)
                    }
                }
            } else if source != nil && !loading && error == nil { Text("Apple Music returned an empty track list.") }
        }.navigationTitle(title)
        .task(id: source) {
            songs = []
            positions = []
            error = nil
            loading = source != nil
            guard let source else { return }
            do {
                let loaded: [PlaylistSong]
                switch source {
                case .playlist(let playlist):
                    let entries = try await AppleMusicLibrary.entries(playlist, library: librarySource)
                    try Task.checkCancellation()
                    loaded = await AppleMusicLibrary.songs(entries)
                case .favorite(let id):
                    loaded = try await AppleMusicLibrary.favoriteSongs(id)
                }
                try Task.checkCancellation()
                songs = loaded
                sort()
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            loading = false
        }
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
        let playing = local.playingSongID.map(ids.contains) == true
        HStack {
            MusicLabel(title: song.title, subtitle: song.artistName, art: song.artwork?.url(width: 96, height: 96), icon: "music.note",
                       playing: playing)
            if !playing, let index, let snapshot = local.snapshot, snapshot.hasSelectedQueue {
                Spacer()
                Button { Task { await local.playTrack(index + 1, from: snapshot) } } label: {
                    Image(systemName: "play.circle")
                }.buttonStyle(.borderless).accessibilityLabel("Play \(song.title) on Sonos")
            }
        }
        .contextMenu {
            StationButton(subject: song.title) { try await AppleMusicLibrary.station(for: song) }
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
        }.navigationTitle(artist.name)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                StationButton(label: "Station", subject: artist.name) { try await AppleMusicLibrary.station(for: artist) }
            }
        }
        .task {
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
