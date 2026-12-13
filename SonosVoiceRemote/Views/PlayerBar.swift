import SonosLAN
import SwiftUI

/// What the chosen rooms are playing, with the controls to pause it or skip a song.
/// Tapping an Apple Music song offers Create Station. A station made from a song can be saved from here while it plays.
struct PlayerBar: View {
    @Environment(Remote.self) private var remote

    var body: some View {
        let playing = remote.nowPlaying.flatMap { $0.isEmpty ? nil : $0 }
        HStack(spacing: 12) {
            if remote.canMakeStationOfCurrentSong {
                Menu {
                    Button("Create Station", systemImage: "dot.radiowaves.left.and.right") { remote.playStationOfCurrentSong() }
                } label: {
                    song(playing)
                }
                .accessibilityHint("Shows Create Station")
            } else {
                song(playing)
            }
            if remote.stationToSave != nil {
                Button { if let station = remote.stationToSave { remote.toggleSaved(station) } } label: {
                    Image(systemName: "plus.circle").frame(width: 40, height: 40)
                }
                .accessibilityLabel("Save Station to Music")
            }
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

    private func song(_ playing: NowPlaying?) -> some View {
        HStack(spacing: 12) {
            ArtworkTile(address: playing?.artwork, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(playing?.title ?? "Nothing playing").font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(detail(playing?.artist ?? "")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private func detail(_ artist: String) -> String {
        if let song = remote.creatingStation { return "Starting “\(song)” station…" }
        let rooms = remote.selectedRooms.map(\.name)
        let place = rooms.count > 2 ? "\(rooms[0]) + \(rooms.count - 1) rooms" : rooms.joined(separator: " + ")
        return artist.isEmpty ? place : "\(artist) · \(place)"
    }
}
