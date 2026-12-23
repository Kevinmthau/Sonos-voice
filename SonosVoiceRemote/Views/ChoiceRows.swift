import MusicKit
import SwiftUI

/// Rows of playlists, stations and albums found in Apple Music. Tapping one saves it, and tapping it again removes it.
struct ChoiceRows: View {
    @Environment(Remote.self) private var remote
    let choices: [MusicChoice]

    var body: some View {
        ForEach(choices) { choice in
            let saved = remote.isSaved(choice.item)
            Button { remote.toggleSaved(choice.item) } label: {
                ChoiceLabel(item: choice.item, artwork: choice.artwork, isSaved: saved)
            }
            .buttonStyle(.plain)
            .accessibilityValue(saved ? "Saved" : "Not saved")
        }
    }
}

/// Rows of songs found in Apple Music. A song opens a menu: save it, or play or save the station Apple Music makes from it.
struct SongRows: View {
    @Environment(Remote.self) private var remote
    let songs: [SongChoice]
    let createCustomStation: (SongChoice) -> Void
    /// Closes the Add Music sheet, once a station starts.
    let close: () -> Void

    var body: some View {
        ForEach(songs) { song in
            let saved = remote.isSaved(song.item)
            let stationSaved = song.catalogID.map(remote.isStationSaved) ?? false
            Menu {
                Button(saved ? "Remove Song from Music" : "Save Song to Music", systemImage: saved ? "minus.circle" : "plus.circle") {
                    remote.toggleSaved(song.item)
                }
                if let id = song.catalogID {
                    Section {
                        Button("Create Station", systemImage: "dot.radiowaves.left.and.right") {
                            remote.playStation(ofSong: id, title: song.item.title, artist: song.artist)
                            if !remote.selection.isEmpty { close() }
                        }
                        Button(stationSaved ? "Remove Station from Music" : "Save Station to Music", systemImage: stationSaved ? "minus.circle" : "plus.circle") {
                            Task { await remote.toggleStation(ofSong: id) }
                        }
                    }
                }
                Button("Create Custom Station", systemImage: "waveform") { createCustomStation(song) }
            } label: {
                ChoiceLabel(item: song.item, artwork: song.artwork, isSaved: saved || stationSaved)
            }
            .buttonStyle(.plain)
            .accessibilityValue(saved ? "Saved" : stationSaved ? "Station saved" : "Not saved")
            .accessibilityHint("Shows ways to add the song")
        }
    }
}

private struct ChoiceLabel: View {
    let item: SavedItem
    let artwork: Artwork?
    let isSaved: Bool

    var body: some View {
        HStack(spacing: 12) {
            if let artwork {
                ArtworkImage(artwork, width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 7))
            } else {
                ArtworkTile(kind: item.kind, address: nil, size: 44)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).lineLimit(1)
                Text(item.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Image(systemName: isSaved ? "checkmark.circle.fill" : "plus.circle")
                .font(.title3)
                .foregroundStyle(isSaved ? AnyShapeStyle(.green) : AnyShapeStyle(.tint))
        }
        .contentShape(Rectangle())
    }
}
