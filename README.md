# Sonos Voice Remote

A native iPhone controller for Sonos. Music, Rooms, Now Playing and Voice share the selected local group. The speaker owns the playback queue and streams Apple Music using the account already linked in Sonos.

## Install the private beta

On your iPhone, open TestFlight with the Apple Account enrolled in the **Team** internal group. Choose **SonosVoice** and tap **Install** or **Update**. Enable **Automatic Updates** on its TestFlight page to install future builds automatically.

Each push to `main` starts the **Internal TestFlight** Xcode Cloud workflow. It runs the iOS tests, archives the app for internal testing, and distributes successful builds to **Team**. Xcode Cloud assigns the build number. [App Store Connect builds](https://appstoreconnect.apple.com/apps/6773029756/testflight/ios)

## Play a playlist in reverse

1. Connect the iPhone to the speakers’ Wi-Fi and allow Local Network access.
2. Open **Music** and search for your playlist, or open it under **Sonos favorites** or **Library → Playlists**. For personal library access, tap **Connect Apple Music**.
3. On the playlist, tap **Play in** and choose a room. Grouped speakers play together. Select **Reverse order**, tap **Play on Sonos**, then confirm the listed rooms. If discovery needs a speaker address, enter it in **Rooms** and tap **Find rooms**.
4. Open **Now Playing** to see the track, position, volume and queue, edit the order, reverse an existing Apple Music queue or restore a previous trial.

Native playback and queue restoration were verified on Sonos hardware. The speaker continued playing after the controller quit. [LAN test instructions](docs/local-playback.md)

If Sonos rejects a personal playlist, **Connect Apple Music** gives the app access to the individual songs. It can then load them directly onto the speaker in the selected order. A Sonos favorite that matches no playlist on the iPhone is read from Apple Music by its playlist ID. This works when the iPhone and Sonos use the same Apple Account. Songs that are no longer on Apple Music, or that Sonos keeps refusing, are skipped, and the app names them once loading finishes. For a large playlist, playback starts with the first group of songs. Keep the app open while the remaining songs are added to the speaker’s queue.

## Apple Music and accounts

**Connect Apple Music** requests read-only library access. The app browses personal playlists, recently added songs, albums, artists and catalog search results. Opening a playlist offers original, reverse and shuffle orders, plus library-added date orders when dates are available. Unknown dates sort last. The app remembers the preference per playlist. Library edits and iPhone audio playback are outside this flow.

The app can use a matching Sonos favorite, tracks already in the selected queue, or a native Apple Music playlist container. An idle room can start from an empty queue. A room playing another input can switch to the playlist after confirmation. Private playlists need access through the Apple Music account linked in Sonos. If the household has multiple Apple Music accounts, saving the playlist as a Sonos favorite selects the account. Library and catalog browsing require Apple authorization. To use Apple’s automatic developer tokens, enable the MusicKit App Service on the explicit App ID for `com.kevinthau.SonosVoiceRemote`. [Apple developer token setup](https://developer.apple.com/documentation/musickit/using-automatic-token-generation-for-apple-music-api)

Local Sonos playback and favorites require no broker, Apple developer-token server or OpenAI key. The speaker needs network access to its linked music service. Service account and subscription requirements still apply to Apple Music and Spotify.

## Rooms and voice

The app discovers coordinators, supports individual and group volume, grouping, ungrouping and saved group configurations. Foreground AVTransport events refresh the selected room. The app also reads back state periodically and rediscovers speakers when the network changes.

Voice keeps the existing microphone, transcription, parser and Keychain settings. Use your own room and playlist names in commands such as “play Road Trip in reverse in Office” or “set Office to 20.” Playlist and queue edits display a confirmation before writing. Voice finds Apple Music playlists in Sonos favorites and the authorized personal library. A unique word or phrase from the playlist title is sufficient. The confirmation names the playlist and rooms. Choose Spotify in Voice settings for Spotify search and Connect playback, or end a request with “on Spotify.”

The original cloud controller is available when local speakers are unreachable. Set these optional integration values through local Xcode build settings. Store the OpenAI API key in Voice settings. Sonos and Spotify tokens and the OpenAI key use the existing Keychain stores.

| Setting | Purpose |
| --- | --- |
| `SONOS_AUTH_BROKER_BASE_URL` | HTTPS broker for the Sonos cloud OAuth flow |
| `SPOTIFY_CLIENT_ID` | Spotify app client ID |
| `SPOTIFY_REDIRECT_URL` | Registered callback, by default `sonosvoiceremote://auth/spotify` |

## Verify

```sh
swift test --package-path Packages/SonosLAN
swift run --package-path Packages/SonosLAN sonos-probe rooms
xcodebuild test -project SonosVoiceRemote.xcodeproj -scheme SonosVoiceRemote -destination 'platform=iOS Simulator,name=iPhone 17,OS=latest'
```

The shared Xcode scheme runs the app and speaker-package regressions together. Hosted tests use simulated speakers. SwiftPM also runs the protocol tests independently on the Mac. [Playback architecture](docs/architecture.md) · [Protocol details, recovery and live test procedure](docs/local-playback.md)
