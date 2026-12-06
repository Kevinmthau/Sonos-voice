# Sonos Voice Remote architecture

## Current playback path

MusicKit reads the iPhone's library and supplies playlist entries, catalog identifiers and sorting information. Sonos owns the queue, the linked streaming account and the audio stream. A favorite can play with the iPhone's library access turned off.

| Component | Responsibility |
| --- | --- |
| `PlaylistDetail` and `AppleMusicLibrary` | Present the selected room, order and available preview. Preserve each occurrence of a repeated song and carry both library and catalog identifiers into playback preparation. |
| `LocalSystem` | Track the selected room and its group coordinator. Opening a favorite or a MusicKit playlist uses the same preparation path. It reads the coordinator's queue and favorites, resolves a native resource or matching queue entries, and presents a confirmation naming the affected rooms. Voice resolves the spoken title and uses the same execution path. |
| `Speaker` and `QueueTrial` in `SonosLAN` | Revalidate the group, source and queue revision. Save the pre-playback state, select the coordinator's queue, enqueue the playlist, verify the added range, apply the requested order and start the first track. Queue and AVTransport actions both operate on the same speaker. |
| `TrialFile` and recovery history | Persist each intended mutation and its receipt locally. Restore verifies the queue revision and track identities before removing an appended range or moving tracks. A station or live input can be reselected at its current position. |
| `LocalFirstSonosController` | Route voice and transport commands to the LAN or the configured cloud controller. Spotify Connect, Sonos cloud authentication and OpenAI transcription have separate service clients. |

The selected audio source and the contents of the default queue are independent. A speaker can report a paused station while its queue still contains Apple Music tracks. This was the state observed in Great Room for the reported failure. The original enqueue sequence sent `AddURI` before selecting the queue. The current sequence records the input change first and checks that the speaker selected the queue before sending the playlist.

A speaker's explicit error 800 and a lost network response have different consequences. After an explicit 800 the controller can try the advertised AVTransport enqueue action once, after checking that the queue revision and contents still match. A lost response may mean the speaker already added the playlist. The controller keeps the recovery record and avoids submitting the same playlist again in that transaction. [AVTransport enqueue action and response fields](https://github.com/svrooij/sonos-api-docs/blob/master/docs/services/av-transport.md#addmultipleuristoqueue)

Some personal playlists also return 800 through AVTransport. With library access, the iPhone can resolve each song occurrence using MusicKit and MediaPlayer’s playback store IDs. After verifying that the playlist request added nothing, the speaker receives the songs in the chosen order, in batches of up to 16. Playback begins after the first batch is verified. Each later batch uses the preceding queue revision. Reading back each new range confirms the song IDs and preserves duplicates. The recovery journal covers all accepted batches so a restore can remove the whole appended range.

Songs that Apple Music cannot identify, such as songs removed from the catalog, are left out. A song Sonos still refuses after three delayed retries is left out too. The refused request added nothing, so the queue stays contiguous and the journal is unaffected. Five refusals in a row suggest a problem with the account or service rather than with individual songs. The load then stops and the previous queue is restored. If every song is left out, the queue is restored as well. When playback finishes loading, the app lists the songs it left out.

