import Foundation
import MediaPlayer
import MusicKit
import Observation
import SonosLAN

/// A playlist the chosen Sonos speaker can expand with its linked Apple Music account.
enum LocalPlaylist {
    case favorite(DirectoryItem)
    case library(ApplePlaylistID, title: String, musicID: String, aliases: Set<String> = [])

    var title: String {
        switch self {
        case .favorite(let item): return item.title
        case .library(_, let title, _, _): return title
        }
    }

    var sortKey: String {
        switch self {
        case .favorite(let item): return item.applePlaylistID ?? item.identity
        case .library(_, _, let musicID, _): return musicID
        }
    }

    var providerIDs: Set<String> {
        switch self {
        case .favorite(let favorite): return Set([favorite.applePlaylistID].compactMap { $0 })
        case .library(let id, _, _, let aliases): return aliases.union([id.value])
        }
    }

    static func library(title: String, musicID: String, identifiers: Set<String>) -> Self? {
        // Shared playlist IDs also resolve when the phone and Sonos use different library accounts.
        let references = identifiers.sorted().compactMap(ApplePlaylistID.init)
        guard let id = references.first(where: { !$0.value.hasPrefix("p.") }) ?? references.first else { return nil }
        return .library(id, title: title, musicID: musicID, aliases: Set(references.map(\.value)))
    }

}

/// One playlist occurrence: what the track list shows and what Sonos needs to add the song.
struct PlaylistSong {
    let track: ApplePlaylistTrack
    let artwork: Artwork?
    let added: Date?
}

/// One page of an Apple Music API library playlist's tracks relationship.
private struct LibraryTrackPage: Decodable {
    let data: [Track]
    let next: String?
}

@MainActor @Observable
final class AppleMusicLibrary {
    var authorization = MusicAuthorization.currentStatus
    var playlists: [Playlist] = []
    var recentlyAdded: [Song] = []
    var loading = false
    var error: String?
    private var loaded = false

    func connect() async {
        _ = await MusicAuthorization.request()
        await load()
    }

    private func hasLibraryAccess() -> Bool {
        authorization = MusicAuthorization.currentStatus
        if authorization == .authorized { return true }
        playlists = []
        recentlyAdded = []
        loaded = false
        error = nil
        return false
    }

    func load(force: Bool = false) async {
        guard hasLibraryAccess(), !loading, !loaded || force else { return }
        loading = true
        defer { loading = false }
        do {
            var request = MusicLibraryRequest<Playlist>()
            request.sort(by: \.name, ascending: true)
            var recent = MusicLibraryRequest<Song>()
            recent.sort(by: \.libraryAddedDate, ascending: false)
            recent.limit = 30
            let playlistRequest = request
            let recentRequest = recent
            async let lists = Self.libraryPages(playlistRequest)
            async let songs = recentRequest.response()
            let fetched = try await lists
            let added = try? await songs
            guard hasLibraryAccess() else { return }
            playlists = fetched
            if let added { recentlyAdded = Array(added.items) }
            loaded = true
            error = nil
        } catch {
            #if targetEnvironment(simulator)
            self.error = "This simulator could not read an Apple Music library. Use a signed-in iPhone to check your personal playlists."
            #else
            self.error = "Apple Music could not load your library. Check your Music sign-in and library access in Settings, then retry."
            #endif
        }
    }

    static func libraryPages<T>(_ base: MusicLibraryRequest<T>) async throws -> [T] where T: MusicLibraryRequestable {
        var request = base
        request.limit = 100
        var result: [T] = []
        while true {
            try Task.checkCancellation()
            let page = try await request.response().items
            result.append(contentsOf: page)
            if page.isEmpty || page.count < request.limit { return result }
            request.offset += page.count
        }
    }

    static func entries(_ playlist: Playlist, library: Bool) async throws -> [Playlist.Entry] {
        let loaded = try await playlist.with([.entries], preferredSource: library ? .library : .catalog)
        guard loaded.entries != nil else { throw ProbeError("The track list is unavailable. You can still play the playlist on Sonos.") }
        var page = loaded.entries
        var all: [Playlist.Entry] = []
        while let current = page {
            try Task.checkCancellation()
            all.append(contentsOf: current)
            guard current.hasNextBatch else { break }
            guard let next = try await current.nextBatch(), !next.isEmpty else { throw ProbeError("Apple Music returned an incomplete playlist.") }
            page = next
        }
        return all.enumerated().sorted {
            $0.element.position == $1.element.position ? $0.offset < $1.offset : $0.element.position < $1.element.position
        }.map(\.element)
    }

