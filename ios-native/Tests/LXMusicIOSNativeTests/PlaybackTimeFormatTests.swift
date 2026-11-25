import XCTest
@testable import LXMusicIOSNative

/// 播放页进度时间格式化（FR-017/FR-018）：离线纯函数断言，
/// 覆盖 0:xx 秒段、m:ss 进位、h:mm:ss 兜底与负值钳制。
final class PlaybackTimeFormatTests: XCTestCase {
    func testSubMinuteRendersAsZeroPrefixedSeconds() {
        XCTAssertEqual(formatPlaybackTime(0), "0:00")
        XCTAssertEqual(formatPlaybackTime(5.4), "0:05")
        XCTAssertEqual(formatPlaybackTime(9.6), "0:10")
        XCTAssertEqual(formatPlaybackTime(59), "0:59")
    }

    func testMinutesRenderAsMSS() {
        XCTAssertEqual(formatPlaybackTime(60), "1:00")
        XCTAssertEqual(formatPlaybackTime(65), "1:05")
        XCTAssertEqual(formatPlaybackTime(185), "3:05")
        XCTAssertEqual(formatPlaybackTime(599.4), "9:59")
    }

    func testOneHourAndAboveRenderAsHMMSS() {
        XCTAssertEqual(formatPlaybackTime(3599.4), "59:59")
        XCTAssertEqual(formatPlaybackTime(3600), "1:00:00")
        XCTAssertEqual(formatPlaybackTime(3661), "1:01:01")
        XCTAssertEqual(formatPlaybackTime(7325), "2:02:05")
    }

    func testNegativeInputClampsToZero() {
        XCTAssertEqual(formatPlaybackTime(-3), "0:00")
    }

    func testAccessibilityValueReadsPlayedRemainingAndTotal() {
        XCTAssertEqual(
            playbackProgressAccessibilityValue(position: 65, duration: 185),
            "已播 1 分 5 秒，剩余 2 分 0 秒，共 3 分 5 秒")
        XCTAssertEqual(
            playbackProgressAccessibilityValue(position: 3661, duration: 3600),
            "已播 61 分 1 秒，剩余 0 分 0 秒，共 60 分 0 秒")
        XCTAssertEqual(
            playbackProgressAccessibilityValue(position: 0, duration: 0),
            "已播 0 分 0 秒，剩余 0 分 0 秒，共 0 分 0 秒")
        XCTAssertEqual(
            playbackProgressAccessibilityValue(position: -5, duration: -1),
            "已播 0 分 0 秒，剩余 0 分 0 秒，共 0 分 0 秒")
    }
}
