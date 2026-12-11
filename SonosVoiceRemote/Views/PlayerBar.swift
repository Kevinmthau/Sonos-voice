import SwiftUI

/// What the chosen rooms are playing, with the controls to pause it or skip a song.
struct PlayerBar: View {
    @Environment(Remote.self) private var remote

    var body: some View {
        let playing = remote.nowPlaying.flatMap { $0.isEmpty ? nil : $0 }
        HStack(spacing: 12) {
            ArtworkTile(address: playing?.artwork, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(playing?.title ?? "Nothing playing").font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(detail(playing?.artist ?? "")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button { remote.togglePlayback() } label: {
                Image(systemName: playing?.isPlaying == true ? "pause.fill" : "play.fill").frame(width: 40, height: 40)
            }
            .accessibilityLabel(playing?.isPlaying == true ? "Pause" : "Play")
            Button { remote.send(.next) } label: {
                Image(systemName: "forward.fill").frame(width: 40, height: 40)
            }
            .accessibilityLabel("Next")
        }
        .font(.title3)
        .buttonStyle(.plain)
        .disabled(playing == nil)
        .padding(.leading, 10).padding(.trailing, 6).padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.separator.opacity(0.4)))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .padding(.horizontal, 12).padding(.bottom, 6)
    }

    private func detail(_ artist: String) -> String {
        let rooms = remote.selectedRooms.map(\.name)
        let place = rooms.count > 2 ? "\(rooms[0]) + \(rooms.count - 1) rooms" : rooms.joined(separator: " + ")
        return artist.isEmpty ? place : "\(artist) · \(place)"
    }
}
