import Foundation

struct StationSeed: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case song, artist }
    let kind: Kind
    let catalogID: String
    let title: String
    var artist = ""
    var id: String { kind.rawValue + ":" + catalogID }
}

enum StationVariety: String, Codable, CaseIterable, Sendable { case narrow, balanced, adventurous }
enum StationFeedback: String, Codable, Sendable { case up, down }

struct CustomStation: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var seeds: [StationSeed]
    var variety: StationVariety = .balanced
    var discovery = 0.5
    var repeatDays = 30
    var artistMinutes = 120
}

/// A catalog song, or the musical context of a seed artist (empty song ID).
/// A library match is evidence of familiarity. An incomplete library search leaves it unknown.
struct StationTrack: Codable, Hashable, Sendable {
    var id: String
    var title: String
    var artist: String
    var artistID: String?
    var isrc: String?
    var duration: TimeInterval?
    var genres: Set<String> = []
    var playlists: Set<String> = []
    var inLibrary: Bool?

    var length: TimeInterval { duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 240 }

    /// Keep performance and movement names, punctuation and featured artists intact.
    static func normalized(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    var artistKey: String { Self.normalized(artist) }
    var artistCode: String? { artistID.flatMap { $0.isEmpty ? nil : $0 } }
    var recordingCode: String? {
        guard let isrc else { return nil }
        let code = isrc.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        return code.isEmpty ? nil : code
    }

    func sameArtist(as other: Self) -> Bool {
        if let a = artistCode, let b = other.artistCode { return a == b }
        return !artistKey.isEmpty && artistKey == other.artistKey
    }

    func sameRecording(as other: Self) -> Bool {
        if !id.isEmpty && id == other.id { return true }
        if let a = recordingCode, let b = other.recordingCode { return a == b }
        return (id.isEmpty || other.id.isEmpty) && sameArtist(as: other)
            && !Self.normalized(title).isEmpty && Self.normalized(title) == Self.normalized(other.title)
    }
}

struct StationRating: Codable, Equatable, Sendable {
    let track: StationTrack
    let feedback: StationFeedback
}

struct StationPool: Sendable {
    var seeds: [StationTrack]
    var candidates: [StationTrack]
    /// Directed Apple Music similar-artist relationships, by catalog artist ID.
    var similar: [String: Set<String>] = [:]
}

protocol StationCatalogReading: Sendable {
    /// Successive, cumulative expansions within the chosen variety. Nil at the end.
    func next() async throws -> StationPool?
}
