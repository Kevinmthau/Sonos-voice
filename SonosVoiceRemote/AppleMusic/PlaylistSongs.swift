import Foundation
import MediaPlayer
import MusicKit
import SonosLAN

/// Reads from Apple Music what Sonos needs to address a playlist: the IDs it is known by, and its songs.
///
/// Sonos opens most playlists from an ID alone. The songs of a long playlist, and of one Sonos refuses, are read here,
/// and the app adds them to the speaker one at a time.
enum PlaylistSongs {
    /// Every ID a playlist is known by. A playlist in a personal library can have a library ID (`p.`),
    /// and a shared ID (`pl.`) that also resolves for other Apple Accounts.
    static func identifiers(_ playlist: Playlist) -> Set<String> {
        identifiers(playlist, cloudIDs: persistentID(playlist.id.rawValue) == nil ? [:] : mediaPlaylistIDs())
    }

    /// The songs of a saved playlist, in playlist order.
    static func tracks(for item: SavedItem) async throws -> [ApplePlaylistTrack] {
        guard MusicAuthorization.currentStatus == .authorized else {
            throw SonosError("This iPhone has no access to Apple Music. Allow it in Settings, then try again.")
        }
        var failure: Error = SonosError("Apple Music no longer has this playlist.")
        do {
            let cloudIDs = mediaPlaylistIDs()
            let mine = try await libraryPages(MusicLibraryRequest<Playlist>())
                .filter { !identifiers($0, cloudIDs: cloudIDs).isDisjoint(with: item.appleIDs) }
            if mine.count == 1 {
                return await tracks(try await entries(mine[0], library: true))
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
                    return try await cloudLibraryTracks(id).map { ApplePlaylistTrack(identifiers: identifiers($0), title: $0.title) }
                }
                let request = MusicCatalogResourceRequest<Playlist>(matching: \.id, equalTo: MusicItemID(id))
                if let found = try await request.response().items.first {
                    return await tracks(try await entries(found, library: false))
                }
            } catch {
                try Task.checkCancellation()
                failure = error
            }
        }
        throw failure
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

    private static func entries(_ playlist: Playlist, library: Bool) async throws -> [Playlist.Entry] {
        let loaded = try await playlist.with([.entries], preferredSource: library ? .library : .catalog)
        var page = loaded.entries
        var all: [Playlist.Entry] = []
        while let current = page {
            try Task.checkCancellation()
            all.append(contentsOf: current)
            guard current.hasNextBatch else { break }
            guard let next = try await current.nextBatch(), !next.isEmpty else {
                throw SonosError("Apple Music returned only part of the playlist.")
            }
            page = next
        }
        guard !all.isEmpty else { throw SonosError("Apple Music returned no songs for the playlist.") }
        return all.enumerated().sorted {
            $0.element.position == $1.element.position ? $0.offset < $1.offset : $0.element.position < $1.element.position
        }.map(\.element)
    }

    /// One page of an Apple Music API library playlist's tracks.
    private struct LibraryTrackPage: Decodable {
        let data: [Track]
        let next: String?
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
            guard let url = components.url else { throw SonosError("The Apple Music playlist ID is not valid.") }
            let response = try await MusicDataRequest(urlRequest: URLRequest(url: url)).response()
            let page = try JSONDecoder().decode(LibraryTrackPage.self, from: response.data)
            tracks.append(contentsOf: page.data)
            if page.next == nil { return tracks }
            guard !page.data.isEmpty else { throw SonosError("Apple Music returned only part of the playlist.") }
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

    /// A song's one catalog ID, which a library song carries in its play parameters. Nil when it has none,
    /// as for a song added from outside Apple Music, or when its IDs disagree.
    static func catalogID(of song: Song) -> String? {
        let catalog = identifiers(song).filter { $0.first != "0" && !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }
        return catalog.count == 1 ? catalog.first : nil
    }

    private static func identifiers(_ song: Song) -> Set<String> {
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
        let serviceIDs = entries.map { identifiers($0) }
        // A song stored on this iPhone can carry only a local number. MediaPlayer knows its catalog ID.
        let localIDs: [UInt64?] = zip(entries, serviceIDs).map { entry, ids in
            guard ids.isEmpty, case .song(let song) = entry.item,
                  PlaybackParameters(song.playParameters)?.isLibrary == true else { return nil }
            return persistentID(song.id.rawValue)
        }
        let needed = Set(localIDs.compactMap { $0 })
        let storeIDs = needed.isEmpty ? [:] : await Task.detached { mediaStoreIDs(needed) }.value
        return entries.indices.map { index in
            var ids = serviceIDs[index]
            if let localID = localIDs[index], let id = storeIDs[localID] { ids.insert(id) }
            return ApplePlaylistTrack(identifiers: ids, title: entries[index].title)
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
        var values = [libraryId, catalogId]
        if kind == "playlist" { values.append(globalId) }
        if let id, isLibrary != true || id.hasPrefix("i.") || ApplePlaylistID(id) != nil {
            values.append(id)
        }
        return Set(values.compactMap { $0 }.filter { !$0.isEmpty && $0 != "0" })
    }
}
