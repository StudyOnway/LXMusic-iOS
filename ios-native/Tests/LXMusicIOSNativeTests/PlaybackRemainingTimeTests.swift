import XCTest
@testable import LXMusicIOSNative

/// 剩余时间格式化（Apple Music 版式 -m:ss / -h:mm:ss）：与 formatPlaybackTime
/// 同精度（四舍五入到整秒），越界与负输入钳到 -0:00。
final class PlaybackRemainingTimeTests: XCTestCase {
    func testSubHourRemainingUsesMinusMSS() {
        XCTAssertEqual(formatRemainingPlaybackTime(position: 61, duration: 245), "-3:04") // PLAN 样例 245-61
        XCTAssertEqual(formatRemainingPlaybackTime(position: 0, duration: 59), "-0:59")
        XCTAssertEqual(formatRemainingPlaybackTime(position: 0, duration: 59.6), "-1:00") // 四舍五入到整秒
        XCTAssertEqual(formatRemainingPlaybackTime(position: 2.4, duration: 3.4), "-0:01")
    }

    func testOneHourAndAboveFallsBackToMinusHMMSS() {
        XCTAssertEqual(formatRemainingPlaybackTime(position: 0, duration: 3600), "-1:00:00")
        XCTAssertEqual(formatRemainingPlaybackTime(position: 0, duration: 7325), "-2:02:05")
        XCTAssertEqual(formatRemainingPlaybackTime(position: 65, duration: 3666), "-1:00:01")
    }

    func testOverrunAndNegativeInputsClampToZero() {
        XCTAssertEqual(formatRemainingPlaybackTime(position: 250, duration: 245), "-0:00")
        XCTAssertEqual(formatRemainingPlaybackTime(position: -5, duration: -1), "-0:00")
        XCTAssertEqual(formatRemainingPlaybackTime(position: 0, duration: 0), "-0:00")
    }
}