    static func voicePlaylists() async throws -> [LocalPlaylist] {
        guard MusicAuthorization.currentStatus == .authorized else { return [] }
        let lists = try await libraryPages(MusicLibraryRequest<Playlist>())
        let cloudIDs = mediaPlaylistIDs()
        return lists.compactMap { list in
            .library(title: list.name, musicID: list.id.rawValue, identifiers: identifiers(list, cloudIDs: cloudIDs))
        }
    }

    static func matchingPlaylist(for favorite: DirectoryItem, in playlists: [Playlist]) -> Playlist? {
        let cloudIDs = mediaPlaylistIDs()
        if let favoriteID = favorite.applePlaylistID {
            let exact = playlists.filter { identifiers($0, cloudIDs: cloudIDs).contains(favoriteID) }
            if !exact.isEmpty { return exact.count == 1 ? exact[0] : nil }
        }
        // A local library playlist may expose only a device-specific numeric ID.
        // Only a unique title can bridge such an item to a Sonos favorite.
        let named = playlists.filter { $0.name.compare(favorite.title, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
        guard named.count == 1, let match = named.first else { return nil }
        if let favoriteID = favorite.applePlaylistID {
            // A single playlist can have both a private p. ID and a shared pl. ID.
            let conflicts = identifiers(match, cloudIDs: cloudIDs).compactMap(ApplePlaylistID.init).contains {
                $0.value.hasPrefix("p.") == favoriteID.hasPrefix("p.")
            }
            if conflicts { return nil }
        }
        return match
    }

    static func playbackSongs(for item: LocalPlaylist) async throws -> [PlaylistSong] {
        guard MusicAuthorization.currentStatus == .authorized else { return [] }
        let lists = try await libraryPages(MusicLibraryRequest<Playlist>())
        let playlist: Playlist?
        switch item {
        case .favorite(let favorite):
            playlist = matchingPlaylist(for: favorite, in: lists)
            if playlist == nil, let id = favorite.applePlaylistID { return try await favoriteSongs(id) }
        case .library(_, _, let musicID, _):
            let cloudIDs = mediaPlaylistIDs()
            let matches = lists.filter { $0.id.rawValue == musicID || !identifiers($0, cloudIDs: cloudIDs).isDisjoint(with: item.providerIDs) }
            playlist = matches.count == 1 ? matches[0] : nil
        }
        guard let playlist else { return [] }
        let loaded = try await entries(playlist, library: true)
        return await songs(loaded)
    }

    static func songs(_ entries: [Playlist.Entry]) async -> [PlaylistSong] {
        let tracks = await playbackTracks(entries)
        return zip(entries, tracks).map { entry, track in
            PlaylistSong(track: track, artwork: entry.artwork, added: entry.libraryAddedDate)
        }
    }

    /// Reads a Sonos favorite's songs by the Apple Music playlist ID the favorite stores. Use it when no
    /// playlist in this iPhone's library matches the favorite. A personal playlist ID (p.) belongs to one
    /// Apple Account, so it resolves only when this iPhone and Sonos use the same account.
    static func favoriteSongs(_ id: String) async throws -> [PlaylistSong] {
        guard MusicAuthorization.currentStatus == .authorized, let playlistID = ApplePlaylistID(id) else { return [] }
        let unavailable = ProbeError("This iPhone could not read the favorite’s songs from Apple Music. Sonos can still try to open the playlist.")
        if playlistID.value.hasPrefix("p.") {
            let tracks: [Track]
            do {
                tracks = try await cloudLibraryTracks(playlistID.value)
            } catch {
                try Task.checkCancellation()
                throw unavailable
            }
            return tracks.map { track -> PlaylistSong in
                var added: Date?
                if case .song(let song) = track { added = song.libraryAddedDate }
                return PlaylistSong(track: ApplePlaylistTrack(identifiers: identifiers(track), title: track.title, artist: track.artistName),
                                    artwork: track.artwork, added: added)
            }
        }
        let request = MusicCatalogResourceRequest<Playlist>(matching: \.id, equalTo: MusicItemID(playlistID.value))
        let found: Playlist?
        do {
            found = try await request.response().items.first
        } catch {
            try Task.checkCancellation()
            throw unavailable
        }
        guard let found else { throw unavailable }
        let loaded = try await entries(found, library: false)
        return await songs(loaded)
    }

    /// The Apple Music API returns a cloud library playlist's songs in playlist order, 100 at a time.
    private static func cloudLibraryTracks(_ id: String) async throws -> [Track] {
        var tracks: [Track] = []
        while true {
            try Task.checkCancellation()
            var components = URLComponents()
            components.scheme = "https"
            components.host = "api.music.apple.com"
            components.path = "/v1/me/library/playlists/\(id)/tracks"
            components.queryItems = [URLQueryItem(name: "limit", value: "100"), URLQueryItem(name: "offset", value: String(tracks.count))]
            guard let url = components.url else { throw ProbeError("The Apple Music playlist reference is invalid.") }
            let response = try await MusicDataRequest(urlRequest: URLRequest(url: url)).response()
            let page = try JSONDecoder().decode(LibraryTrackPage.self, from: response.data)
            tracks.append(contentsOf: page.data)
            if page.next == nil { return tracks }
            guard !page.data.isEmpty else { throw ProbeError("Apple Music returned an incomplete playlist.") }
        }
    }

    /// Explains why Sonos refused a playlist and why the app could not add its songs one at a time instead.
    /// fromFavorite says whether the playlist was started from a Sonos favorite rather than from Library → Playlists.
    static func rejectionMessage(title: String, rejection: PlaylistRejectedError, fromFavorite: Bool,
                                 authorized: Bool = MusicAuthorization.currentStatus == .authorized) -> String {
        let start = "Sonos could not open “\(title)” (error \(rejection.code)), and the app could not add its songs one at a time instead."
        if !authorized, rejection.reason == .noSongList {
            return start + " Connect Apple Music in Music so the app can read the playlist’s songs, then try again."
        }
        switch rejection.reason {
        case .noSongList:
            if fromFavorite {
                return start + " This iPhone could not read the playlist’s songs from Apple Music. Check that this iPhone and Sonos use the same Apple Account, or open the playlist from Library → Playlists in Music."
            }
            return start + " This iPhone could not read the playlist’s songs from Apple Music. Check that the playlist opens in Music, then try again."
        case .noAddressableSongs:
            let songs = rejection.songCount == 1 ? "its song" : "any of its \(rejection.songCount) songs"
            return start + " Apple Music could not identify \(songs)."
        case .unusableReference:
            return start + " Sonos did not supply the account details needed to add songs one at a time. Check that the playlist plays with the linked account in the Sonos app."
        }
    }

    static func identifiers(_ playlist: Playlist) -> Set<String> {
        identifiers(playlist, cloudIDs: persistentID(playlist.id.rawValue) == nil ? [:] : mediaPlaylistIDs())
    }

    private static func identifiers(_ playlist: Playlist, cloudIDs: [UInt64: String]) -> Set<String> {
        var ids: Set<String> = [playlist.id.rawValue]
        if let localID = persistentID(playlist.id.rawValue), let cloudID = cloudIDs[localID] { ids.insert(cloudID) }
        ids.formUnion(PlaybackParameters(playlist.playParameters)?.serviceIDs(kind: "playlist") ?? [])
        if let url = playlist.url, url.host?.lowercased() == "music.apple.com", url.pathComponents.contains("playlist") {
            ids.insert(url.lastPathComponent)
        }
        return ids
    }

    private static func mediaPlaylistIDs() -> [UInt64: String] {
        guard MPMediaLibrary.authorizationStatus() == .authorized else { return [:] }
        var ids: [UInt64: String] = [:]
        for case let playlist as MPMediaPlaylist in MPMediaQuery.playlists().collections ?? [] {
            if let id = playlist.cloudGlobalID, ApplePlaylistID(id) != nil { ids[playlist.persistentID] = id }
        }
        return ids
    }

    nonisolated static func identifiers(_ entry: Playlist.Entry) -> Set<String> {
        if case .song(let song) = entry.item { return identifiers(song) }
        return PlaybackParameters(entry.playParameters)?.serviceIDs(kind: "song") ?? []
    }

    nonisolated static func identifiers(_ track: Track) -> Set<String> {
        if case .song(let song) = track { return identifiers(song) }
        return PlaybackParameters(track.playParameters)?.serviceIDs(kind: "song") ?? []
    }

    nonisolated static func identifiers(_ song: Song) -> Set<String> {
        var ids = PlaybackParameters(song.playParameters)?.serviceIDs(kind: "song") ?? []
        if song.id.rawValue.hasPrefix("i.") { ids.insert(song.id.rawValue) }
        if let url = song.url, url.host?.lowercased() == "music.apple.com" {
            if let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "i" })?.value {
                ids.insert(id)
            } else if url.pathComponents.contains("song") { ids.insert(url.lastPathComponent) }
        }
        return ids
    }

