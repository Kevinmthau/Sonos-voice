import Foundation
import MusicKit
import Observation
import SonosLAN

/// A playlist or station found in Apple Music, with the artwork MusicKit can draw for it.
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

    /// Artwork of a personal playlist has an address only MusicKit can load, so it is not kept.
    static func address(_ artwork: Artwork?) -> URL? {
        artwork?.url(width: 240, height: 240).flatMap { $0.scheme == "https" ? $0 : nil }
    }
}

/// What the Add Music sheet offers: the listener's playlists, what they played lately, and a catalog search.
/// Songs are offered for making a station from.
@MainActor @Observable
final class MusicBrowser {
    private(set) var authorization = MusicAuthorization.currentStatus
    private(set) var playlists: [MusicChoice] = []
    private(set) var recent: [MusicChoice] = []
    private(set) var recentSongs: [SongChoice] = []
    private(set) var found: [MusicChoice] = []
    private(set) var foundSongs: [SongChoice] = []
    private(set) var loading = false
    private(set) var searching = false
    /// Why the listener's own music, or the last search, could not be loaded.
    private(set) var loadProblem: String?
    private(set) var searchProblem: String?

    func connect() async {
        authorization = await MusicAuthorization.request()
        await load()
    }

    func load() async {
        authorization = MusicAuthorization.currentStatus
        guard authorization == .authorized, !loading else { return }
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
        recent = await recents
        recentSongs = await songs
    }

    func search(_ text: String) async {
        let term = text.trimmingCharacters(in: .whitespaces)
        guard authorization == .authorized, !term.isEmpty else {
            found = []
            foundSongs = []
            searchProblem = nil
            searching = false
            return
        }
        searching = true
        defer { if !Task.isCancelled { searching = false } }
        do {
            var request = MusicCatalogSearchRequest(term: term, types: [Playlist.self, Station.self, Song.self])
            request.limit = 15
            let response = try await request.response()
            guard !Task.isCancelled else { return }
            found = response.stations.compactMap(MusicChoice.init) + response.playlists.compactMap { MusicChoice($0) }
            foundSongs = response.songs.compactMap(SongChoice.init)
            searchProblem = nil
        } catch {
            guard !Task.isCancelled else { return }
            found = []
            foundSongs = []
            searchProblem = "Apple Music search is not available right now. \(error.localizedDescription)"
        }
    }

    private static func recentlyPlayedSongs() async -> [SongChoice] {
        var request = MusicRecentlyPlayedRequest<Song>()
        request.limit = 10
        guard let songs = try? await request.response().items else { return [] }
        var seen: Set<String> = []
        return songs.compactMap(SongChoice.init).filter { seen.insert($0.id).inserted }
    }

    private static func recentlyPlayed() async -> [MusicChoice] {
        var request = MusicRecentlyPlayedContainerRequest()
        request.limit = 30
        guard let items = try? await request.response().items else { return [] }
        return items.compactMap { item in
            switch item {
            case .playlist(let playlist): return MusicChoice(playlist)
            case .station(let station): return MusicChoice(station)
            default: return nil
            }
        }
    }
}
