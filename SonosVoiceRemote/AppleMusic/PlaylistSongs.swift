import Foundation
import MediaPlayer
import MusicKit
import SonosLAN

/// Reads from Apple Music what Sonos needs to address a playlist or album: the IDs it is known by, and its songs.
///
/// Sonos opens most of them from an ID alone. The songs of a long playlist, and of a playlist or album Sonos refuses, are
/// read here, and the app adds them to the speaker one at a time.
enum PlaylistSongs {
    /// Every ID a playlist is known by. A playlist in a personal library can have a library ID (`p.`),
    /// and a shared ID (`pl.`) that also resolves for other Apple Accounts.
    static func identifiers(_ playlist: Playlist) -> Set<String> {
        identifiers(playlist, cloudIDs: persistentID(playlist.id.rawValue) == nil ? [:] : mediaPlaylistIDs())
    }

    /// The songs of a saved playlist or album, in order.
    static func tracks(for item: SavedItem) async throws -> [ApplePlaylistTrack] {
        guard MusicAuthorization.currentStatus == .authorized else {
            throw SonosError("This iPhone has no access to Apple Music. Allow it in Settings, then try again.")
        }
        return item.kind == .album ? try await albumTracks(item) : try await playlistTracks(item)
    }

    private static func playlistTracks(_ item: SavedItem) async throws -> [ApplePlaylistTrack] {
        var failure: Error = SonosError("Apple Music no longer has this playlist.")
        do {
            let cloudIDs = mediaPlaylistIDs()
            let mine = try await libraryPages(MusicLibraryRequest<Playlist>())
                .filter { !identifiers($0, cloudIDs: cloudIDs).isDisjoint(with: item.appleIDs) }
            if mine.count == 1 {
                return await tracks(try await entries(ofLibraryPlaylist: mine[0]))
            }
        } catch {
            // The library may not have all of it on this iPhone yet. Apple Music can still have it under one of its IDs.
            try Task.checkCancellation()
            failure = error
        }
        for id in item.appleIDs {
            do {
                if id.hasPrefix("p.") {
                    // A personal playlist ID belongs to one Apple Account, so this works only when
                    // this iPhone and Sonos use the same account.
                    return try await listedTracks("me/library/playlists/\(id)").map { ApplePlaylistTrack(identifiers: identifiers($0), title: $0.title) }
                }
                if let found = try await catalogTracks("playlists/\(id)") {
                    return found.map { ApplePlaylistTrack(identifiers: identifiers($0), title: $0.title) }
                }
            } catch {
                try Task.checkCancellation()
                failure = error
            }
        }
        throw failure
    }

    /// The songs of an album by the ID under which `read` finds the most songs Sonos can be asked for, or the first of these.
    /// The library may have only some of the album, and the catalog may have lost songs the library keeps.
    static func albumTracks(_ item: SavedItem, read: (String) async throws -> [ApplePlaylistTrack]? = albumTracks(id:)) async throws -> [ApplePlaylistTrack] {
        var failure: Error = SonosError("Apple Music no longer has this album.")
        var best: (songs: [ApplePlaylistTrack], named: Int)?
        for id in item.appleIDs {
            do {
                guard let found = try await read(id) else { continue }
                let named = found.filter { song in catalogID(among: song.identifiers) != nil || song.identifiers.contains { $0.hasPrefix("i.") } }.count
                if !found.isEmpty, named > best?.named ?? -1 { best = (found, named) }
                // A list without gaps needs no other.
                if named > 0, named == found.count { break }
            } catch {
                try Task.checkCancellation()
                failure = error
            }
        }
        if let best { return best.songs }
        throw failure
    }

