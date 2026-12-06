import XCTest
@testable import SonosLAN

final class TrackQualityTests: XCTestCase {
    private func metadata(object: String, quality: String) -> Data {
        Data("""
        {"_objectType":"metadataStatus","currentItem":{"_objectType":"queueItem","track":{"_objectType":"track","name":"No Other Love",
        "id":{"_objectType":"universalMusicObjectId","serviceId":"204","objectId":"\(object)","accountId":"sn_18"},
        "durationMillis":180000,"quality":\(quality)}}}
        """.utf8)
    }

    func testReadsLosslessQualityForThePlayingTrack() throws {
        let uri = "x-sonosapi-hls-static:song%3a723363494?sid=204&flags=8232&sn=18"
        let data = metadata(object: "song:723363494",
                            quality: #"{"_objectType":"trackQuality","bitDepth":16,"sampleRate":44100,"lossless":true,"immersive":false}"#)
        let quality = try XCTUnwrap(TrackQuality.parse(playbackMetadata: data, trackURI: uri))
        XCTAssertEqual(quality.label, "Lossless")
        XCTAssertEqual(quality.detail, "16-bit/44.1 kHz")
    }

    func testNamesHiResAtmosAndStandardStreams() {
        XCTAssertEqual(TrackQuality(bitDepth: 24, sampleRate: 96_000, lossless: true, immersive: false).label, "Hi-Res Lossless")
        XCTAssertEqual(TrackQuality(bitDepth: 24, sampleRate: 96_000, lossless: true, immersive: false).detail, "24-bit/96 kHz")
        XCTAssertEqual(TrackQuality(bitDepth: nil, sampleRate: nil, lossless: false, immersive: true).label, "Dolby Atmos")
        XCTAssertEqual(TrackQuality(bitDepth: nil, sampleRate: nil, lossless: false, immersive: false).label, "Standard")
    }

    func testIgnoresEmptyQualityAndAnotherTrack() {
        let empty = metadata(object: "song:1", quality: #"{"_objectType":"trackQuality"}"#)
        XCTAssertNil(TrackQuality.parse(playbackMetadata: empty))
        let other = metadata(object: "song:2", quality: #"{"lossless":true,"bitDepth":16,"sampleRate":44100}"#)
        XCTAssertNil(TrackQuality.parse(playbackMetadata: other, trackURI: "x-sonosapi-hls-static:song%3a1?sid=204"))
    }

    func testStationIdentifiersAndPlayingSongID() {
        XCTAssertEqual(AppleStationID("ra.1324173100")?.objectID, "100c706cradio%3ara.1324173100")
        XCTAssertNil(AppleStationID("pl.123"))
        XCTAssertNil(AppleStationID("ra.1&x=2"))
        let state = TransportState(state: "PLAYING", source: "x-rincon-queue:RINCON_1#0", sourceMetadata: "", track: 1,
                                   trackURI: "x-sonosapi-hls-static:song%3a723363494?sid=204&flags=8232&sn=18",
                                   trackMetadata: "", duration: "0:03:00", elapsed: "0:00:01", playMode: "NORMAL")
        XCTAssertEqual(state.appleSongID, "723363494")
    }

    func testLinkedAccountComesFromTheControlAPINotStaleFavoriteSerials() {
        let data = Data("""
        {"items":[{"resource":{"id":{"serviceId":"204","objectId":"radio:ra.1","accountId":"sn_18"}}},
        {"resource":{"id":{"serviceId":"204","objectId":"playlist:pl.1","accountId":"sn_18"}}},
        {"resource":{"id":{"serviceId":"12","objectId":"spotify:1","accountId":"sn_7"}}}]}
        """.utf8)
        XCTAssertEqual(Speaker.accountSerials(favorites: data, serviceID: "204"), ["18"])
        XCTAssertEqual(AppleAccount.serial(in: "x-sonosapi-radio:radio%3ara.1?sid=204&flags=28780&sn=14", serviceID: "204"), "14")
        XCTAssertNil(AppleAccount.serial(in: "x-sonosapi-radio:spotify?sid=12&sn=7", serviceID: "204"))
    }

    func testControlAPICertificateNameIsThePlayersHardwareID() {
        XCTAssertEqual(LocalControlAPI.certificateName(playerID: "RINCON_F0F6C19EB59001400"), "F0F6C19EB590")
        XCTAssertNil(LocalControlAPI.certificateName(playerID: "RINCON_F0F6"))
        XCTAssertNil(LocalControlAPI.certificateName(playerID: "F0F6C19EB59001400"))
    }
}
