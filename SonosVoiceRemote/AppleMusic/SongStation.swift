import Foundation
import MusicKit
import SonosLAN

/// A song found in Apple Music, to play by itself or to make a station from.
struct SongChoice: Identifiable {
    let item: SavedItem
    let catalogID: String
    let artist: String
    let artwork: Artwork?
    var id: String { item.id }

    /// Nil when Sonos cannot be asked for the song, as when it has left Apple Music.
    init?(_ song: Song) {
        let ids = PlaylistSongs.identifiers(song)
        guard let catalogID = PlaylistSongs.catalogID(among: ids),
              let item = Self.item(identifiers: ids, title: song.title, artist: song.artistName, artwork: MusicChoice.address(song.artwork)) else { return nil }
        self.item = item
        self.catalogID = catalogID
        artist = song.artistName
        artwork = song.artwork
    }

    /// The item to play for a song. Sonos is asked for the catalog ID first, as in a playlist.
    static func item(identifiers: Set<String>, title: String, artist: String, artwork: URL?) -> SavedItem? {
        let library = identifiers.filter { $0.hasPrefix("i.") }
        let ids = [PlaylistSongs.catalogID(among: identifiers), library.count == 1 ? library.first : nil].compactMap { $0 }
        guard let first = ids.first else { return nil }
        return SavedItem(id: first, kind: .song, appleIDs: ids, title: title, subtitle: artist.isEmpty ? "Song" : "Song · \(artist)", artwork: artwork)
    }
}

/// Makes the station Apple Music's Create Station makes from a song, as an item Sonos plays and the app can play again.
///
/// Apple Music names a song's station `ra.` followed by the song's catalog ID, such as `ra.268443131` for
/// “Blue In Green Station”. The artist's station is a different one, named by the artist's ID. Only the
/// song's own station is accepted, so a song never quietly turns into its artist's station.
enum SongStation {
    static func stationID(forSong catalogID: String) -> String { "ra." + catalogID }

    /// The item to play for a song's station, checked to be that song's own station.
    static func item(stationID: String, songID: String, name: String, artist: String, artwork: URL?) throws -> SavedItem {
        guard stationID == Self.stationID(forSong: songID), AppleStationID(stationID) != nil else {
            throw SonosError("Apple Music offered a different station for this song, so it was not played.")
        }
        let title = name.isEmpty ? "Song Station" : name
        return SavedItem(id: stationID, kind: .station, appleIDs: [stationID], title: title,
                         subtitle: artist.isEmpty ? "Station" : "Station · \(artist)", artwork: artwork)
    }

    /// Apple Music could not be asked about a song: it gave this app no developer token, or could not be reached.
    /// It has not said that the song or its station is gone.
    struct Unanswered: LocalizedError {
        /// The catalog ID of the song, which names its station.
        let songID: String
        /// The station as Apple Music described its song, when it got that far. Nothing confirms that it exists.
        var station: SavedItem?
        let cause: Error
        var errorDescription: String? { cause.localizedDescription }
    }

    /// The station of a catalog song Apple Music could not be asked about, under the name it gives such stations.
    /// Nothing confirms that it exists, so it is only for playing. A real speaker refuses a station Apple Music does not
    /// have when asked to play it, and plays the station of any other ID, such as an album's: the ID must be a song's.
    static func unconfirmed(songID: String, title: String, artist: String, artwork: URL? = nil) throws -> SavedItem {
        try item(stationID: stationID(forSong: songID), songID: songID, name: title.isEmpty ? "" : "\(title) Station",
                 artist: artist, artwork: artwork)
    }

    /// Apple Music saying that it has no such song or station is an answer, and is reported. Any other failure leaves
    /// the question open: no developer token, one Apple Music rejects, too many requests, an outage, no network.
    private static func unanswered(_ error: Error, songID: String, station: SavedItem? = nil) -> Error {
        if error is CancellationError || (error as? MusicDataRequest.Error)?.status == 404 { return error }
        return Unanswered(songID: songID, station: station, cause: error)
    }