    nonisolated static func playbackTracks(_ entries: [Playlist.Entry],
        lookupStoreIDs: (Set<UInt64>) -> [UInt64: String] = mediaStoreIDs) async -> [ApplePlaylistTrack] {
        let serviceIDs = entries.map(identifiers)
        let localIDs: [UInt64?] = zip(entries, serviceIDs).map { entry, ids in
            guard ids.isEmpty, case .song(let song) = entry.item,
                  PlaybackParameters(song.playParameters)?.isLibrary == true else { return nil }
            return persistentID(song.id.rawValue)
        }
        let needed = Set(localIDs.compactMap { $0 })
        let storeIDs = needed.isEmpty ? [:] : lookupStoreIDs(needed)
        return entries.indices.map { index in
            var ids = serviceIDs[index]
            if let localID = localIDs[index], let id = storeIDs[localID] { ids.insert(id) }
            return ApplePlaylistTrack(identifiers: ids, title: entries[index].title, artist: entries[index].artistName)
        }
    }

    nonisolated private static func mediaStoreIDs(_ needed: Set<UInt64>) -> [UInt64: String] {
        guard MPMediaLibrary.authorizationStatus() == .authorized else { return [:] }
        var found: [UInt64: String] = [:]
        var unseen = needed
        func collect(_ items: [MPMediaItem]) {
            for song in items where unseen.remove(song.persistentID) != nil {
                let id = song.playbackStoreID
                if let parsed = UInt64(id), parsed > 0 { found[song.persistentID] = id }
                if unseen.isEmpty { return }
            }
        }
        collect(MPMediaQuery.songs().items ?? [])
        if !unseen.isEmpty {
            // Playlist members can exist without being added to the Songs collection.
            for playlist in MPMediaQuery.playlists().collections ?? [] {
                collect(playlist.items)
                if unseen.isEmpty { break }
            }
        }
        return found
    }