    /// The songs Apple Music lists for one ID of an album. Nil when it has no such album.
    private static func albumTracks(id: String) async throws -> [ApplePlaylistTrack]? {
        if id.hasPrefix("l.") {
            // As with a personal playlist, only when this iPhone and Sonos use the same account.
            return try await listedTracks("me/library/albums/\(id)").map { ApplePlaylistTrack(identifiers: identifiers($0), title: $0.title) }
        }
        guard id.hasPrefix(localAlbum) else {
            return try await catalogTracks("albums/\(id)")?.map { track in
                if case .song(let song) = track { return ApplePlaylistTrack(identifiers: identifiers(ofCatalogSong: song), title: song.title) }
                return ApplePlaylistTrack(identifiers: identifiers(track), title: track.title)
            }
        }
        var request = MusicLibraryRequest<Album>()
        request.filter(matching: \.id, equalTo: MusicItemID(String(id.dropFirst(localAlbum.count))))
        guard let found = try await request.response().items.first else { return nil }
        let songs = try await all(found.with([.tracks], preferredSource: .library).tracks)
        return await tracks(songs.map { track in
            if case .song(let song) = track { return (identifiers(ofLibrarySong: song), song, song.title) }
            return (identifiers(track), nil, track.title)
        }, inLibrary: true)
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

    /// The entries of a playlist in the library on this iPhone, in order.
    private static func entries(ofLibraryPlaylist playlist: Playlist) async throws -> [Playlist.Entry] {
        let loaded = try await playlist.with([.entries], preferredSource: .library)
        return try await all(loaded.entries).enumerated().sorted {
            $0.element.position == $1.element.position ? $0.offset < $1.offset : $0.element.position < $1.element.position
        }.map(\.element)
    }

    /// All songs of a playlist or album in the library on this iPhone, whose first batch is `first`. Never pass one from the
    /// catalog: MusicKit ends the app when asked for its next batch. `catalogTracks` reads those.
    private static func all<T>(_ first: MusicItemCollection<T>?) async throws -> [T] {
        var page = first
        var all: [T] = []
        while let current = page {
            try Task.checkCancellation()
            all.append(contentsOf: current)
            guard current.hasNextBatch else { break }
            guard let next = try await current.nextBatch(), !next.isEmpty else {
                throw SonosError("Apple Music returned only some of the songs.")
            }
            page = next
        }
        guard !all.isEmpty else { throw SonosError("Apple Music returned no songs.") }
        return all
    }

    /// The songs of a playlist or album in the catalog, in order. `path` names it, such as `playlists/pl.abc`. Nil when the
    /// catalog has no such playlist or album.
    private static func catalogTracks(_ path: String) async throws -> [Track]? {
        let country = try await MusicDataRequest.currentCountryCode
        do {
            let tracks = try await listedTracks("catalog/\(country)/\(path)")
            guard !tracks.isEmpty else { throw SonosError("Apple Music returned no songs.") }
            return tracks
        } catch let error as MusicDataRequest.Error where error.status == 404 {
            return nil
        }
    }

    /// One page of the tracks of a playlist or album in the Apple Music API.
    private struct TrackPage: Decodable {
        let data: [Track]
        let next: String?
    }

    /// The Apple Music API returns the songs of a playlist or album in order, 100 at a time. `path` names it, such as
    /// `me/library/playlists/p.abc`.
    static func listedTracks(_ path: String, load: (URL) async throws -> Data = { try await MusicDataRequest(urlRequest: URLRequest(url: $0)).response().data })
        async throws -> [Track] {
        var tracks: [Track] = []
        while true {
            try Task.checkCancellation()
            var components = URLComponents()
            components.scheme = "https"
            components.host = "api.music.apple.com"
            components.path = "/v1/\(path)/tracks"
            components.queryItems = [URLQueryItem(name: "limit", value: "100"), URLQueryItem(name: "offset", value: String(tracks.count))]
            guard let url = components.url else { throw SonosError("The Apple Music ID is not valid.") }
            let page = try JSONDecoder().decode(TrackPage.self, from: await load(url))
            tracks.append(contentsOf: page.data)
            if page.next == nil { return tracks }
            guard !page.data.isEmpty else { throw SonosError("Apple Music returned only some of the songs.") }
        }
    }

    static func identifiers(_ playlist: Playlist, cloudIDs: [UInt64: String]) -> Set<String> {
        var ids: Set<String> = [playlist.id.rawValue]
        if let localID = persistentID(playlist.id.rawValue), let cloudID = cloudIDs[localID] { ids.insert(cloudID) }
        ids.formUnion(PlaybackParameters(playlist.playParameters)?.serviceIDs(kind: "playlist") ?? [])
        if let url = playlist.url, url.host?.lowercased() == "music.apple.com", url.pathComponents.contains("playlist") {
            ids.insert(url.lastPathComponent)
        }
        return ids
    }

    /// Marks the number of an album in the library on this iPhone, which means nothing to Sonos. The app finds its songs by it.
    static let localAlbum = "library-album:"

    /// Every ID an album is known by, in the order to ask Sonos for them.
    static func identifiers(_ album: Album) -> [String] {
        let parameters = PlaybackParameters(album.playParameters)
        var ids = parameters?.serviceIDs(kind: "album") ?? []
        if let url = album.url, url.host?.lowercased() == "music.apple.com", url.pathComponents.contains("album") {
            ids.insert(url.lastPathComponent)
        }
        return albumIDs(ids, own: album.id.rawValue, inLibrary: parameters?.isLibrary == true)
    }

    /// Sorts out the IDs of an album whose `own` ID is this one. The catalog ID comes first, as it also works when Sonos uses
    /// another Apple Account. An album `inLibrary` has a number of its own that could be taken for a catalog ID.
    static func albumIDs(_ ids: Set<String>, own: String, inLibrary: Bool) -> [String] {
        let isLocal = inLibrary && !own.hasPrefix("l.")
        let number = isLocal ? persistentID(own) : nil
        let known = (isLocal ? ids : ids.union([own])).filter { AppleAlbumID($0) != nil && (number == nil || persistentID($0) != number) }
            .sorted { ($0.hasPrefix("l.") ? 1 : 0, $0) < ($1.hasPrefix("l.") ? 1 : 0, $1) }
        return isLocal ? known + [localAlbum + own] : known
    }

    /// MusicKit names a playlist stored on this iPhone by a number. MediaPlayer knows the cloud ID behind it.
    static func mediaPlaylistIDs() -> [UInt64: String] {
        guard MPMediaLibrary.authorizationStatus() == .authorized else { return [:] }
        var ids: [UInt64: String] = [:]
        for case let playlist as MPMediaPlaylist in MPMediaQuery.playlists().collections ?? [] {
            if let id = playlist.cloudGlobalID, ApplePlaylistID(id) != nil { ids[playlist.persistentID] = id }
        }
        return ids
    }

    private static func identifiers(_ entry: Playlist.Entry) -> Set<String> {
        if case .song(let song) = entry.item { return identifiers(song) }
        return PlaybackParameters(entry.playParameters)?.serviceIDs(kind: "song") ?? []
    }

    private static func identifiers(_ track: Track) -> Set<String> {
        if case .song(let song) = track { return identifiers(song) }
        return PlaybackParameters(track.playParameters)?.serviceIDs(kind: "song") ?? []
    }

    /// A song's one catalog ID among the IDs it is known by, which a library song carries in its play parameters. Nil when it
    /// has none, as for a song added from outside Apple Music, or when its IDs disagree.
    static func catalogID(among identifiers: Set<String>) -> String? {
        let catalog = identifiers.filter { $0.first != "0" && !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }
        return catalog.count == 1 ? catalog.first : nil
    }

    /// The IDs of a song of a catalog album. Apple Music still lists songs that no longer stream.
    static func identifiers(ofCatalogSong song: Song) -> Set<String> {
        song.playParameters == nil ? [] : identifiers(song)
    }

    /// Every ID each of `songs`, from the library on this iPhone, is known by.
    static func identifiers(of songs: [Song]) async -> [Set<String>] {
        await tracks(songs.map { (identifiers(ofLibrarySong: $0), $0, $0.title) }, inLibrary: true).map(\.identifiers)
    }

    /// The IDs of a song from the library on this iPhone, without the number it has only there.
    private static func identifiers(ofLibrarySong song: Song) -> Set<String> {
        let number = persistentID(song.id.rawValue)
        return identifiers(song).filter { number == nil || persistentID($0) != number }
    }

    static func identifiers(_ song: Song) -> Set<String> {
        var ids = PlaybackParameters(song.playParameters)?.serviceIDs(kind: "song") ?? []
        if song.id.rawValue.hasPrefix("i.") { ids.insert(song.id.rawValue) }
        if let url = song.url, url.host?.lowercased() == "music.apple.com" {
            if let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "i" })?.value {
                ids.insert(id)
            } else if url.pathComponents.contains("song") { ids.insert(url.lastPathComponent) }
        }
        return ids
    }

    private static func tracks(_ entries: [Playlist.Entry]) async -> [ApplePlaylistTrack] {
        await tracks(entries.map { entry in
            if case .song(let song) = entry.item { return (identifiers(entry), song, entry.title) }
            return (identifiers(entry), nil, entry.title)
        })
    }

    /// Pass `inLibrary` for songs known to be from the library, which their play parameters need not say.
    private static func tracks(_ found: [(ids: Set<String>, song: Song?, title: String)], inLibrary: Bool = false) async -> [ApplePlaylistTrack] {
        // A song stored on this iPhone can carry only a local number. MediaPlayer knows its catalog ID.
        let localIDs: [UInt64?] = found.map { ids, song, _ in
            guard ids.isEmpty, let song, inLibrary || PlaybackParameters(song.playParameters)?.isLibrary == true else { return nil }
            return persistentID(song.id.rawValue)
        }
        let needed = Set(localIDs.compactMap { $0 })
        let storeIDs = needed.isEmpty ? [:] : await Task.detached { mediaStoreIDs(needed) }.value
        return zip(found, localIDs).map { entry, localID in
            var ids = entry.ids
            if let localID, let id = storeIDs[localID] { ids.insert(id) }
            return ApplePlaylistTrack(identifiers: ids, title: entry.title)
        }
    }

    private static func mediaStoreIDs(_ needed: Set<UInt64>) -> [UInt64: String] {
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

    /// MusicKit encodes some MediaPlayer persistent IDs as signed decimal numbers.
    private static func persistentID(_ id: String) -> UInt64? {
        UInt64(id) ?? Int64(id).map(UInt64.init(bitPattern:))
    }
}

/// MusicKit exposes play parameters only through Codable. MediaPlayer persistent IDs can also be positive
/// decimals, so a numeric ID counts as a catalog ID only when the item is not a library item.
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
        // A library ID that is only a number is the one the item has on this iPhone.
        var values = [libraryId.flatMap { Int($0) == nil && UInt64($0) == nil ? $0 : nil }, catalogId]
        if kind == "playlist" { values.append(globalId) }
        if let id, isLibrary != true || id.hasPrefix("i.") || id.hasPrefix("l.") || ApplePlaylistID(id) != nil {
            values.append(id)
        }
        return Set(values.compactMap { $0 }.filter { !$0.isEmpty && $0 != "0" })
    }
}
