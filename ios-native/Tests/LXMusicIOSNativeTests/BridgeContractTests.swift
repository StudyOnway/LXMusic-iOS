import XCTest
@testable import LXMusicIOSNative

final class BridgeContractTests: XCTestCase {
    func testTypedPayloadRoundTripsThroughWireEnvelope() throws {
        let token = BridgeRequestToken(channel: "search", generation: 3)
        let request = try BridgeRequest.make(
            token: token,
            service: .search,
            action: .search,
            payload: SearchRequestPayload(query: "周杰伦", sourceID: "kw", page: 2, quality: "320k"))

        let decoded = try JSONDecoder().decode(
            BridgeRequest.self,
            from: JSONEncoder().encode(request))
        let payload = try decoded.payload.decode(SearchRequestPayload.self)

        XCTAssertEqual(decoded.protocolVersion, LXMusicBridgeProtocol.currentVersion)
        XCTAssertEqual(decoded.token, token)
        XCTAssertEqual(payload.query, "周杰伦")
        XCTAssertEqual(payload.page, 2)
        XCTAssertEqual(payload.quality, "320k")
    }

    func testHandshakeRejectsUnknownProtocolVersion() {
        let handshake = BridgeHandshake()
        XCTAssertTrue(handshake.accepts(LXMusicBridgeProtocol.currentVersion))
        XCTAssertFalse(handshake.accepts(LXMusicBridgeProtocol.currentVersion + 1))
    }

    func testAllServiceDomainsAreRepresented() {
        XCTAssertEqual(
            Set(BridgeService.allCases),
            Set([.system, .playback, .queue, .search, .source, .library, .lyric, .download, .sync, .settings, .navigation]))
    }

    func testQueueCommandKeepsStableTrackIDs() throws {
        let command = QueueCommandPayload(
            command: .moveTracks,
            trackIDs: ["kw_1", "tx_2"],
            position: 4)
        let decoded = try JSONValue.encode(command).decode(QueueCommandPayload.self)

        XCTAssertEqual(decoded, command)
    }

    func testSourceUpdateKeepsStableSourceID() throws {
        let command = SourceCommandPayload(
            command: .updateScript,
            sourceID: "user_api_123",
            script: "/* source */")
        let decoded = try JSONValue.encode(command).decode(SourceCommandPayload.self)

        XCTAssertEqual(decoded, command)
        XCTAssertEqual(decoded.sourceID, "user_api_123")
    }

    func testLibraryAndLyricCommandsKeepStableIDs() throws {
        let library = LibraryCommandPayload(
            command: .moveTracks,
            playlistID: "list-1",
            trackIDs: ["track-1"],
            position: 2)
        let lyric = LyricCommandPayload(command: .seekLine, lineID: "track-1:2:1500")

        XCTAssertEqual(try JSONValue.encode(library).decode(LibraryCommandPayload.self), library)
        XCTAssertEqual(try JSONValue.encode(lyric).decode(LyricCommandPayload.self), lyric)
    }

    func testDownloadSyncAndSettingsCommandsRoundTrip() throws {
        let download = DownloadCommandPayload(command: .resume, jobID: "job-1")
        let sync = SyncCommandPayload(command: .connect, host: "https://example.test", authCode: "code")
        let settings = SettingsCommandPayload(command: .setQuality, stringValue: "flac")

        XCTAssertEqual(try JSONValue.encode(download).decode(DownloadCommandPayload.self), download)
        XCTAssertEqual(try JSONValue.encode(sync).decode(SyncCommandPayload.self), sync)
        XCTAssertEqual(try JSONValue.encode(settings).decode(SettingsCommandPayload.self), settings)
    }
}
