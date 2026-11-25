import XCTest
@testable import LXMusicIOSNative

final class BridgeLifecycleTests: XCTestCase {
    func testNewGenerationInvalidatesOlderRequest() {
        let now = Date(timeIntervalSince1970: 100)
        var book = BridgeRequestBook()
        let first = book.begin(channel: "search", timeout: 30, now: now)
        let second = book.begin(channel: "search", timeout: 30, now: now)

        XCTAssertFalse(book.isCurrent(first.token, now: now))
        XCTAssertTrue(book.isCurrent(second.token, now: now))
        XCTAssertFalse(book.finish(first.token, now: now))
        XCTAssertTrue(book.finish(second.token, now: now))
    }

    func testTimeoutAndCancellationAreDeterministic() {
        let now = Date(timeIntervalSince1970: 100)
        var book = BridgeRequestBook()
        let timed = book.begin(channel: "download", timeout: 5, now: now)
        let cancelled = book.begin(channel: "sync", timeout: 30, now: now)

        XCTAssertEqual(book.cancel(channel: "sync"), cancelled.token)
        XCTAssertEqual(book.expire(now: now.addingTimeInterval(6)), [timed.token])
        XCTAssertFalse(book.isCurrent(timed.token, now: now.addingTimeInterval(6)))
    }

    func testExpiredRequestCanBeFinishedExactlyOnceWithoutAcceptingLateResponse() {
        let now = Date(timeIntervalSince1970: 100)
        var book = BridgeRequestBook()
        let request = book.begin(channel: "search", timeout: 1, now: now)
        let later = now.addingTimeInterval(2)
        XCTAssertFalse(book.isCurrent(request.token, now: later))
        XCTAssertTrue(book.finish(request.token, now: later))
        XCTAssertFalse(book.finish(request.token, now: later))
        XCTAssertTrue(book.expire(now: later).isEmpty)
    }

    func testSubscriptionsCloseWithoutLeaking() {
        var book = BridgeSubscriptionBook()
        let playback = book.open(event: .playbackChanged)
        _ = book.open(event: .queueChanged)

        XCTAssertEqual(book.count, 2)
        XCTAssertNotNil(book.close(playback.id))
        XCTAssertEqual(book.closeAll().count, 1)
        XCTAssertEqual(book.count, 0)
    }
}
