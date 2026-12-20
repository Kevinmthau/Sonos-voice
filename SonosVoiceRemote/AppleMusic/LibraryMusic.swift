import Foundation
import MusicKit
import Observation

/// The albums or songs in the listener's library, read a page at a time, as there can be thousands.
@MainActor @Observable
final class LibraryMusic {
    enum Kind { case albums, songs }

    struct Page {
        private(set) var albums: [MusicChoice] = []
        private(set) var songs: [SongChoice] = []
        /// How many items Apple Music returned, also those Sonos cannot be asked for.
        private(set) var count = 0

        init() {}

        init(albums: [MusicChoice] = [], songs: [SongChoice] = [], count: Int) {
            self.count = count
            add(albums, songs)
        }

        mutating func append(_ next: Page) {
            count += next.count
            add(next.albums, next.songs)
        }

        /// The same album or song can be in the library twice.
        private mutating func add(_ albums: [MusicChoice], _ songs: [SongChoice]) {
            var seen = Set(self.albums.map(\.id) + self.songs.map(\.id))
            self.albums += albums.filter { seen.insert($0.id).inserted }
            self.songs += songs.filter { seen.insert($0.id).inserted }
        }
    }

    let kind: Kind
    /// What was read so far, and the text it matches.
    private(set) var items = Page()
    private(set) var term = ""
    private(set) var isComplete = false
    private(set) var problem: String?

    init(_ kind: Kind) { self.kind = kind }

    /// Starts over with the items that match `text`, or with all of them when it is empty.
    func load(matching text: String) async {
        let wanted = text.trimmingCharacters(in: .whitespaces)
        do {
            let page = try await Self.page(kind, matching: wanted)
            guard !Task.isCancelled else { return }
            items = page
            term = wanted
            isComplete = page.count < Self.pageSize
            problem = nil
        } catch {
            if !Task.isCancelled { problem = Self.unreadable }
        }
    }

    /// Reads the next page, if the first has been read.
    func loadMore() async {
        guard items.count > 0, !isComplete else { return }
        let term = term, start = items.count
        do {
            let page = try await Self.page(kind, matching: term, from: start)
            // The listener may have started another search meanwhile.
            guard !Task.isCancelled, term == self.term, start == items.count else { return }
            items.append(page)
            isComplete = page.count < Self.pageSize
        } catch {
            if !Task.isCancelled, term == self.term { problem = Self.unreadable }
        }
    }

    private static let unreadable = "Apple Music could not load your library. Check that you are signed in to Music, then try again."
    nonisolated static let pageSize = 100

    nonisolated static func page(_ kind: Kind, matching term: String, from start: Int = 0, limit: Int = pageSize) async throws -> Page {
        switch kind {
        case .albums:
            var request = MusicLibraryRequest<Album>()
            request.limit = limit
            request.offset = start
            request.sort(by: \.title, ascending: true)
            if !term.isEmpty { request.filter(text: term) }
            let found = try await request.response().items
            return Page(albums: found.compactMap { MusicChoice($0, inLibrary: true) }, count: found.count)
        case .songs:
            var request = MusicLibraryRequest<Song>()
            request.limit = limit
            request.offset = start
            request.sort(by: \.title, ascending: true)
            if !term.isEmpty { request.filter(text: term) }
            let found = Array(try await request.response().items)
            let identifiers = await PlaylistSongs.identifiers(of: found)
            return Page(songs: zip(found, identifiers).compactMap { SongChoice($0, identifiers: $1) }, count: found.count)
        }
    }
}
