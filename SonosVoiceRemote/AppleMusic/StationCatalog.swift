import Foundation
import MusicKit
import SonosLAN

/// A single start or refill. The planner asks for another batch only if the last one left too little choice.
/// MusicKit catalog requests use the listener's storefront. Nothing is fetched from the native station.
actor StationCatalog: StationCatalogReading {
    enum Request: Sendable, Hashable {
        case songs([String]), artist(String), seedAlbum(String), albums([String]), playlists([String]), library
    }

    struct ArtistDetails: Sendable {
        let id: String
        let name: String
        var genres: Set<String> = []
        var similar: [String] = []
        var albums: [String] = []
        var playlists: [String] = []
    }

    struct Page: Sendable {
        var songs: [StationTrack] = []
        var artists: [ArtistDetails] = []
        var songAlbums: [String: String] = [:]
        var albumPlaylists: [String: [String]] = [:]
        var library: [StationTrack] = []
    }

    typealias Reader = @Sendable (Request) async throws -> Page

    struct RateLimited: LocalizedError {
        let errorDescription: String? = "Apple Music is receiving too many requests. Please try again later."
    }

    /// A new tap or a history lookup shouldn't immediately repeat a request Apple has throttled.
    private actor Cooldown {
        static let shared = Cooldown()
        private var until = Date.distantPast

        func check() throws {
            if Date() < until { throw RateLimited() }
        }

        func note(_ response: HTTPURLResponse) {
            let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            until = max(until, Date().addingTimeInterval(seconds ?? 60))
        }
    }

    private let seeds: [StationSeed]
    private let variety: StationVariety
    private let saved: [SavedItem]
    private let lists: SongLists
    private let read: Reader
    private var stage = 0
    private var failure: Error?
    private var pool = StationPool(seeds: [], candidates: [])
    private var songs: [String: StationTrack] = [:]
    private var artists: [String: ArtistDetails] = [:]
    private var familiar: Set<String> = []
    private var savedLists: [String: Set<String>] = [:]
    private var moreArtists = Pending(), albums = Pending(), playlists = Pending(), personal = Pending()

    init(seeds: [StationSeed], variety: StationVariety, saved: [SavedItem], lists: SongLists,
         read: @escaping Reader = { try await StationCatalog.musicKit($0) }) {
        self.seeds = seeds
        self.variety = variety
        self.saved = saved
        self.lists = lists
        self.read = read
    }

    /// Consult several seeds in turn. If they share an album, playlist or artist, read it only once.
    private struct Pending {
        private var seen: Set<String> = []
        private var ids: [String] = []

        mutating func add(_ groups: [[String]]) {
            for index in 0..<(groups.map(\.count).max() ?? 0) {
                for group in groups where index < group.count {
                    if seen.insert(group[index]).inserted { ids.append(group[index]) }
                }
            }
        }

        mutating func take(_ count: Int) -> [String] {
            let next = Array(ids.prefix(count))
            ids.removeFirst(next.count)
            return next
        }
    }

    func next() async throws -> StationPool? {
        try Task.checkCancellation()
        if let limit = failure as? RateLimited { throw limit }
        guard stage < 4 else { return nil }
        if stage == 0 { try await resolve() }

        let lists = playlists.take(stage == 0 ? 4 : 6)
        let records = albums.take(stage == 0 ? 2 : 8)
        let related = moreArtists.take(stage == 0 ? 2 : 4)
        let seedSongs = Set(pool.seeds.map(\.id))
        let own = personal.take(50).filter { songs[$0] == nil && !seedSongs.contains($0) }
        var requests: [Request] = []
        if !lists.isEmpty { requests.append(.playlists(lists)) }
        if !records.isEmpty { requests.append(.albums(records)) }
        requests += related.map(Request.artist)
        if !own.isEmpty { requests.append(.songs(own)) }
        guard stage == 0 || !requests.isEmpty else {
            if pool.candidates.isEmpty, let failure { throw failure }
            return nil
        }

        let pages = try await fetch(requests)
        let neighbors = related.compactMap { pages[.artist($0)] }.flatMap(\.artists)
        albums.add(neighbors.map(\.albums))
        playlists.add(neighbors.map(\.playlists))
        if variety == .adventurous {
            let direct = Set(pool.seeds.compactMap(\.artistID).flatMap { pool.similar[$0] ?? [] })
            moreArtists.add(neighbors.filter { direct.contains($0.id) }.map(\.similar))
        }
        stage += 1
        // Album and playlist tracks sometimes name the artist without returning the relationship.
        // Do not choose between two artists of the same name.
        let names = Dictionary(grouping: artists.values, by: \.name)
        pool.candidates = songs.values.filter { !seedSongs.contains($0.id) }.sorted { $0.id < $1.id }.map { song in
            var track = song
            if track.artistID == nil, let matches = names[track.artist], matches.count == 1 {
                track.artistID = matches[0].id
            }
            if familiar.contains(track.id) { track.inLibrary = true }
            track.playlists.formUnion(savedLists[track.id] ?? [])
            return track
        }
        if pool.candidates.isEmpty, let limit = failure as? RateLimited { throw limit }
        return pool
    }

    private func resolve() async throws {
        guard !seeds.isEmpty else { throw SonosError("Add at least one song or artist.") }
        // Apple can answer with a different song ID in this storefront. Ask about each seed
        // individually so an equivalent song can't be assigned to the wrong seed.
        let ids = seeds.filter { $0.kind == .song }.map(\.catalogID)
        let initial = try await fetch(ids.map { .songs([$0]) } + [.library])
        func seedSong(_ id: String) -> StationTrack? { initial[.songs([id])]?.songs.first }
        let records = initial.values.reduce(into: [String: String]()) { $0.merge($1.songAlbums) { first, _ in first } }
        let artistIDs = seeds.compactMap { $0.kind == .artist ? $0.catalogID : seedSong($0.catalogID)?.artistID }
        moreArtists.add([artistIDs])
        albums.add([ids.compactMap { seedSong($0).flatMap { records[$0.id] } }])
        let details = try await fetch(moreArtists.take(artistIDs.count).map(Request.artist) + albums.take(ids.count).map(Request.seedAlbum))
        var contexts: [[String]] = []
        for seed in seeds {
            var resolved: StationTrack
            if seed.kind == .song, let song = seedSong(seed.catalogID) {
                resolved = song
            } else if seed.kind == .artist, let artist = artists[seed.catalogID] {
                resolved = StationTrack(id: "", title: "", artist: artist.name, artistID: artist.id, genres: artist.genres)
            } else {
                if let failure { throw SonosError("Apple Music couldn't load “\(seed.title)”. \(failure.localizedDescription)") }
                throw SonosError("Apple Music couldn't find “\(seed.title)” in your storefront. Edit the station to choose another seed.")
            }
            let artist = resolved.artistID.flatMap { artists[$0] }
            if resolved.genres.isEmpty { resolved.genres = artist?.genres ?? [] }
            let albumLists = records[resolved.id].flatMap { details[.seedAlbum($0)]?.albumPlaylists[$0] } ?? []
            // Apple associates these playlists with the seed album or artist. Only the tracks Apple
            // actually lists on each playlist will receive a matching context.
            let artistLists = artist?.playlists ?? []
            contexts += [albumLists, artistLists]
            resolved.playlists.formUnion(albumLists + artistLists)
            pool.seeds.append(resolved)
        }
        playlists.add(contexts)
        let roots = artistIDs.compactMap { artists[$0] }
        albums.add(roots.map(\.albums))
        moreArtists.add(roots.map(\.similar))
        try await includePersonalMusic(initial[.library]?.library ?? [])
    }

    private func includePersonalMusic(_ library: [StationTrack]) async throws {
        familiar = Set(library.map(\.id))
        let names = Set(pool.seeds.map(\.artist))
        let genres = Set(pool.seeds.flatMap(\.genres)).subtracting(["Music"])
        let local = library.filter { names.contains($0.artist) || !genres.isDisjoint(with: $0.genres) }
        let own = saved.filter { $0.kind == .song }.compactMap { PlaylistSongs.catalogID(among: Set($0.appleIDs)) }
        var matches = [local.map(\.id), own]
        for item in saved where item.kind == .playlist {
            try Task.checkCancellation()
            let ids = await lists.cached(of: item).compactMap { PlaylistSongs.catalogID(among: $0.identifiers) }
            let contents = Set(ids)
            let seedsHere = pool.seeds.indices.filter { index in
                let seed = pool.seeds[index]
                if !seed.id.isEmpty { return contents.contains(seed.id) }
                return contents.contains { songs[$0]?.sameArtist(as: seed) == true }
            }
            guard !seedsHere.isEmpty || contents.contains(where: { songs[$0] != nil }) else { continue }
            for index in seedsHere { pool.seeds[index].playlists.insert(item.id) }
            for id in contents { savedLists[id, default: []].insert(item.id) }
            matches.append(Array(ids.prefix(100)))
        }
        personal.add(matches)
    }

    /// Up to three in flight. Keep successful neighbors when one lookup fails. A rate limit ends
    /// expansion for this mix, with no retries. Seed resolution checks that all required rows arrived.
    private func fetch(_ requests: [Request]) async throws -> [Request: Page] {
        var pages: [Request: Page] = [:]
        for start in stride(from: 0, to: requests.count, by: 3) {
            try Task.checkCancellation()
            if failure is RateLimited { break }
            let results = await withTaskGroup(of: (Int, Result<Page, Error>).self) { group in
                for (index, request) in requests.dropFirst(start).prefix(3).enumerated() {
                    group.addTask { [read] in
                        do {
                            try Task.checkCancellation()
                            return (index, .success(try await read(request)))
                        } catch { return (index, .failure(error)) }
                    }
                }
                var batch: [(Int, Result<Page, Error>)] = []
                for await result in group { batch.append(result) }
                return batch.sorted { $0.0 < $1.0 }
            }
            try Task.checkCancellation()
            for (index, result) in results {
                switch result {
                case .failure(let error):
                    if error is CancellationError { throw error }
                    if error is RateLimited || (failure == nil && requests[start + index] != .library) { failure = error }
                case .success(let page):
                    pages[requests[start + index]] = page
                    for artist in page.artists {
                        artists[artist.id] = artist
                        pool.similar[artist.id] = Set(artist.similar)
                    }
                    for var track in page.songs {
                        if let earlier = songs[track.id] {
                            track.playlists.formUnion(earlier.playlists)
                            track.genres.formUnion(earlier.genres)
                            track.isrc = track.isrc ?? earlier.isrc
                            track.artistID = track.artistID ?? earlier.artistID
                            track.duration = track.duration ?? earlier.duration
                        }
                        songs[track.id] = track
                    }
                }
            }
        }
        return pages
    }
}

