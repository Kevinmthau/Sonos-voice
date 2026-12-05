import Foundation
import MusicKit
import Observation
import SonosLAN

@MainActor @Observable
final class AppleMusicLibrary {
    var authorization = MusicAuthorization.currentStatus
    var playlists: [Playlist] = []
    var recentlyAdded: [Song] = []
    var loading = false
    var error: String?
    private var loaded = false

    func connect() async {
        authorization = await MusicAuthorization.request()
        if authorization == .authorized { await load() }
    }

    func load(force: Bool = false) async {
        authorization = MusicAuthorization.currentStatus
        guard authorization == .authorized, !loading, !loaded || force else { return }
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
            let (all, added) = try await (lists, songs)
            playlists = all
            recentlyAdded = Array(added.items)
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

    static func dateOrder(_ mode: PlaylistOrder, for item: DirectoryItem) async throws -> NativePlaylistOrder {
        guard MusicAuthorization.currentStatus == .authorized, let id = item.applePlaylistID else {
            throw ProbeError("Connect Apple Music in Music to use added dates.")
        }
        let playlists = try await libraryPages(MusicLibraryRequest<Playlist>())
        let matched = playlists.filter { identifiers($0).contains(id) }
        guard matched.count == 1, let playlist = matched.first else { throw ProbeError("No unique personal playlist matches this Sonos favorite.") }
        let entries = try await entries(playlist, library: true)
        return .matchedEntries(identifiers: entries.map(identifiers), positions: try mode.indices(dates: entries.map(\.libraryAddedDate)))
    }

    static func identifiers(_ playlist: Playlist) -> Set<String> {
        var ids: Set<String> = [playlist.id.rawValue]
        if let url = playlist.url, url.host?.lowercased() == "music.apple.com", url.pathComponents.contains("playlist") {
            ids.insert(url.lastPathComponent)
        }
        return ids
    }

    static func identifiers(_ entry: Playlist.Entry) -> Set<String> {
        guard case .song(let song) = entry.item else { return [] }
        return identifiers(song)
    }

    static func identifiers(_ song: Song) -> Set<String> {
        var ids: Set<String> = [song.id.rawValue]
        if let url = song.url, url.host?.lowercased() == "music.apple.com" {
            if let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "i" })?.value {
                ids.insert(id)
            } else if url.pathComponents.contains("song") { ids.insert(url.lastPathComponent) }
        }
        return ids
    }
}
