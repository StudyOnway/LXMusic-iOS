import XCTest
@testable import LXMusicIOSNative

final class MusicStreamShareTests: XCTestCase {
    func testSignedURLRoundTripPreservesQueryAndSongMetadata() throws {
        let url = try XCTUnwrap(URL(string: "https://cdn.example/song?sign=a%2Bb%3D&expires=123#part"))
        let share = try XCTUnwrap(MusicStreamShare(name: "夜曲", singer: "歌手 A / B", url: url))
        guard case .stream(let parsed) = ShareToken.extract(from: share.text) else { return XCTFail("Missing stream") }
        XCTAssertEqual(parsed, share)
        XCTAssertEqual(MusicStreamShare.playbackURL(for: parsed.catalogItem), url)
        XCTAssertFalse(parsed.fingerprint.contains("sign"))
        XCTAssertEqual(share.text, "【落雪音乐】《夜曲》 - 歌手 A / B\n\(url.absoluteString)")
    }

    func testRawAudioLinksAndEmptySinger() throws {
        let raw = "https://cdn.example/song.flac?token=valid"
        let share = try XCTUnwrap(MusicStreamShare.extract(from: raw))
        XCTAssertEqual(share.name, "song")
        XCTAssertEqual(share.singer, "")
        XCTAssertEqual(MusicStreamShare.extract(from: share.text), share)
    }

    func testMetadataNewlinesCannotReplaceTheSharedURL() throws {
        let url = try XCTUnwrap(URL(string: "https://cdn.example/song.mp3"))
        let share = try XCTUnwrap(MusicStreamShare(name: "标题\nhttps://other.example/wrong.mp3", singer: "歌手\n第二行", url: url))
        let parsed = try XCTUnwrap(MusicStreamShare.extract(from: share.text))
        XCTAssertEqual(parsed.url, url)
        XCTAssertEqual(parsed.singer, "歌手 第二行")
    }

    func testUnrelatedWebPagesAndUnsafeLinksDoNotBecomePlayback() {
        for raw in ["https://example.com/article", "https://example.com/", "file:///tmp/a.mp3",
                    "https://user:password@example.com/song.mp3", "https://example.com/a.qmc0",
                    "https://example.com/song.mp3 extra text"] {
            XCTAssertNil(MusicStreamShare.extract(from: raw), raw)

        }
    }

    func testNewSignedLinkCanBePromptedAgainWithoutLoggingTheURL() throws {
        let a = try XCTUnwrap(MusicStreamShare.extract(from: "https://cdn.example/s.mp3?token=a"))
        let b = try XCTUnwrap(MusicStreamShare.extract(from: "https://cdn.example/s.mp3?token=b"))
        var dedupe = TokenDedupe()
        dedupe.markPrompted(a.fingerprint)
        XCTAssertNil(MusicShareClipboard.pendingHit(from: a.text, dedupe: dedupe))
        XCTAssertEqual(MusicShareClipboard.pendingHit(from: b.text, dedupe: dedupe), .stream(b))
    }
}