    /// Apple Music can answer with the same song under another ID. The ID asked for is kept too, so the
    /// station is found again by the song it was made from.
    private static func known(_ item: SavedItem, as asked: String) -> SavedItem {
        guard !item.appleIDs.contains(asked) else { return item }
        return SavedItem(id: item.id, kind: item.kind, appleIDs: item.appleIDs + [asked], title: item.title,
                         subtitle: item.subtitle, artwork: item.artwork)
    }

    /// Throws `Unanswered` when Apple Music gives no answer about a song whose catalog ID is known.
    static func item(for song: AppleSongReference) async throws -> SavedItem {
        guard MusicAuthorization.currentStatus == .authorized else {
            throw SonosError("This iPhone has no access to Apple Music. Allow it in Settings, then try again.")
        }
        let catalogID: String
        switch song {
        case .catalog(let id): catalogID = id
        case .library(let id): catalogID = try await self.catalogID(ofLibrarySong: id)
        }
        let asked = stationID(forSong: catalogID)
        var request = MusicCatalogResourceRequest<Song>(matching: \.id, equalTo: MusicItemID(catalogID))
        request.properties = [.station]
        let songs: MusicCatalogResourceResponse<Song>
        do { songs = try await request.response() } catch { throw unanswered(error, songID: catalogID) }
        guard let found = songs.items.first else {
            throw SonosError("Apple Music no longer has this song.")
        }
        let expected = stationID(forSong: found.id.rawValue)
        var station = found.station.flatMap { $0.id.rawValue == expected ? $0 : nil }
        if station == nil {
            // The song's station can be missing from the song itself, so ask for it by name.
            do {
                station = try await MusicCatalogResourceRequest<Station>(matching: \.id, equalTo: MusicItemID(expected)).response().items.first
            } catch {
                // Apple Music did describe the song, so its station keeps the artist, the artwork and the ID asked for.
                let described = try? unconfirmed(songID: found.id.rawValue, title: found.title, artist: found.artistName,
                                                 artwork: MusicChoice.address(found.artwork))
                throw unanswered(error, songID: found.id.rawValue, station: described.map { known($0, as: asked) })
            }
        }
        guard let station else { throw SonosError("Apple Music has no station for “\(found.title)”.") }
        let item = try item(stationID: station.id.rawValue, songID: found.id.rawValue, name: station.name, artist: found.artistName,
                            artwork: MusicChoice.address(station.artwork) ?? MusicChoice.address(found.artwork))
        return known(item, as: asked)
    }

    /// Sonos names a library song by its ID in the cloud library of the account linked to Sonos.
    /// It resolves here only when this iPhone uses the same Apple Account.
    static func catalogID(ofLibrarySong id: String) async throws -> String {
        struct Page: Decodable {
            struct Resource: Decodable { let id: String }
            let data: [Resource]
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.music.apple.com"
        components.path = "/v1/me/library/songs/\(id)/catalog"
        guard let url = components.url else { throw SonosError("The Apple Music song ID is not valid.") }
        let problem = SonosError("Apple Music could not find the song playing now in this iPhone's library. Sonos may use a different Apple Account.")
        guard let response = try? await MusicDataRequest(urlRequest: URLRequest(url: url)).response(),
              let found = try? JSONDecoder().decode(Page.self, from: response.data).data.first?.id,
              found.first != "0", !found.isEmpty, found.utf8.allSatisfy({ (48...57).contains($0) }) else { throw problem }
        return found
    }
}

/// Finds the station Apple Music makes from an artist, which plays the artist and similar ones.
enum ArtistStation {
    static func item(for catalogID: String) async throws -> SavedItem {
        guard MusicAuthorization.currentStatus == .authorized else {
            throw SonosError("This iPhone has no access to Apple Music. Allow it in Settings, then try again.")
        }
        var request = MusicCatalogResourceRequest<Artist>(matching: \.id, equalTo: MusicItemID(catalogID))
        request.properties = [.station]
        guard let artist = try await request.response().items.first else {
            throw SonosError("Apple Music no longer has this artist.")
        }
        guard let station = artist.station, let item = MusicChoice(station)?.item else {
            throw SonosError("Apple Music has no station for “\(artist.name)”.")
        }
        return item
    }
}
