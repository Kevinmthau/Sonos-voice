import Foundation
import MusicKit
import Observation
import SonosLAN

/// A playlist, station or album found in Apple Music, with the artwork MusicKit can draw for it.
struct MusicChoice: Identifiable {
    let item: SavedItem
    let artwork: Artwork?
    var id: String { item.id }

    init?(_ playlist: Playlist) {
        // Sonos is asked for the shared ID first. It also works when Sonos uses another Apple Account.
        let ids = PlaylistSongs.identifiers(playlist).filter { ApplePlaylistID($0) != nil }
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

    init?(_ album: Album) {
        let ids = PlaylistSongs.identifiers(album)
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

/// Searches the Apple Music catalog. The listener's own library is left out.
@MainActor @Observable
final class MusicBrowser {
    private(set) var authorization = MusicAuthorization.currentStatus
    private(set) var foundPlaylists: [MusicChoice] = []
    private(set) var foundAlbums: [MusicChoice] = []
    private(set) var foundStations: [MusicChoice] = []
    /// The most popular songs of the artist, when an artist is the best match. Songs that match otherwise.
    private(set) var foundSongs: [SongChoice] = []
    /// The best match first.
    private(set) var foundArtists: [Artist] = []
    /// Why the last search could not be carried out.
    private(set) var searchProblem: String?

    var isEmpty: Bool {
        foundPlaylists.isEmpty && foundAlbums.isEmpty && foundStations.isEmpty && foundSongs.isEmpty && foundArtists.isEmpty
    }

    func authorize() async {
        authorization = await MusicAuthorization.request()
    }

    /// When adding to a custom station, search only songs and artists.
    func search(_ text: String, forStation: Bool = false) async {
        let term = text.trimmingCharacters(in: .whitespaces)
        guard authorization == .authorized, !term.isEmpty else { return clear() }
        do {
            let types: [any MusicCatalogSearchable.Type] = forStation
                ? [Song.self, Artist.self] : [Artist.self, Song.self, Playlist.self, Album.self, Station.self]
            var request = MusicCatalogSearchRequest(term: term, types: types)
            request.limit = 15
            request.includeTopResults = !forStation
            let response = try await request.response()
            var songs = Array(response.songs)
            var artists = Array(response.artists)
            if case .artist(let artist)? = response.topResults.first {
                artists = [artist] + artists.filter { $0.id != artist.id }
                // The songs that match an artist's name can be by others who have it in a title.
                if let top = try? await artist.with([.topSongs]).topSongs, !top.isEmpty { songs = Array(top) }
            }
            guard !Task.isCancelled else { return }
            foundPlaylists = response.playlists.compactMap(MusicChoice.init)
            foundAlbums = response.albums.compactMap(MusicChoice.init)
            foundStations = response.stations.compactMap(MusicChoice.init)
            foundSongs = songs.compactMap(SongChoice.init)
            foundArtists = artists
            searchProblem = nil
        } catch {
            guard !Task.isCancelled else { return }
            clear()
            searchProblem = "Apple Music search is not available right now. \(error.localizedDescription)"
        }
    }

    private func clear() {
        foundPlaylists = []
        foundAlbums = []
        foundStations = []
        foundSongs = []
        foundArtists = []
        searchProblem = nil
    }
}
