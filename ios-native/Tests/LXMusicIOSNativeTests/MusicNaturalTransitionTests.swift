import XCTest
@testable import LXMusicIOSNative

@MainActor
final class MusicNaturalTransitionTests: XCTestCase {
    private let song = CatalogItem(site: .tx, kind: .song, key: "next", title: "Next")
    private let resource = MusicPlaybackResource(url: URL(string: "https://media.example/next.mp3")!, quality: "320k")

    private func context(quality: String = "320k", ids: [String] = ["current", "next"],
                         sources: [UUID] = [], mode: MusicPlayMode = .list, rate: Double = 1) -> MusicTransitionContext {
        MusicTransitionContext(currentID: "current", queueIDs: ids, quality: quality, sourceIDs: sources, mode: mode, rate: rate)
    }

    func testPreparationWindowUsesWallClockTimeAndRejectsUnknownDuration() {
        XCTAssertTrue(MusicTransitionContext.shouldPrepare(position: 70, duration: 100, rate: 1))
        XCTAssertFalse(MusicTransitionContext.shouldPrepare(position: 69, duration: 100, rate: 1))
        XCTAssertTrue(MusicTransitionContext.shouldPrepare(position: 40, duration: 100, rate: 2))
        for duration in [0, -1, Double.nan, .infinity] {
            XCTAssertFalse(MusicTransitionContext.shouldPrepare(position: 0, duration: duration, rate: 1))
        }
        XCTAssertFalse(MusicTransitionContext.shouldPrepare(position: 100, duration: 100, rate: 1))
        XCTAssertFalse(MusicTransitionContext.shouldPrepare(position: 90, duration: 100, rate: 0))
    }

    func testRepeatedProgressKeepsOneRequestAndSameRandomTarget() async {
        let preparation = MusicNaturalTransition()
        var calls = 0
        let ready = expectation(description: "Prepared once")
        let key = context(mode: .random)
        preparation.prepare(context: key, target: song, resolve: { calls += 1; return self.resource }, ready: { _ in ready.fulfill() })
        preparation.prepare(context: key, target: CatalogItem(site: .kw, kind: .song, key: "other", title: "Other"),
                            resolve: { calls += 1; return self.resource }, ready: { _ in XCTFail("Duplicate preparation") })
        await fulfillment(of: [ready], timeout: 1)
        XCTAssertEqual(preparation.target?.id, song.id)
        let task = preparation.take(context: key, targetID: song.id)
        let resolved = await task?.value
        XCTAssertEqual(resolved?.url, resource.url)
        XCTAssertEqual(calls, 1)
        XCTAssertNil(preparation.take(context: key, targetID: song.id))
    }

    func testTakingInFlightRequestReusesItWithoutLatePrebufferCallback() async {
        let preparation = MusicNaturalTransition()
        let started = expectation(description: "Request started")
        var continuation: CheckedContinuation<MusicPlaybackResource, Never>?
        var callbacks = 0
        let key = context()
        preparation.prepare(context: key, target: song, resolve: {
            await withCheckedContinuation { continuation = $0; started.fulfill() }
        }, ready: { _ in callbacks += 1 })
        await fulfillment(of: [started], timeout: 1)
        let task = preparation.take(context: key, targetID: song.id)
        continuation?.resume(returning: resource)
        let resolved = await task?.value
        XCTAssertEqual(resolved?.url, resource.url)
        XCTAssertEqual(callbacks, 0)
    }

    func testCancellationRejectsLateResult() async {
        let preparation = MusicNaturalTransition()
        let started = expectation(description: "Started")
        let late = expectation(description: "No stale callback")
        late.isInverted = true
        var continuation: CheckedContinuation<MusicPlaybackResource, Never>?
        preparation.prepare(context: context(), target: song, resolve: {
            await withCheckedContinuation { continuation = $0; started.fulfill() }
        }, ready: { _ in late.fulfill() })
        await fulfillment(of: [started], timeout: 1)
        preparation.cancel()
        continuation?.resume(returning: resource)
        await fulfillment(of: [late], timeout: 0.05)
        XCTAssertNil(preparation.target)
    }

    func testChangedQueueQualitySourceModeOrRateCannotConsumeOldPreparation() {
        for changed in [context(quality: "flac"), context(ids: ["next", "current"]), context(sources: [UUID()]),
                        context(mode: .none), context(rate: 2)] {
            let preparation = MusicNaturalTransition()
            preparation.prepare(context: context(), target: song, resolve: { self.resource }, ready: { _ in XCTFail("Stale request") })
            XCTAssertNil(preparation.take(context: changed, targetID: song.id))
            XCTAssertNil(preparation.context)
        }
    }

    func testFailureReturnsNilForNormalPlaybackFallback() async {
        let preparation = MusicNaturalTransition()
        let key = context()
        preparation.prepare(context: key, target: song, resolve: { throw URLError(.timedOut) }, ready: { _ in XCTFail("Failed request") })
        let task = preparation.take(context: key, targetID: song.id)
        let value = await task?.value
        XCTAssertNil(value)
    }
}
