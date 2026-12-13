# Sonos Remote

A one-screen iPhone remote for Sonos. Choose the rooms to play in, keep room presets, and keep a list of Apple Music playlists and stations that start with one tap. Make a station from any song, as Create Station does in Apple Music.

The app talks to the speakers directly over Wi-Fi. The speakers stream the music themselves, using the Apple Music account linked in the Sonos app, so playback continues after the app closes.

## Use it

1. Connect the iPhone to the speakers' Wi-Fi and allow Local Network access.
2. Under **Rooms**, check the rooms to play in. Checked rooms play together. Checking a room adds it to what is playing, and unchecking a room stops the music there.
3. Tap **Save as Preset** to keep the checked rooms under a name, with or without their volumes. Tap a preset to choose its rooms again. Touch and hold a preset to rename or delete it.
4. Under **Music**, tap **Add from Apple Music** and allow access. Tap your playlists, recently played items or search results to save them.
5. Tap a saved playlist or station to play it in the checked rooms. Swipe a playlist right, or touch and hold it, to shuffle it. Swipe left to remove an item, and tap **Edit** to reorder the list.

A playlist replaces the queue of the checked rooms. A station leaves the queue as it was.

### Stations from songs

In **Add from Apple Music**, recently played songs and song search results open a menu when tapped. **Create Station** plays the station Apple Music makes from that song in the checked rooms. **Save Station to Music** keeps it in the Music list without playing it. Tap the song in the bar at the bottom to make a station from what is playing, and tap **+** there to save a station made from a song while it plays.

The station is the song's own station, such as “Blue In Green Station”, not the artist's station. Apple Music names it `ra.` followed by the song's catalog ID, and the app plays nothing when Apple Music offers a different station. Sonos streams the station itself, as it does any Apple Music station. The app can make a station from what is playing when the song is from Apple Music; for a song from your library, this iPhone must use the same Apple Account as Sonos.

If the app finds no speakers, enter the IP address of one speaker when asked. The Sonos app lists it under Settings → System → About My System.

## How playback works

The app asks Sonos to open a playlist by its Apple Music ID. Sonos refuses some personal playlists. The app then reads the playlist's songs from Apple Music and adds them to the speaker itself. Playback starts after the first few songs, so keep the app open until the rest are added. Songs that have left Apple Music are left out, and the app names them.

Apple Music browsing and search use MusicKit. Enable the MusicKit App Service on the App ID `com.kevinthau.SonosVoiceRemote`. [Apple developer token setup](https://developer.apple.com/documentation/musickit/using-automatic-token-generation-for-apple-music-api)

## Code

| Path | Contents |
| --- | --- |
| `Packages/SonosLAN` | Finds speakers, groups rooms, sets volume, and plays Apple Music playlists and stations over the speakers' local UPnP interface |
| `SonosVoiceRemote/Model` | `Remote`, the state behind the screen: rooms, presets, saved music and what is playing |
| `SonosVoiceRemote/AppleMusic` | Browsing and search with MusicKit, and reading a playlist's songs |
| `SonosVoiceRemote/Views` | The screen and the Add Music sheet |

Xcode builds every file in `SonosVoiceRemote` and `SonosVoiceRemoteTests` automatically, so new files need no project changes.

## Verify

```sh
swift test --package-path Packages/SonosLAN
xcodebuild test -project SonosVoiceRemote.xcodeproj -scheme SonosVoiceRemote -destination 'platform=iOS Simulator,name=iPhone 17,OS=latest'
```

Both suites run against simulated speakers. To see the screen with sample rooms and no network, launch a debug build with the argument `-sample`.

`sonos-probe` checks the speaker package against real speakers from a Mac on the same network. `rooms`, `status` and `favorites` only read. `group`, `playlist`, `station` and `pause` change what the rooms do. `station-trial` plays a station in a room that is not playing with the room muted, reports what Sonos played, then pauses and puts back the room's source and mute setting.

```sh
swift run --package-path Packages/SonosLAN sonos-probe rooms
swift run --package-path Packages/SonosLAN sonos-probe playlist --room Office --id pl.0cb63941a27a478c9bfd0c0615e0ddbe
swift run --package-path Packages/SonosLAN sonos-probe station-trial --room Gallery --id ra.268443131
```

## TestFlight

Each push to `main` starts the **Internal TestFlight** Xcode Cloud workflow. It runs the tests, archives the app and distributes it to the **Team** group. [App Store Connect builds](https://appstoreconnect.apple.com/apps/6773029756/testflight/ios)
