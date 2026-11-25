import XCTest
@testable import LXMusicIOSNative

final class PlaybackQualityPresentationTests: XCTestCase {
    func testReportsActualFallbackWithoutCallingUpwardNegotiationADowngrade() {
        XCTAssertTrue(PlaybackQualityPresentation.isDowngraded(requested: "hires", resolved: "320k"))
        XCTAssertFalse(PlaybackQualityPresentation.isDowngraded(requested: "128k", resolved: "flac"))
        XCTAssertFalse(PlaybackQualityPresentation.isDowngraded(requested: "hires", resolved: nil))
        XCTAssertFalse(PlaybackQualityPresentation.isDowngraded(requested: "flac", resolved: "flac"))
    }

    func testUnknownParametersNeverBecomeHighResolutionClaims() {
        for value in [nil, 0, -1, .nan, .infinity] as [Double?] {
            XCTAssertEqual(PlaybackQualityPresentation.sampleRate(value), "未知")
            XCTAssertEqual(PlaybackQualityPresentation.bitRate(value), "未知")
        }
        XCTAssertTrue(PlaybackQualityPresentation.sampleRate(44_100).contains("44"))
        XCTAssertTrue(PlaybackQualityPresentation.sampleRate(192_000).contains("192"))
        XCTAssertTrue(PlaybackQualityPresentation.bitRate(320_000).contains("320"))
        XCTAssertTrue(PlaybackQualityPresentation.bitRate(320_000).hasPrefix("约 "))
    }

    func testLossyContentIsNotPresentedAsVerifiedLosslessAndUnknownIsNotAccused() {
        XCTAssertNotNil(PlaybackQualityPresentation.formatMismatch(quality: "hires", codec: "MP3"))
        XCTAssertNotNil(PlaybackQualityPresentation.formatMismatch(quality: "flac", codec: "AAC"))
        XCTAssertNil(PlaybackQualityPresentation.formatMismatch(quality: "hires", codec: nil))
        XCTAssertNil(PlaybackQualityPresentation.formatMismatch(quality: "flac", codec: "FLAC"))
        XCTAssertNil(PlaybackQualityPresentation.formatMismatch(quality: "320k", codec: "MP3"))
        XCTAssertNil(PlaybackQualityPresentation.formatMismatch(quality: "atmos", codec: "E-AC-3"))
    }
}