    // MusicKit encodes some MediaPlayer persistent IDs as signed decimal numbers.
    nonisolated static func persistentID(_ id: String) -> UInt64? {
        UInt64(id) ?? Int64(id).map(UInt64.init(bitPattern:))
    }
}

/// MusicKit exposes playParams through Codable. MediaPlayer persistent IDs can also
/// be positive decimals, so only accept numeric service IDs from catalog context.
private struct PlaybackParameters: Decodable {
    let kind: String
    let id: String?
    let isLibrary: Bool?
    let libraryId: String?
    let catalogId: String?
    let globalId: String?

    init?(_ parameters: PlayParameters?) {
        guard let parameters, let data = try? JSONEncoder().encode(parameters),
              let fields = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        self = fields
    }

    func serviceIDs(kind expected: String) -> Set<String> {
        guard kind == expected else { return [] }
        var values = [libraryId, catalogId]
        if kind == "playlist" { values.append(globalId) }
        if let id, isLibrary != true || id.hasPrefix("i.") || ApplePlaylistID(id) != nil {
            values.append(id)
        }
        return Set(values.compactMap { $0 }.filter { !$0.isEmpty && $0 != "0" })
    }
}

extension AppleMusicLibrary {
    /// The Apple Music station for a song, or for its first artist when the song has none.
    nonisolated static func station(for song: Song) async throws -> Station? {
        let detailed = try await song.with([.station, .artists], preferredSource: .catalog)
        if let station = detailed.station { return station }
        guard let artist = detailed.artists?.first else { return nil }
        return try await station(for: artist)
    }

    nonisolated static func station(for artist: Artist) async throws -> Station? {
        try await artist.with([.station], preferredSource: .catalog).station
    }

    /// The station for the song Sonos is playing, from the catalog or library ID in its track URI.
    nonisolated static func station(songID: String) async throws -> Station? {
        let song: Song?
        if songID.hasPrefix("i.") {
            // Library Song IDs in MusicKit are MediaPlayer persistent IDs, not the i. IDs Sonos uses,
            // so ask the Apple Music API for the catalog edition of the library song instead.
            guard let id = songID.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: ".-_"))),
                  let url = URL(string: "https://api.music.apple.com/v1/me/library/songs/\(id)/catalog") else { return nil }
            let response = try await MusicDataRequest(urlRequest: URLRequest(url: url)).response()
            song = try JSONDecoder().decode(MusicItemCollection<Song>.self, from: response.data).first
        } else {
            song = try await MusicCatalogResourceRequest<Song>(matching: \.id, equalTo: MusicItemID(songID)).response().items.first
        }
        guard let song else { return nil }
        return try await station(for: song)
    }
}
