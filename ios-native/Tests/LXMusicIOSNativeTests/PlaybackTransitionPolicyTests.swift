import XCTest
@testable import LXMusicIOSNative

final class PlaybackTransitionPolicyTests: XCTestCase {
    func testEffectiveEndNeverExceedsFileAndUnknownDurationCannotTriggerEarlyTransition() {
        XCTAssertEqual(PlaybackTransitionPolicy.end(duration: 30, silenceEnd: 28), 28)
        XCTAssertEqual(PlaybackTransitionPolicy.end(duration: 30, silenceEnd: 99), 30)
        XCTAssertEqual(PlaybackTransitionPolicy.end(duration: 30, silenceEnd: .nan), 30)
        for value in [0, -1, Double.nan, .infinity] {
            XCTAssertNil(PlaybackTransitionPolicy.end(duration: value, silenceEnd: 28))
        }
    }

    func testOverlapPreservesShortTrackContentAndRejectsUnusableNextTrack() {
        XCTAssertEqual(PlaybackTransitionPolicy.overlap(requested: 3, currentEnd: 180, nextStart: 1, nextEnd: 181), 3)
        XCTAssertEqual(PlaybackTransitionPolicy.overlap(requested: 8, currentEnd: 4, nextStart: 0, nextEnd: 180), 2)
        XCTAssertEqual(PlaybackTransitionPolicy.overlap(requested: 8, currentEnd: 180, nextStart: 2, nextEnd: 4), 1)
        for end in [0, 2, Double.nan, .infinity] {
            XCTAssertEqual(PlaybackTransitionPolicy.overlap(requested: 3, currentEnd: 180, nextStart: 2, nextEnd: end), 0)
        }
        XCTAssertEqual(PlaybackTransitionPolicy.overlap(requested: .nan, currentEnd: 180, nextStart: 0, nextEnd: 180), 0)
    }

    func testFadeIsBoundedAndDoesNotAmplifyCorrelatedAudio() {
        for elapsed in [-1.0, 0, 0.5, 1, 2, 3, 4] {
            let gains = PlaybackTransitionPolicy.gains(elapsed: elapsed, duration: 3)
            XCTAssertEqual(gains.outgoing + gains.incoming, 1, accuracy: 0.00001)
            XCTAssertTrue((0...1).contains(gains.outgoing))
            XCTAssertTrue((0...1).contains(gains.incoming))
        }
        XCTAssertEqual(PlaybackTransitionPolicy.gains(elapsed: 0, duration: 3).outgoing, 1)
        XCTAssertEqual(PlaybackTransitionPolicy.gains(elapsed: 3, duration: 3).incoming, 1)
        XCTAssertEqual(PlaybackTransitionPolicy.gains(elapsed: .nan, duration: 3).outgoing, 1)
    }
}
