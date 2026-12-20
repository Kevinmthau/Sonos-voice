# Sonos Remote

A one-screen iPhone remote for Sonos. Choose the rooms to play in, keep room presets, and keep a list of Apple Music playlists, albums, songs and stations that start with one tap. Make a station from any song, as Create Station does in Apple Music.

The app talks to the speakers directly over Wi-Fi. The speakers stream the music themselves, using the Apple Music account linked in the Sonos app, so playback continues after the app closes.

## Use it

1. Connect the iPhone to the speakers' Wi-Fi and allow Local Network access.
2. Under **Rooms**, check the rooms to play in. Checked rooms play together. Checking a room adds it to what is playing, and unchecking a room stops the music there. **Clear** unchecks them all and stops their music.
3. Tap **Save as Preset** to keep the checked rooms under a name, with or without their volumes. Tap a preset to choose its rooms again. Touch and hold a preset to rename or delete it.
4. Under **Music**, tap **Add from Apple Music** and allow access. Tap a playlist, album or station to save it. Tap a song and choose **Save Song to Music**. The sheet lists your playlists and what you played recently, **Albums** and **Songs** open your whole library, and search covers your library and all of Apple Music.
5. Tap a saved item to play it in the checked rooms. Tap **⋯** next to a playlist or album to play it in reverse or shuffled; swiping it right offers the same. Swipe left to remove an item, and tap **Edit** to reorder the list.

A playlist, album or song replaces the queue of the checked rooms. A station leaves the queue as it was.

### Stations from songs

The menu a song opens in **Add from Apple Music** also makes stations. **Create Station** plays the station Apple Music makes from that song in the checked rooms. **Save Station to Music** keeps it in the Music list without playing it. Tap the song in the bar at the bottom to make a station from what is playing, and tap **+** there to save a station made from a song while it plays.

The station is the song's own station, such as “Blue In Green Station”, not the artist's station. Apple Music names it `ra.` followed by the song's catalog ID, and the app plays nothing when Apple Music offers a different station. Sonos streams the station itself, as it does any Apple Music station. The app can make a station from what is playing when the song is from Apple Music; for a song from your library, this iPhone must use the same Apple Account as Sonos.

### Finding the speakers

If the speakers do not answer, the app says why under **Rooms**. Tap **Try Again** to look for them at once. If the app cannot find them on the network, enter the IP address of one speaker there. The Sonos app lists it under Settings → System → About My System. The app uses the address once you tap **Try Again** or the Go key. If it stops working, the app searches the network for the same rooms.

The app controls one Sonos system. When two share the network, such as an S1 and an S2 system, it keeps to the one it has been controlling, or else takes the one with the most rooms.

If only another system answers, as when you have moved to another home, the app says so and keeps your rooms on the screen. What happens then depends on whether you have entered an address:

- **Without an address:** **Try Again** takes the other system. The app also takes it by itself once it has answered three times while yours did not.
- **With an address:** the app never takes another system by itself. **Try Again** takes one only if the address now leads to it. To take any other, clear the address first.

To choose the other system yourself, open **Use Another Sonos System** at the end of the rooms and enter the address of one of its speakers. It is there once the app has seen a second system. If the address does not work, the app says why and keeps the rooms it has. You can also correct or clear a stored address there; with no second system, the row is called **Speaker Address**.

## How playback works

The app asks Sonos to open a playlist of up to 200 songs by its Apple Music ID. Sonos adds it in one request and can shuffle it. It cannot play in reverse, so the app starts the last song and moves the others into reverse order behind it.

A speaker answers nothing while it adds a playlist: 10 to 16 ms a song, measured on real speakers, so half a minute for two thousand songs in which it cannot play, pause or change its volume. The app therefore adds a longer playlist itself, one song at a time in the order chosen. The music starts with the first song, the speaker stays responsive, and each song takes a quarter to half a second. The playlist's row shows how many songs are ready. A minute of adding gives several hours of music. Once the app leaves the screen or the iPhone locks, iOS lets it go on for about half a minute. Adding continues when the app returns, unless iOS has closed the app or someone has replaced the queue by then.

The app adds the songs itself too when Sonos refuses a playlist, as it does some personal ones. It leaves a long playlist to Sonos after all when Apple Music cannot identify more than a tenth of its songs, such as ones you uploaded, since Sonos may still find them. Songs that have left Apple Music are left out. The app names them, unless they are only one or two in a hundred of a long playlist.

To start a long playlist at once, the app reads its songs from Apple Music when the app opens and when the playlist is saved, and keeps the list on the iPhone. If a new list takes more than three seconds to come, the playlist starts from the one kept, which may lack the songs added last.

An album is opened by its Apple Music ID in one request, as a short playlist is. The app adds the songs itself when Sonos refuses the album, or when Apple Music names no ID for it, as can happen with albums in your library. The app finds such an album only on the iPhone it was saved on. A song is added to the queue by itself.

Apple Music browsing and search use MusicKit. Enable the MusicKit App Service on the App ID `com.kevinthau.SonosVoiceRemote`. [Apple developer token setup](https://developer.apple.com/documentation/musickit/using-automatic-token-generation-for-apple-music-api)

Without that service, Apple Music answers the app with “Failed to request developer token”. Search and what you played lately then find nothing, and a station cannot be saved without playing it. Your own playlists, albums and songs still load, and **Create Station** still plays: the app asks Sonos for the station by the ID that follows from the song's, and names it after the song.

## Code

| Path | Contents |
| --- | --- |
| `Packages/SonosLAN` | Finds speakers, groups rooms, sets volume, and plays Apple Music playlists, albums, songs and stations over the speakers' local UPnP interface |
| `SonosVoiceRemote/Model` | `Remote`, the state behind the screen: rooms, presets, saved music and what is playing |
| `SonosVoiceRemote/AppleMusic` | Browsing and search with MusicKit, and reading the songs of saved playlists and albums |
| `SonosVoiceRemote/Views` | The screen and the Add Music sheet |

Xcode builds every file in `SonosVoiceRemote` and `SonosVoiceRemoteTests` automatically, so new files need no project changes.

## Verify

```sh
swift test --package-path Packages/SonosLAN
xcodebuild test -project SonosVoiceRemote.xcodeproj -scheme SonosVoiceRemote -destination 'platform=iOS Simulator,name=iPhone 17,OS=latest'
```

Both suites run against simulated speakers. To see the screen with sample rooms and no network, launch a debug build with the argument `-sample`.

`sonos-probe` checks the speaker package against real speakers from a Mac on the same network. `rooms`, `status` and `favorites` only read. `group`, `playlist`, `album`, `song`, `station` and `pause` change what the rooms do. `station-trial` plays a station in a room that is not playing with the room muted, reports what Sonos played, then pauses and puts back the room's source and mute setting.

```sh
swift run --package-path Packages/SonosLAN sonos-probe rooms
swift run --package-path Packages/SonosLAN sonos-probe playlist --room Office --id pl.0cb63941a27a478c9bfd0c0615e0ddbe --reverse
swift run --package-path Packages/SonosLAN sonos-probe album --room Office --id 268443092
swift run --package-path Packages/SonosLAN sonos-probe station-trial --room Gallery --id ra.268443131
```

## TestFlight

Each push to `main` starts the **Internal TestFlight** Xcode Cloud workflow. It runs the tests, archives the app and distributes it to the **Team** group. [App Store Connect builds](https://appstoreconnect.apple.com/apps/6773029756/testflight/ios)
