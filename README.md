# Sonos Remote

A one-screen iPhone remote for Sonos. Choose the rooms to play in, keep room presets, and keep a list of Apple Music playlists, albums, songs and stations that start with one tap. Make an Apple Music station from a song, or let this iPhone build a custom mix from songs and artists.

The app talks to the speakers directly over Wi-Fi. The speakers stream the music themselves, using the Apple Music account linked in the Sonos app, so playback continues after the app closes.

## Use it

1. Connect the iPhone to the speakers' Wi-Fi and allow Local Network access.
2. Under **Rooms**, check the rooms to play in. Checked rooms play together. Checking a room adds it to what is playing, and unchecking a room stops the music there. **Clear** unchecks them all and stops their music.
3. Tap **Save as Preset** to keep the checked rooms under a name, with or without their volumes. Tap a preset to choose its rooms again. Touch and hold a preset to rename or delete it.
4. Under **Music**, tap **Add from Apple Music** and allow access. Tap a playlist, album or station to save it. Tap a song and choose **Save Song to Music**. The sheet lists your playlists and what you played recently, **Albums** and **Songs** open your whole library, and search covers your library and all of Apple Music.
5. Tap a saved item to play it in the checked rooms. Tap **⋯** next to a playlist or album to play it in reverse or shuffled; swiping it right offers the same. Swipe left to remove an item, and tap **Edit** to reorder the list.

A playlist, album, song or custom station replaces the queue of the checked rooms. A native Apple Music station leaves the queue as it was.

### Stations from songs

The menu a song opens in **Add from Apple Music** also makes stations. **Create Station** plays the station Apple Music makes from that song in the checked rooms. **Save Station to Music** keeps it in the Music list without playing it. Tap the song in the bar at the bottom to make a station from what is playing, and tap **+** there to save a station made from a song while it plays.

The station is the song's own station, such as “Blue In Green Station”, not the artist's station. Apple Music names it `ra.` followed by the song's catalog ID, and the app plays nothing when Apple Music offers a different station. Sonos streams the station itself, as it does any Apple Music station. The app can make a station from what is playing when the song is from Apple Music; for a song from your library, this iPhone must use the same Apple Account as Sonos.

### Custom stations

Open a song in **Add from Apple Music**, or tap an identifiable Apple Music song in the player bar, and choose **Create Custom Station**. Name the mix and use **Add Song or Artist** to search for more seeds. Keep at least one. **Play Now** tries it once. **Save** keeps it without playing. Tap a saved waveform row in **Music** for a fresh mix. Use **⋯** to edit or delete it. Saving changes leaves music already queued alone.

Open **Station Settings** to change how the next songs are selected.

| Setting | Choices | Default |
| --- | --- | --- |
| Variety | Narrow, Balanced, Adventurous | Balanced |
| Discovery | Familiar to New to Me | Middle |
| Avoid repeats | 7, 30 or 90 days | 30 days |
| Same artist gap | 30, 60 or 120 minutes | 120 minutes |

Use the thumbs in the player bar while the station plays. A thumbs up favors related choices. A thumbs down excludes that recording on this station. The app checks the queue and current song again before skipping once, or pausing if there is no next song. **Undo** restores the previous rating without rewinding. Ratings stay on this iPhone and leave Apple Music favorites alone.

#### How the mix is chosen

The phone asks MusicKit for the seeds in the current storefront, then looks at artists, albums, editorial playlists, similar artists and music you’ve saved. It expands the pool up to four times as needed, with up to three catalog requests at a time. The app needs Apple Music access and the MusicKit App Service. A missing seed stops the start before any songs are added.

The phone weighs genre, playlist context, artist relationships and thumbs up, gives each seed a turn when possible, and draws randomly. Narrow emphasizes close matches. Adventurous also considers more distant artists and songs linked by genre. Discovery uses observed plays and a sample of up to 500 library songs. Cached saved playlists contribute context. Library coverage is partial, so “New to Me” is an estimate.

Missing relationships, unavailable songs or strict spacing can leave a shorter mix. If no song fits, edit the seeds or settings. The existing queue stays in place.

#### What the phone remembers

This iPhone shares up to 90 days of listening history across custom stations for each Sonos household. It counts identifiable Apple Music songs the selected group reports playing, including other sources, once per observed play. It can miss songs while asleep, closed or away. It never assumes earlier queue entries played. Catalog IDs and available ISRCs identify recordings across releases. Without IDs the app compares the artist and full song name, keeping live versions and movements distinct where the metadata allows. **Clear Listening History** in Station Settings clears plays and recent openings for all systems on this phone, keeping stations and ratings.

The seeds guide the music and seed songs stay out of the queue. The app keeps the first three accepted songs of recent starts separately (up to 12 songs for seven days) to vary the opening even when it missed playback. Artist spacing uses the primary artist when supplied and estimates future starts from track durations, using four minutes for a missing duration. Skips can change the actual gaps.

#### What the speakers keep playing

The iPhone starts the first song Sonos accepts and builds toward 50 in order, with shuffle and repeat off. Sonos streams the queued songs over its own Apple Music connection. Locking the phone or leaving home lets them play through. iOS grants only a short time to finish adding songs in the background.

With the app active and fewer than ten songs ahead, it adds more toward 50. On return it checks the household, group, queue contents, revision and source before resuming unfinished work. Changing rooms or replacing the queue ends automatic additions. A stopped queue waits for **Continue** or another explicit play request. Continue checks ownership again and keeps the previous segment’s songs out of the new queue. A tap on the saved station starts a fresh mix. Sonos checks revisions on queue writes. A transport command already sent can still race a change from another controller.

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
| `SonosVoiceRemote/Model` | `Remote` manages rooms, presets, saved music and playback. `StationPlanner` selects songs independently of the UI and speakers. `StationHistory` and `StationPlayback` manage observed plays and queue ownership |
| `SonosVoiceRemote/AppleMusic` | Browsing and search with MusicKit, reading the songs of saved playlists and albums, and gathering custom station candidates |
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

### Manual custom station check on an iPhone and Sonos

1. Cold-launch on home Wi-Fi, select a room and open an Apple Music song in Add Music. Save a custom station. Verify the old source and volume stay put, then tap the waveform row. Watch the count grow and check the order in Sonos.
2. Make a station from Now Playing and verify the song doesn’t restart. Try thumbs up, thumbs down and Undo. Start the saved mix twice and try an overlapping station. Check that the feel stays close, openings vary and observed recordings stay out.
3. Lock the phone, then close the app after several songs are queued. Check that Sonos keeps playing. Reopen with fewer than ten tracks ahead and check that songs append without a restart. Let a short mix end and check that it waits for Continue.
4. While a mix is filling or the phone is locked, replace the queue from the Sonos app. Return to the remote. Check that the replacement, rooms and volumes stay untouched and the old station controls disappear.

## TestFlight

Each push to `main` starts the **Internal TestFlight** Xcode Cloud workflow. It runs the tests, archives the app and distributes it to the **Team** group. [App Store Connect builds](https://appstoreconnect.apple.com/apps/6773029756/testflight/ios)
