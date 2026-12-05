# Sonos Voice Remote

A native iPhone controller for Sonos. Music, Rooms, Now Playing and Voice share the selected local group. The speaker owns the playback queue and streams Apple Music using the account already linked in Sonos.

## Install the private beta

On your iPhone, open TestFlight with the Apple Account enrolled in the **Team** internal group. Choose **SonosVoice** and tap **Install** or **Update**. Enable **Automatic Updates** on its TestFlight page to install future builds automatically.

Each push to `main` starts the **Internal TestFlight** Xcode Cloud workflow. It runs the iOS tests, archives the app for internal testing, and distributes successful builds to **Team**. Xcode Cloud assigns the build number. [App Store Connect builds](https://appstoreconnect.apple.com/apps/6773029756/testflight/ios)

## Play a playlist in reverse

1. Open the Xcode project and run the SonosVoiceRemote scheme on an iPhone on the speakers’ LAN. Allow Local Network access.
2. Open **Music** and choose the room using the speaker menu. **Rooms** also accepts a speaker IP if Bonjour discovery is unavailable.
3. Choose an Apple Music playlist under **Sonos favorites**, select **Reverse order**, and tap **Play on Sonos**. Confirm the named group. For a playlist that is missing, save it as a favorite in the Sonos app and refresh Music.
4. Open **Now Playing** to see the track, position, volume and queue, edit the order, reverse an existing Apple Music queue or restore a previous trial.

Native playback and queue restoration were verified on Sonos hardware. The speaker continued playing after the controller quit. [LAN test instructions](docs/local-playback.md)

## Apple Music and accounts

**Connect Apple Music** requests read-only library access. The app browses personal playlists, recently added songs, albums, artists and catalog search results. Opening a playlist offers original, reverse and shuffle orders, plus library-added date orders when dates are available. Unknown dates sort last. The app remembers the preference per playlist. Library edits and iPhone audio playback are outside this flow.

A MusicKit playlist can play through an exact Sonos playlist favorite or through native Apple Music resources already in the selected queue for every track occurrence. Matching uses provider identifiers and preserves duplicates. A playlist with missing native references can be saved to Sonos Favorites. Arbitrary MusicKit IDs and Apple playback URLs have no verified universal Sonos conversion here. Library and catalog browsing require Apple authorization. To use Apple’s automatic developer tokens, enable the MusicKit App Service on the explicit App ID for `com.kevinthau.SonosVoiceRemote`. [Apple developer token setup](https://developer.apple.com/documentation/musickit/using-automatic-token-generation-for-apple-music-api)

Local Sonos playback and favorites require no broker, Apple developer-token server or OpenAI key. The speaker needs network access to its linked music service. Service account and subscription requirements still apply to Apple Music and Spotify.

## Rooms and voice

The app discovers coordinators, supports individual and group volume, grouping, ungrouping and saved group configurations. Foreground AVTransport events refresh the selected room. The app also reads back state periodically and rediscovers speakers when the network changes.

Voice keeps the existing microphone, transcription, parser and Keychain settings. Use your own room and playlist names in commands such as “play Road Trip in reverse in Office” or “set Office to 20.” Playlist and queue edits display a confirmation before writing. Apple Music voice playback uses a playlist saved in Sonos Favorites and requires a local speaker connection. Choose Spotify in Voice settings for Spotify search and Connect playback, or end a request with “on Spotify.”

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

The Swift package supplies the shared LAN transport, Mac CLI and protocol fixtures. The Xcode project contains the iOS app and regression suite. [Original architecture audit](docs/architecture.md) · [Protocol details, recovery and live test procedure](docs/local-playback.md)