A Sonos favorite may match no playlist in the iPhone's library, for example when MusicKit does not return it or the titles differ. The app then reads the songs by the playlist ID stored in the favorite. A personal ID (`p.`) is read through the Apple Music API's library playlist tracks endpoint, and a catalog or shared ID (`pl.`) through a catalog request. A personal ID belongs to one Apple Account, so it resolves only when the iPhone and Sonos share that account. If Sonos refuses the playlist and the app has no song it can add one at a time, `QueueTrial` throws `PlaylistRejectedError`. `LocalSystem` turns it into a message naming the missing piece: Apple Music access, a readable song list, or identifiable songs. [Apple Music API](https://developer.apple.com/documentation/applemusicapi)

## Original architecture audit

The audit covers commit `a07f45b`. The Xcode project builds one SwiftUI iPhone app targeting iOS 17+ and one hosted XCTest target. It has no package dependencies. The repository contains the client for the external Sonos authentication broker. The earlier web app and server functions are absent from this revision.

| Area | Current path and behavior |
| --- | --- |
| Startup and UI | `SonosVoiceRemoteApp` creates a main-actor `VoiceRemoteViewModel` through `AppEnvironment` and forwards OAuth callback URLs. `VoiceRemoteView` contains the room picker, push-to-talk, manual transport controls, diagnostics and settings. |
| Commands | `IntentParser` produces a typed action, scope, room, query and volume. `VoiceCommandCoordinator` resolves rooms, dispatches transport commands and routes named music requests to Spotify. `ConnectionCoordinator` handles account and household state. |
| Speaker control | `SonosControlling` is the existing UI boundary. `RealSonosController` uses the HTTPS Control API. `SonosTopologyService` fetches households, groups, player IDs and individual volumes. It caches the latest rooms in memory and the selected household in UserDefaults. `SonosCommandService` controls group transport, player volume and grouping, and can resolve Sonos favorites and playlists. |
| Sonos authentication | `SonosAuthBrokerClient` starts a browser session, validates callbacks and exchanges codes or refreshes tokens through a configured external broker. `SonosHTTPClient` attaches the access token and retries an authenticated request after refresh. |
| Spotify | `SpotifyMusicPlaybackService` and `SpotifyAPIClient` implement OAuth with PKCE, search, matching a room to a Spotify Connect device, transfer and playback. Group playback prepares the query before changing the group. |
| Voice and storage | `OpenAITranscriptionService` records a temporary audio file with AVFoundation and sends it directly to OpenAI. `KeychainCredentialStore` backs the OpenAI API key and both providers' OAuth token stores. Connection and transcription settings come from the app bundle. |
| Tests | XCTest covers English parsing, actor-isolated coordinator and view-model flows, Spotify auth and device selection, the Sonos broker contract, and multipart transcription. All 61 existing tests passed on an iPhone 17 simulator before implementation. |

Cloud group IDs and favorite IDs belong to the Control API. Local UPnP player UDNs, coordinator queue slots, and ContentDirectory IDs have different lifetimes and meanings. Keep local speaker transport separate from OAuth and from music-library browsing. The existing voice, Spotify and cloud paths can continue to use their existing contracts while the native queue experiment runs.

## Playback investigation

The first experiment uses a queue the speaker already owns. Discover a ZonePlayer, read its group topology, address the coordinator, capture the complete default queue and transport state, and compare the queue's service references with the speaker's music-service directory. A queue can contain old Apple Music tracks while TV, radio or another URI is selected. The active transport source and state must be checked separately.

An in-place move keeps the original queue objects, including duplicates and account-specific resources. It avoids the open question of which metadata a reconstructed item requires. A saved Apple Music favorite offers a second route to investigate because its container URI and enqueue metadata already come from Sonos. Neither route establishes a general conversion from a MusicKit library ID to a Sonos object.

Local SSDP/UPnP discovery, SOAP actions and Sonos URI schemes depend on speaker firmware. The official cloud favorite command accepts a household favorite ID. The official cloud-queue protocol uses a provider's stream or service music object and account matching. Apple's MusicKit supplies user-authorized library and catalog access. Those contracts describe different identifiers. [Sonos loadFavorite](https://docs.sonos.com/reference/favorites-loadfavorite-groupid) · [Sonos cloud queues](https://docs.sonos.com/docs/cloud-queue-play-audio) · [Sonos content services and SMAPI](https://docs.sonos.com/docs/content-service-add-features) · [Apple MusicKit](https://developer.apple.com/musickit/)

The local protocol references are SoCo's queue browse and move operations, the AVTransport service description collected from hardware, and node-sonos-ts's provider-specific metadata handling. The latter demonstrates multiple Apple reference forms, including library and catalog tracks. It is a comparison point for observed speaker data, not an authorization or compatibility guarantee. [SoCo core](https://soco.readthedocs.io/en/latest/_modules/soco/core.html) · [AVTransport actions](https://github.com/svrooij/sonos-api-docs/blob/master/docs/services/av-transport.md) · [node-sonos-ts metadata](https://github.com/svrooij/node-sonos-ts/blob/main/src/helpers/metadata-helper.ts)
