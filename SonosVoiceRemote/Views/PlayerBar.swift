import SonosLAN
import SwiftUI

/// What the chosen rooms are playing, with the controls to pause it or skip a song.
/// Tapping an Apple Music song offers Create Station. A station made from a song can be saved from here while it plays.
struct PlayerBar: View {
    @Environment(Remote.self) private var remote
    @Binding var editor: CustomStation?
    @State private var selectedSong: NowPlaying?

    var body: some View {
        let playing = remote.nowPlaying.flatMap { $0.isEmpty && $0.appleSong == nil ? nil : $0 }
        VStack(spacing: 4) {
            stationControls
            transport(playing)
                .font(.title3)
                .buttonStyle(.plain)
                .disabled(playing == nil)
        }
        .padding(.leading, 10).padding(.trailing, 6).padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.separator.opacity(0.4)))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .padding(.horizontal, 12).padding(.bottom, 6)
        .task(id: selectedSong) {
            guard let selectedSong else { return }
            defer { self.selectedSong = nil }
            guard selectedSong.track == remote.nowPlaying?.track else { return }
            let draft = await remote.customStationOfCurrentSong()
            if !Task.isCancelled, editor == nil { editor = draft }
        }
    }

    @ViewBuilder private var stationControls: some View {
        if remote.customProgress != nil || remote.feedbackAvailable || remote.canUndoFeedback || remote.endedStation != nil {
            HStack(spacing: 4) {
                VStack(alignment: .leading, spacing: 2) {
                    if let progress = remote.customProgress {
                        Text(progress).monospacedDigit()
                    } else if let name = remote.endedStation?.name ?? remote.activeStationName {
                        Label(name, systemImage: "waveform").lineLimit(1)
                    }
                    if remote.canUndoFeedback {
                        Button(remote.undoFeedbackTitle ?? "Undo Rating", systemImage: "arrow.uturn.backward") { remote.undoFeedback() }
                            .lineLimit(1)
                    }
                }
                .font(.subheadline)
                Spacer(minLength: 0)
                if remote.endedStation != nil {
                    Button("Continue", systemImage: "play.fill") { remote.continueCustomStation() }
                        .buttonStyle(.bordered).disabled(remote.starting != nil)
                } else if remote.feedbackAvailable {
                    thumb(.up)
                    thumb(.down)
                }
            }
            Divider()
        }
    }

    private func thumb(_ feedback: StationFeedback) -> some View {
        let selected = remote.currentFeedback == feedback
        let symbol = feedback == .up ? "hand.thumbsup" : "hand.thumbsdown"
        let displayed = remote.nowPlaying
        return Button { remote.giveFeedback(feedback, for: displayed) } label: {
            Image(systemName: symbol + (selected ? ".fill" : ""))
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel(feedback == .up ? "Thumbs Up" : "Thumbs Down")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(selected ? "Remove this rating" : feedback == .up ? "Favor related songs on this station" : "Skip and exclude this recording from this station")
    }

    private func transport(_ playing: NowPlaying?) -> some View {
        HStack(spacing: 12) {
            if remote.canMakeStationOfCurrentSong {
                Menu {
                    Button("Create Station", systemImage: "dot.radiowaves.left.and.right") { remote.playStationOfCurrentSong() }
                    Button("Create Custom Station", systemImage: "waveform") { selectedSong = playing }
                } label: {
                    song(playing)
                }
                .accessibilityHint("Shows station options")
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
    }

    private func song(_ playing: NowPlaying?) -> some View {
        HStack(spacing: 12) {
            ArtworkTile(address: playing?.artwork, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(playing.map { $0.isEmpty ? "Apple Music Song" : $0.title } ?? "Nothing playing")
                    .font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(detail(playing?.artist ?? "")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private func detail(_ artist: String) -> String {
        if selectedSong != nil { return "Finding song in Apple Music…" }
        if let song = remote.creatingStation { return "Starting “\(song)” station…" }
        let rooms = remote.selectedRooms.map(\.name)
        let place = rooms.count > 2 ? "\(rooms[0]) + \(rooms.count - 1) rooms" : rooms.joined(separator: " + ")
        return artist.isEmpty ? place : "\(artist) · \(place)"
    }
}
