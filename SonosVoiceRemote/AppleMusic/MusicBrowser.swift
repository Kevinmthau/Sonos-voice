import Foundation
import MusicKit
import Observation
import SonosLAN

/// A playlist, station or album found in Apple Music, with the artwork MusicKit can draw for it.
struct MusicChoice: Identifiable {
    let item: SavedItem
    let artwork: Artwork?
    var id: String { item.id }

    /// Pass `cloudIDs` from `PlaylistSongs.mediaPlaylistIDs()` when making many, so the library is read once.
    init?(_ playlist: Playlist, cloudIDs: [UInt64: String]? = nil) {
        // Sonos is asked for the shared ID first. It also works when Sonos uses another Apple Account.
        let found = cloudIDs.map { PlaylistSongs.identifiers(playlist, cloudIDs: $0) } ?? PlaylistSongs.identifiers(playlist)
        let ids = found.filter { ApplePlaylistID($0) != nil }
            .sorted { ($0.hasPrefix("p.") ? 1 : 0, $0) < ($1.hasPrefix("p.") ? 1 : 0, $1) }
        guard let first = ids.first else { return nil }
        let curator = playlist.curatorName.flatMap { $0.isEmpty ? nil : " · \($0)" } ?? ""
        item = SavedItem(id: first, kind: .playlist, appleIDs: ids, title: playlist.name, subtitle: "Playlist" + curator,
                         artwork: Self.address(playlist.artwork))
        artwork = playlist.artwork
    }

    init?(_ station: Station) {
        let id = station.id.rawValue
        guard AppleStationID(id) != nil else { return nil }
        item = SavedItem(id: id, kind: .station, appleIDs: [id], title: station.name, subtitle: "Station", artwork: Self.address(station.artwork))
        artwork = station.artwork
    }

    /// Pass `inLibrary` for an album from the library on this iPhone.
    init?(_ album: Album, inLibrary: Bool = false) {
        let ids = PlaylistSongs.identifiers(album, inLibrary: inLibrary)
        guard let first = ids.first else { return nil }
        item = SavedItem(id: first, kind: .album, appleIDs: ids, title: album.title,
                         subtitle: album.artistName.isEmpty ? "Album" : "Album · \(album.artistName)", artwork: Self.address(album.artwork))
        artwork = album.artwork
    }

    /// Artwork of music in the library has an address only MusicKit can load, so it is not kept.
    static func address(_ artwork: Artwork?) -> URL? {
        artwork?.url(width: 240, height: 240).flatMap { $0.scheme == "https" ? $0 : nil }
    }
}

/// What the Add Music sheet offers: the listener's playlists, what they played lately, and a search of their library and the
/// catalog. `LibraryMusic` has all of their albums and songs.
@MainActor @Observable
final class MusicBrowser {
    private(set) var authorization = MusicAuthorization.currentStatus
    private(set) var playlists: [MusicChoice] = []
    private(set) var recent: [MusicChoice] = []
    private(set) var recentSongs: [SongChoice] = []
    /// The first albums and songs of the library that match the search.
    private(set) var ownAlbums = LibraryMusic.Page()
    private(set) var ownSongs = LibraryMusic.Page()
    private(set) var found: [MusicChoice] = []
    private(set) var foundAlbums: [MusicChoice] = []
    private(set) var foundSongs: [SongChoice] = []
    private(set) var foundArtists: [Artist] = []
    private(set) var loading = false
    @ObservationIgnored private var reading: Task<Void, Never>?
    private(set) var searching = false
    /// Why the listener's own music, or the last search, could not be loaded.
    private(set) var loadProblem: String?
    private(set) var searchProblem: String?

    func connect() async {
        await authorize()
        await load()
    }

    func authorize() async {
        authorization = await MusicAuthorization.request()
    }

    /// Loads the listener's own music, or waits for the loading under way. It goes on when the view that asked for it is
    /// covered by the library, which cancels the view's task.
    func load() async {
        authorization = MusicAuthorization.currentStatus
        guard authorization == .authorized else { return }
        if let reading { return await reading.value }
        let reading = Task { await read() }
        self.reading = reading
        await reading.value
    }

