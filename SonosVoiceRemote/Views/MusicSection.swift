import SwiftUI

/// The saved playlists, albums, songs and stations. Tapping one plays it in the chosen rooms. The menu of a playlist or album
/// plays it in another order.
struct MusicSection: View {
    @Environment(Remote.self) private var remote
    @Environment(\.editMode) private var editMode
    @Binding var addingMusic: Bool
    @Binding var editor: CustomStation?

    var body: some View {
        Section {
            ForEach(remote.saved) { item in
                HStack(spacing: 8) {
                    Button { remote.play(item) } label: {
                        row(id: item.id, title: item.title, subtitle: item.subtitle) {
                            ArtworkTile(kind: item.kind, address: item.artwork, size: 48)
                        }
                    }.buttonStyle(.plain)
                    if item.isCollection, editMode?.wrappedValue.isEditing != true {
                        Menu { playButtons(item) } label: {
                            Image(systemName: "ellipsis").foregroundStyle(Color.secondary).frame(width: 32, height: 48).contentShape(Rectangle())
                        }
                        .accessibilityLabel("Play Order")
                    }
                }
                .swipeActions(edge: .leading) {
                    if item.isCollection {
                        Button("Shuffle", systemImage: "shuffle") { remote.play(item, order: .shuffled) }.tint(.indigo)
                        Button("Reverse", systemImage: "arrow.up") { remote.play(item, order: .reversed) }.tint(.teal)
                    }
                }
                .contextMenu {
                    playButtons(item)
                    Button("Remove", systemImage: "trash", role: .destructive) { remote.toggleSaved(item) }
                }
            }
            .onDelete { remote.removeSaved(at: $0) }
            .onMove { remote.moveSaved(from: $0, to: $1) }
            ForEach(remote.customStations) { station in
                HStack(spacing: 8) {
                    Button { remote.playCustomStation(station) } label: {
                        row(id: station.id.uuidString, title: station.name, subtitle: "Custom Station") {
                            Image(systemName: "waveform")
                                .font(.title2.weight(.medium)).foregroundStyle(.white)
                                .frame(width: 48, height: 48)
                                .background(.teal.gradient, in: RoundedRectangle(cornerRadius: 8))
                                .accessibilityHidden(true)
                        }
                    }.buttonStyle(.plain)
                    Menu { stationActions(station) } label: {
                        Image(systemName: "ellipsis").foregroundStyle(Color.secondary).frame(width: 32, height: 48).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Manage \(station.name)")
                }
                .contextMenu { stationActions(station) }
                .swipeActions {
                    Button("Delete", systemImage: "trash", role: .destructive) { remote.deleteCustomStation(station) }
                }
            }
            Button { addingMusic = true } label: {
                Label("Add from Apple Music", systemImage: "plus")
            }
        } header: {
            HStack {
                Text("Music")
                Spacer()
                if remote.saved.count > 1 { EditButton().font(.subheadline).textCase(nil) }
            }
        } footer: {
            if remote.saved.isEmpty && remote.customStations.isEmpty {
                Text("Save playlists, albums, songs and stations here, then tap one to play it in the rooms you chose.")
            }
        }
    }

    @ViewBuilder private func stationActions(_ station: CustomStation) -> some View {
        Button("Edit Station", systemImage: "pencil") { editor = station }
        Button("Delete Station", systemImage: "trash", role: .destructive) { remote.deleteCustomStation(station) }
    }

    private func row(id: String, title: String, subtitle: String, @ViewBuilder artwork: () -> some View) -> some View {
        let starting = remote.starting == id
        let progress = remote.loading ?? remote.customProgress
        return HStack(spacing: 12) {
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

    @ViewBuilder private func playButtons(_ item: SavedItem) -> some View {
        Button("Play", systemImage: "play") { remote.play(item) }
        if item.isCollection {
            Button("Play in Reverse", systemImage: "arrow.up") { remote.play(item, order: .reversed) }
            Button("Shuffle", systemImage: "shuffle") { remote.play(item, order: .shuffled) }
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
