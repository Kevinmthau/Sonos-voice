import SwiftUI

/// What the listener played last. Tapping an item plays it again in the chosen rooms.
struct MusicSection: View {
    @Environment(Remote.self) private var remote
    @Binding var editor: CustomStation?

    var body: some View {
        Section {
            if remote.recentPlays.isEmpty {
                Text("Search Apple Music to play something. The last \(Remote.recentLimit) things you play stay here.")
                    .foregroundStyle(.secondary)
            }
            ForEach(remote.recentPlays) { play in
                switch play {
                case .music(let item):
                    MusicRow(item: item) { ArtworkTile(kind: item.kind, address: item.artwork, size: rowArtworkSize) }
                case .station(let station):
                    CustomStationRow(station: station, editor: $editor)
                }
            }
        } header: {
            Text("Recently Played")
        }
    }
}
