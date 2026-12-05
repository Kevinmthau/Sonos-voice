# Local playback diagnostics

Connect the Mac and iPhone to the speakers’ LAN and allow Local Network access on the iPhone. The Mac discovers players using SSDP. The app uses Bonjour and can also connect to a speaker by address. A coordinator owns the group’s playback queue and uses the music account already linked in Sonos.

Build the probe from the repository root and list the rooms and Apple Music playlist favorites.

```sh
swift build --package-path Packages/SonosLAN
probe=Packages/SonosLAN/.build/debug/sonos-probe
"$probe" rooms
"$probe" favorites
```

Set `room` to a coordinator printed by the probe. Inspecting the group saves the full paginated queue, native track references and original transport state. Choose a fresh snapshot filename for each trial. Keep snapshots and their adjacent recovery journals together. To undo several edits on the same queue, restore the most recent trial first. The probe uses completed journals to verify each revision before restoring an earlier trial. The snapshot and recovery journal contain private household data and belong in the ignored `.sonos-lab` directory.

```sh
room='Office'
snapshot=.sonos-lab/inspection.json
"$probe" inspect --room "$room" --page-size 10 --save "$snapshot"
"$probe" reverse "$snapshot"
```

The preview prints the confirmation required to change playback in that group. To test independence, start playback from the iPhone, quit the app and check `status` twice from the Mac. The speaker should report playback with an advancing track position. The restore command previews the saved state and prints the confirmation required to apply it.

```sh
"$probe" status --room "$room"
"$probe" restore "$snapshot"
```

The probe uses the local ContentDirectory, Queue and AVTransport services. When starting a favorite, the speaker expands its native container and the app reorders only the newly added range. When reversing an existing queue, the app moves tracks in place. It verifies revisions, group membership and native track identities during changes. Concurrent edits or a source change can interrupt restoration. These local interfaces depend on speaker firmware and the linked music service. [SoCo transport implementation](https://soco.readthedocs.io/en/latest/_modules/soco/core.html)

To exercise playback with a resolved Apple Music track list, pass `--tracks FILE` to `play-favorite`. The file is a JSON array in original playlist order. Each entry has `title`, `artist` and an `identifiers` array containing its Apple Music catalog or library song ID. Keep duplicate occurrences. Use `--order reverse` to have the probe reverse the list. Keep personal playlist exports alongside the snapshot in `.sonos-lab`.

The app keeps recent completed trials for seven days. It retains pending restores and the revision evidence an older pending restore needs. Restoring a live input resumes that input at its current position. The Mac probe keeps user-named files until you remove them.

On players that report the new revision with each move, the app checks the first track at the destination against the reported revision and compares the complete final order. Older players use a full comparison after each range move. Saved group previews name every affected room, including the previous groups of any speakers that need to move.
