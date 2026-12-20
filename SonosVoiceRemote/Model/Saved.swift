import Foundation

/// A named set of rooms to play in, with the volume of each room when the listener chose to keep them.
struct Preset: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    /// Sonos room IDs.
    var rooms: [String]
    var volumes: [String: Int]?
}

/// An entry of a stored list, which is passed over when this version of the app cannot read it, so it costs no other.
struct Readable<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) { value = try? Value(from: decoder) }
}

/// An Apple Music playlist, album, song or station kept on the home screen.
struct SavedItem: Codable, Identifiable, Hashable {
    enum Kind: String, Codable { case playlist, station, album, song }

    /// The Apple Music ID to ask Sonos for first.
    let id: String
    let kind: Kind
    /// Every ID the item is known by. A playlist in a personal library can have a library ID and a shared ID, and an album
    /// or song there a library ID and a catalog ID.
    let appleIDs: [String]
    let title: String
    let subtitle: String
    let artwork: URL?

    /// Whether it is a list of songs, which can also play in another order.
    var isCollection: Bool { kind == .playlist || kind == .album }

    /// Whether both are the same music, though they may have been found in different places.
    func isSame(as other: SavedItem) -> Bool { kind == other.kind && !Set(appleIDs).isDisjoint(with: other.appleIDs) }
}