    private func read() async {
        defer { reading = nil }
        loading = true
        defer { loading = false }
        async let recents = Self.recentlyPlayed()
        async let songs = Self.recentlyPlayedSongs()
        do {
            var request = MusicLibraryRequest<Playlist>()
            request.sort(by: \.name, ascending: true)
            let library = try await PlaylistSongs.libraryPages(request)
            let cloudIDs = PlaylistSongs.mediaPlaylistIDs()
            playlists = library.compactMap { MusicChoice($0, cloudIDs: cloudIDs) }
            loadProblem = nil
        } catch {
            loadProblem = "Apple Music could not load your playlists. Check that you are signed in to Music, then try again."
        }
        // Coming back from the library loads them again. Without an answer, those shown still hold.
        if let recents = await recents { recent = recents }
        if let songs = await songs { recentSongs = songs }
    }

    /// When adding to a custom station, search only songs and catalog artists.
    func search(_ text: String, forStation: Bool = false) async {
        let term = text.trimmingCharacters(in: .whitespaces)
        guard authorization == .authorized, !term.isEmpty else {
            ownAlbums = LibraryMusic.Page()
            ownSongs = LibraryMusic.Page()
            found = []
            foundAlbums = []
            foundSongs = []
            foundArtists = []
            searchProblem = nil
            searching = false
            return
        }
        async let own: Void = searchLibrary(term, songsOnly: forStation)
        await searchCatalog(term, forStation: forStation)
        await own
    }

    /// How many albums and songs of the library a search lists. `LibraryView` has the rest.
    static let ownMatchLimit = 5

    private func searchLibrary(_ term: String, songsOnly: Bool) async {
        // One more than is listed tells whether there are others. Without an answer, the catalog still has its matches.
        async let albums = songsOnly ? nil : try? LibraryMusic.page(.albums, matching: term, limit: Self.ownMatchLimit + 1)
        async let songs = try? LibraryMusic.page(.songs, matching: term, limit: Self.ownMatchLimit + 1)
        let found = await (albums ?? LibraryMusic.Page(), songs ?? LibraryMusic.Page())
        if !Task.isCancelled { (ownAlbums, ownSongs) = found }
    }

    private func searchCatalog(_ term: String, forStation: Bool) async {
        searching = true
        defer { if !Task.isCancelled { searching = false } }
        do {
            let types: [any MusicCatalogSearchable.Type] = forStation
                ? [Song.self, Artist.self] : [Playlist.self, Station.self, Album.self, Song.self]
            var request = MusicCatalogSearchRequest(term: term, types: types)
            request.limit = 15
            let response = try await request.response()
            guard !Task.isCancelled else { return }
            found = response.stations.compactMap(MusicChoice.init) + response.playlists.compactMap { MusicChoice($0) }
            foundAlbums = response.albums.compactMap { MusicChoice($0) }
            foundSongs = response.songs.compactMap { SongChoice($0) }
            foundArtists = Array(response.artists)
            searchProblem = nil
        } catch {
            guard !Task.isCancelled else { return }
            found = []
            foundAlbums = []
            foundSongs = []
            foundArtists = []
            searchProblem = "Apple Music search is not available right now. \(error.localizedDescription)"
        }
    }

    private static func recentlyPlayedSongs() async -> [SongChoice]? {
        var request = MusicRecentlyPlayedRequest<Song>()
        request.limit = 10
        guard let songs = try? await request.response().items else { return nil }
        var seen: Set<String> = []
        return songs.compactMap { SongChoice($0) }.filter { seen.insert($0.id).inserted }
    }

    private static func recentlyPlayed() async -> [MusicChoice]? {
        var request = MusicRecentlyPlayedContainerRequest()
        request.limit = 30
        guard let items = try? await request.response().items else { return nil }
        var seen: Set<String> = []
        return items.compactMap { item in
            switch item {
            case .playlist(let playlist): return MusicChoice(playlist)
            case .station(let station): return MusicChoice(station)
            case .album(let album): return MusicChoice(album)
            @unknown default: return nil
            }
        }.filter { seen.insert($0.id).inserted }
    }
}