extension StationCatalog {
    /// A history lookup never asks permission on its own.
    static func track(for song: AppleSongReference) async throws -> StationTrack {
        try checkAuthorization()
        let id: String
        switch song {
        case .catalog(let value): id = value
        case .library(let value):
            try await Cooldown.shared.check()
            id = try await SongStation.catalogID(ofLibrarySong: value)
        }
        try Task.checkCancellation()
        guard let track = try await musicKit(.songs([id])).songs.first else {
            throw SonosError("Apple Music couldn't find this song in your storefront.")
        }
        return track
    }

    private static func checkAuthorization() throws {
        guard MusicAuthorization.currentStatus == .authorized else {
            throw SonosError("Allow this iPhone to access Apple Music in Add from Apple Music or Settings, then try again.")
        }
    }

    private static func musicKit(_ request: Request) async throws -> Page {
        try checkAuthorization()
        try await Cooldown.shared.check()
        do {
            return try await load(request)
        } catch let error as MusicDataRequest.Error where error.status == 429 {
            await Cooldown.shared.note(error.originalResponse.urlResponse)
            throw RateLimited()
        }
    }

    private static func load(_ request: Request) async throws -> Page {
        try Task.checkCancellation()
        var page = Page()
        switch request {
        case .songs(let ids):
            var query = ids.count == 1 ? MusicCatalogResourceRequest<Song>(matching: \.id, equalTo: MusicItemID(ids[0]))
                                       : MusicCatalogResourceRequest<Song>(matching: \.id, memberOf: ids.map { MusicItemID($0) })
            query.properties = [.artists, .albums]
            for song in try await query.response().items {
                if let track = catalogTrack(song) {
                    page.songs.append(track)
                    page.songAlbums[track.id] = song.albums?.first?.id.rawValue
                }
            }
        case .artist(let id):
            // Relationship views such as similar artists and featured playlists are documented
            // for individual artist requests. Lists of song and playlist IDs can be batched.
            var query = MusicCatalogResourceRequest<Artist>(matching: \.id, equalTo: MusicItemID(id))
            query.properties = [.albums, .featuredPlaylists, .playlists, .similarArtists, .topSongs]
            for artist in try await query.response().items {
                let featured = artist.featuredPlaylists?.map(\.id.rawValue) ?? []
                let playlists = artist.playlists?.map(\.id.rawValue) ?? []
                page.artists.append(ArtistDetails(id: artist.id.rawValue, name: artist.name, genres: Set(artist.genreNames ?? []),
                                                  similar: artist.similarArtists?.map(\.id.rawValue) ?? [],
                                                  albums: artist.albums?.map(\.id.rawValue) ?? [], playlists: featured + playlists))
                page.songs += artist.topSongs?.compactMap { catalogTrack($0) } ?? []
            }
        case .seedAlbum(let id):
            var query = MusicCatalogResourceRequest<Album>(matching: \.id, equalTo: MusicItemID(id))
            query.properties = [.tracks, .appearsOn]
            for album in try await query.response().items {
                page.albumPlaylists[album.id.rawValue] = album.appearsOn?.map(\.id.rawValue)
                page.songs += catalogTracks(album.tracks)
            }
        case .albums(let ids):
            var query = MusicCatalogResourceRequest<Album>(matching: \.id, memberOf: ids.map { MusicItemID($0) })
            query.properties = [.tracks]
            for album in try await query.response().items { page.songs += catalogTracks(album.tracks) }
        case .playlists(let ids):
            var query = MusicCatalogResourceRequest<Playlist>(matching: \.id, memberOf: ids.map { MusicItemID($0) })
            query.properties = [.tracks]
            for list in try await query.response().items {
                page.songs += catalogTracks(list.tracks, playlist: list.id.rawValue)
            }
        case .library:
            // A bounded local sample. Absence is not evidence that a song is unfamiliar.
            var query = MusicLibraryRequest<Song>()
            query.limit = 500
            query.sort(by: \.lastPlayedDate, ascending: false)
            let local = Array(try await query.response().items)
            try Task.checkCancellation()
            let ids = await PlaylistSongs.identifiers(of: local)
            for (song, identifiers) in zip(local, ids) {
                if let id = PlaylistSongs.catalogID(among: identifiers) {
                    page.library.append(StationTrack(id: id, title: song.title, artist: song.artistName, genres: Set(song.genreNames)))
                }
            }
        }
        return page
    }

    private static func catalogTracks(_ tracks: MusicItemCollection<Track>?, playlist: String? = nil) -> [StationTrack] {
        tracks?.compactMap {
            guard case .song(let song) = $0, var track = catalogTrack(song) else { return nil }
            if let playlist { track.playlists.insert(playlist) }
            return track
        } ?? []
    }

    /// Skip songs Apple lists but no longer streams. The primary artist, when supplied, avoids
    /// treating different guest credits as different performers for spacing.
    private static func catalogTrack(_ song: Song) -> StationTrack? {
        guard song.playParameters != nil else { return nil }
        let artist = song.artists?.first
        return StationTrack(id: song.id.rawValue, title: song.title, artist: artist?.name ?? song.artistName,
                            artistID: artist?.id.rawValue, isrc: song.isrc, duration: song.duration, genres: Set(song.genreNames))
    }
}
