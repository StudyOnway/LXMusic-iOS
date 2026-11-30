import Foundation
import XCTest
@testable import LXMusicIOSNative

final class AppleMusicStartupTimingTests: XCTestCase {
    func testEventsAreMonotonicElapsedSingleShotAndResetForNewPlay() {
        let token = UUID(), next = UUID()
        var timing = AppleMusicStartupTiming()
        timing.begin(generation: token, at: 10, position: 0)
        XCTAssertEqual(timing.itemReady(generation: token, at: 10.25), .init(phase: .itemReady, milliseconds: 250))
        XCTAssertNil(timing.itemReady(generation: token, at: 11))
        XCTAssertEqual(timing.progress(generation: token, at: 10.5, position: 0.1, isPlaying: true),
                       .init(phase: .firstProgress, milliseconds: 500))
        XCTAssertNil(timing.progress(generation: token, at: 11, position: 1, isPlaying: true))
        timing.begin(generation: next, at: 20, position: 30)
        XCTAssertNil(timing.itemReady(generation: token, at: 21))
        XCTAssertNotNil(timing.itemReady(generation: next, at: 21))
        XCTAssertNil(timing.progress(generation: next, at: 21, position: 30, isPlaying: true))
        XCTAssertNotNil(timing.progress(generation: next, at: 21, position: 30.1, isPlaying: true))
    }

    func testPauseStaleCallbacksAndInvalidClocksDoNotConsumeEvents() {
        let token = UUID()
        var timing = AppleMusicStartupTiming()
        timing.begin(generation: token, at: 10, position: 0)
        XCTAssertNil(timing.progress(generation: token, at: 11, position: 1, isPlaying: false))
        XCTAssertNil(timing.progress(generation: UUID(), at: 11, position: 1, isPlaying: true))
        for bad in [Double.nan, .infinity, -.infinity] {
            XCTAssertNil(timing.itemReady(generation: token, at: bad))
            XCTAssertNil(timing.progress(generation: token, at: 11, position: bad, isPlaying: true))
        }
        XCTAssertNil(timing.itemReady(generation: token, at: 9))
        XCTAssertNotNil(timing.itemReady(generation: token, at: 11))
        XCTAssertNotNil(timing.progress(generation: token, at: 11, position: 1, isPlaying: true))
        timing.begin(generation: nil, at: 12, position: 0)
        XCTAssertNil(timing.itemReady(generation: token, at: 13))
        timing.begin(generation: token, at: .nan, position: 0)
        XCTAssertNil(timing.itemReady(generation: token, at: 13))
    }
}
