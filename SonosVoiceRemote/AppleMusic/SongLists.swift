import Foundation
import SonosLAN

/// The songs of the saved playlists, kept on this iPhone.
///
/// A long playlist is added to the speaker song by song, so it cannot start before its songs are known, and reading
/// thousands of them from Apple Music takes a while. They are read ahead instead, when the app opens and when a
/// playlist is saved, and the last list read is kept for when a new one is slow to come.
actor SongLists {
    typealias Reader = @Sendable (SavedItem) async throws -> [ApplePlaylistTrack]

    private struct List: Codable {
        /// Empty when only the length is known, from Sonos having added the playlist.
        var songs: [ApplePlaylistTrack]
        var length: Int
        var read: Date

        func isOlder(than seconds: TimeInterval) -> Bool { !(0..<seconds).contains(Date().timeIntervalSince(read)) }
    }

    private let file: URL
    private let patience: Duration
    private lazy var lists: [SavedItem.ID: List] =
        (try? JSONDecoder().decode([SavedItem.ID: List].self, from: Data(contentsOf: file))) ?? [:]
    private var readings: [SavedItem.ID: Task<[ApplePlaylistTrack], Error>] = [:]

    /// `patience` is how long a start waits for a new list when an earlier one is kept.
    init(file: URL = .cachesDirectory.appending(path: "PlaylistSongs.json"), patience: Duration = .seconds(3)) {
        self.file = file
        self.patience = patience
    }

    /// How many songs a playlist had when it was last read or played. Nil if it never was.
    func length(of playlist: SavedItem) -> Int? { lists[playlist.id]?.length }

    /// Custom stations can use a saved playlist without waiting for a long playlist to download.
    func cached(of playlist: SavedItem) -> [ApplePlaylistTrack] { lists[playlist.id]?.songs ?? [] }

    /// Notes how many songs a playlist turned out to have when it was played.
    func note(_ length: Int, of playlist: SavedItem) {
        guard lists[playlist.id]?.length != length else { return }
        lists[playlist.id, default: List(songs: [], length: length, read: Date())].length = length
        store()
    }

    /// The songs to play a playlist from. A list read within the last minute will do. An older one may lack the songs
    /// added last, which a reversed playlist starts with, so it is used only when a new one is slow to come.
    func songs(of playlist: SavedItem, read: @escaping Reader) async throws -> [ApplePlaylistTrack] {
        let kept = lists[playlist.id].flatMap { $0.songs.isEmpty ? nil : $0 }
        if let kept, !kept.isOlder(than: 60) { return kept.songs }
        let reading = reading(playlist, read)
        guard let kept else { return try await reading.value }
        return (try? await reading.result(within: patience)?.get()) ?? kept.songs
    }

    /// Reads ahead the songs of long playlists, and of any not read before, and forgets those of other playlists.
    /// Sonos adds a short playlist by itself, so it is enough to look at its length once a day. The longest are read
    /// first, as they take the longest and need it most.
    func refresh(_ playlists: [SavedItem], read: @escaping Reader) async {
        let saved = Set(playlists.map(\.id))
        if !saved.isSuperset(of: lists.keys) {
            lists = lists.filter { saved.contains($0.key) }
            store()
        }
        func length(_ playlist: SavedItem) -> Int { lists[playlist.id]?.length ?? .max }
        let due = playlists.filter { playlist in
            lists[playlist.id]?.isOlder(than: length(playlist) > Speaker.wholePlaylistLimit ? 60 : 86_400) ?? true
        }
        for playlist in due.sorted(by: { length($0) > length($1) }) {
            _ = try? await reading(playlist, read).value
        }
    }

    /// Reads a playlist's songs, or joins the reading under way. A start that is cancelled leaves it running, since
    /// the list is of use to the next one.
    private func reading(_ playlist: SavedItem, _ read: @escaping Reader) -> Task<[ApplePlaylistTrack], Error> {
        if let running = readings[playlist.id] { return running }
        let reading = Task {
            defer { readings[playlist.id] = nil }
            let songs = try await read(playlist)
            lists[playlist.id] = List(songs: songs, length: songs.count, read: Date())
            store()
            return songs
        }
        readings[playlist.id] = reading
        return reading
    }

    private func store() { try? JSONEncoder().encode(lists).write(to: file, options: .atomic) }
}
