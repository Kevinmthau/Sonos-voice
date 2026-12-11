import SwiftUI

/// The saved playlists and stations. Tapping one plays it in the chosen rooms.
struct MusicSection: View {
    @Environment(Remote.self) private var remote
    @Binding var addingMusic: Bool

    var body: some View {
        Section {
            ForEach(remote.saved) { item in
                Button { remote.play(item) } label: {
                    HStack(spacing: 12) {
                        ArtworkTile(kind: item.kind, address: item.artwork, size: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).lineLimit(1)
                            Text(remote.starting == item.id ? remote.loading ?? "Starting…" : item.subtitle)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if remote.starting == item.id { ProgressView() }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .swipeActions(edge: .leading) {
                    if item.kind == .playlist {
                        Button("Shuffle", systemImage: "shuffle") { remote.play(item, shuffle: true) }.tint(.indigo)
                    }
                }
                .contextMenu {
                    Button("Play", systemImage: "play") { remote.play(item) }
                    if item.kind == .playlist {
                        Button("Shuffle", systemImage: "shuffle") { remote.play(item, shuffle: true) }
                    }
                    Button("Remove", systemImage: "trash", role: .destructive) { remote.toggleSaved(item) }
                }
            }
            .onDelete { remote.removeSaved(at: $0) }
            .onMove { remote.moveSaved(from: $0, to: $1) }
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
            if remote.saved.isEmpty {
                Text("Save playlists and stations here, then tap one to play it in the rooms you chose.")
            }
        }
    }
}

/// Square artwork, or a plain tile that tells a playlist from a station when there is none.
struct ArtworkTile: View {
    var kind: SavedItem.Kind?
    let address: URL?
    let size: CGFloat

    var body: some View {
        AsyncImage(url: address) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            ZStack {
                Rectangle().fill(kind == .station ? AnyShapeStyle(.orange.gradient) : AnyShapeStyle(.gray.gradient))
                Image(systemName: kind == .station ? "dot.radiowaves.left.and.right" : "music.note")
                    .font(.system(size: size * 0.4, weight: .medium))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.17))
        .accessibilityHidden(true)
    }
}
