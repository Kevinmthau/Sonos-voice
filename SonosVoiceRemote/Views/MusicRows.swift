import MusicKit
import SonosLAN
import SwiftUI

/// A playlist, album, song or station. Tapping it plays it, and the menu of a playlist or album plays it in another order.
struct MusicRow<Tile: View>: View {
    @Environment(Remote.self) private var remote
    let item: SavedItem
    /// Called once the item is starting.
    var onPlay: () -> Void = {}
    @ViewBuilder let artwork: () -> Tile

    var body: some View {
        HStack(spacing: 8) {
            Button { play() } label: { MusicRowLabel(id: item.id, title: item.title, subtitle: item.subtitle, artwork: artwork) }
                .buttonStyle(.plain)
            if item.isCollection {
                RowMenu(label: "Play Order") { orders }
            }
        }
        .contextMenu {
            Button("Play", systemImage: "play") { play() }
            if item.isCollection { orders }
        }
    }

    @ViewBuilder private var orders: some View {
        Button("Play in Reverse", systemImage: "arrow.up") { play(.reversed) }
        Button("Shuffle", systemImage: "shuffle") { play(.shuffled) }
    }

    private func play(_ order: PlaylistOrder = .original) {
        remote.play(item, order: order)
        // Without a room nothing plays, and the listener is told so.
        if !remote.selection.isEmpty { onPlay() }
    }
}

/// A song found in Apple Music. Tapping it plays it, and its menu makes a station from it.
struct SongRow: View {
    @Environment(Remote.self) private var remote
    let song: SongChoice
    @Binding var editor: CustomStation?
    let onPlay: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            MusicRow(item: song.item, onPlay: onPlay) { FoundArtwork(kind: .song, artwork: song.artwork) }
            RowMenu(label: "Stations from \(song.item.title)") {
                Button("Create Station", systemImage: "dot.radiowaves.left.and.right") {
                    remote.playStation(ofSong: song.catalogID, title: song.item.title, artist: song.artist)
                    if !remote.selection.isEmpty { onPlay() }
                }
                Button("Create Custom Station", systemImage: "waveform") { editor = remote.customStation(of: song) }
            }
        }
    }
}

/// An artist found in Apple Music, to make a station from.
struct ArtistRow: View {
    @Environment(Remote.self) private var remote
    let catalogID: String
    let name: String
    let artwork: Artwork?
    @Binding var editor: CustomStation?
    let onPlay: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            picture.frame(width: size, height: size).clipShape(Circle()).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(name).font(.headline).lineLimit(1)
                Button { playStation() } label: {
                    // A label in a list keeps its icon as far from its title as a row does.
                    HStack(spacing: 6) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                        Text("Create Station")
                    }
                    .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                .accessibilityLabel("Create Station from \(name)")
            }
            Spacer(minLength: 0)
            RowMenu(label: "Stations from \(name)") {
                Button("Create Station", systemImage: "dot.radiowaves.left.and.right") { playStation() }
                Button("Create Custom Station", systemImage: "waveform") {
                    editor = remote.customStation(ofArtist: catalogID, name: name)
                }
            }
        }
    }

    private let size: CGFloat = 60

    @ViewBuilder private var picture: some View {
        if let artwork {
            ArtworkImage(artwork, width: size, height: size)
        } else {
            Image(systemName: "music.mic")
                .font(.title2.weight(.medium)).foregroundStyle(.white)
                .frame(width: size, height: size).background(.gray.gradient)
        }
    }

    private func playStation() {
        remote.playStation(ofArtist: catalogID, name: name)
        // Without a room nothing plays, and the listener is told so.
        if !remote.selection.isEmpty { onPlay() }
    }
}

/// A custom station. Tapping it plays a fresh mix.
struct CustomStationRow: View {
    @Environment(Remote.self) private var remote
    let station: CustomStation
    @Binding var editor: CustomStation?
    var onPlay: () -> Void = {}

    var body: some View {
        HStack(spacing: 8) {
            Button {
                remote.playCustomStation(station)
                if !remote.selection.isEmpty { onPlay() }
            } label: {
                MusicRowLabel(id: station.id.uuidString, title: station.name, subtitle: "Custom Station") {
                    Image(systemName: "waveform")
                        .font(.title2.weight(.medium)).foregroundStyle(.white)
                        .frame(width: rowArtworkSize, height: rowArtworkSize)
                        .background(.teal.gradient, in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityHidden(true)
                }
            }
            .buttonStyle(.plain)
            RowMenu(label: "Manage \(station.name)") { actions }
        }
        .contextMenu { actions }
        .swipeActions {
            Button("Delete", systemImage: "trash", role: .destructive) { remote.deleteCustomStation(station) }
        }
    }

    @ViewBuilder private var actions: some View {
        Button("Edit Station", systemImage: "pencil") { editor = station }
        Button("Delete Station", systemImage: "trash", role: .destructive) { remote.deleteCustomStation(station) }
    }
}

/// The artwork and names of a row, and how far it is while it starts.
struct MusicRowLabel<Tile: View>: View {
    @Environment(Remote.self) private var remote
    let id: String
    let title: String
    let subtitle: String
    @ViewBuilder let artwork: () -> Tile

    var body: some View {
        let starting = remote.starting == id
        let progress = remote.loading ?? remote.customProgress
        HStack(spacing: 12) {
            artwork()
            VStack(alignment: .leading, spacing: 2) {
                Text(title).lineLimit(1)
                Text(starting ? progress ?? "Starting…" : subtitle)
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            // A long playlist is still being added for minutes after its music has started.
            if starting, progress == nil { ProgressView() }
        }
        .contentShape(Rectangle())
    }
}

/// The width and height of the artwork of a row.
let rowArtworkSize: CGFloat = 48

/// The ⋯ at the end of a row.
private struct RowMenu<Content: View>: View {
    let label: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        Menu(content: content) {
            Image(systemName: "ellipsis").foregroundStyle(Color.secondary).frame(width: 32, height: 48).contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }
}

/// The artwork MusicKit can draw for something found in Apple Music, or a plain tile.
struct FoundArtwork: View {
    let kind: SavedItem.Kind
    let artwork: Artwork?

    var body: some View {
        if let artwork {
            ArtworkImage(artwork, width: rowArtworkSize, height: rowArtworkSize).clipShape(RoundedRectangle(cornerRadius: 8))
        } else {
            ArtworkTile(kind: kind, address: nil, size: rowArtworkSize)
        }
    }
}

/// Square artwork, or a plain tile that tells an album and a station from other music when there is none.
struct ArtworkTile: View {
    var kind: SavedItem.Kind?
    let address: URL?
    let size: CGFloat

    private var symbol: String {
        switch kind {
        case .station: "dot.radiowaves.left.and.right"
        case .album: "square.stack"
        case .playlist, .song, nil: "music.note"
        }
    }

    var body: some View {
        AsyncImage(url: address) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            ZStack {
                Rectangle().fill(kind == .station ? AnyShapeStyle(.orange.gradient) : AnyShapeStyle(.gray.gradient))
                Image(systemName: symbol)
                    .font(.system(size: size * 0.4, weight: .medium))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.17))
        .accessibilityHidden(true)
    }
}

/// Says why music could not be found.
struct ProblemLabel: View {
    private let problem: String
    init(_ problem: String) { self.problem = problem }

    var body: some View {
        Label(problem, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.secondary)
    }
}
