import XCTest
import LXUserApiEngine

final class UserApiLogLimiterTests: XCTestCase {
    func testFloodStopsAtOneHundredAndResumesNextWindow() {
        var limiter = LXUserApiLogLimiter(windowStart: 0, emitted: 0)
        for _ in 0..<100 { XCTAssertTrue(LXUserApiLogLimiterAdmit(&limiter, 0, 0)) }
        XCTAssertFalse(LXUserApiLogLimiterAdmit(&limiter, 0.999, 0))
        XCTAssertTrue(LXUserApiLogLimiterAdmit(&limiter, 1, 0))
        XCTAssertEqual(limiter.emitted, 1)
    }

    func testBlockedMainQueueCapsPendingLogsAcrossWindows() {
        var limiter = LXUserApiLogLimiter(windowStart: 0, emitted: 0)
        for second in 0..<1000 {
            XCTAssertFalse(LXUserApiLogLimiterAdmit(&limiter, Double(second), 100))
        }
        XCTAssertEqual(limiter.emitted, 0)
        XCTAssertTrue(LXUserApiLogLimiterAdmit(&limiter, 1000, 99))
        XCTAssertEqual(limiter.emitted, 1)
    }

    func testInvalidClockRejectedAndBackwardClockRecovers() {
        var limiter = LXUserApiLogLimiter(windowStart: 10, emitted: 100)
        XCTAssertFalse(LXUserApiLogLimiterAdmit(&limiter, .nan, 0))
        XCTAssertFalse(LXUserApiLogLimiterAdmit(&limiter, .infinity, 0))
        XCTAssertTrue(LXUserApiLogLimiterAdmit(&limiter, 9, 0))
        XCTAssertEqual(limiter.emitted, 1)
        XCTAssertEqual(limiter.windowStart, 9)
    }
}
