import XCTest
@testable import LXMusicIOSNative

@MainActor
final class MusicDownloadManagerTests: XCTestCase {
    @MainActor private final class Transfers {
        var started: [String] = []
        var pending: CheckedContinuation<Void, Error>?
        var progress: MusicDownloadManager.Progress?
        var active = 0
        var peak = 0

        func run(_ item: CatalogItem, quality: String, progress: @escaping MusicDownloadManager.Progress) async throws {
            started.append("\(item.key):\(quality)")
            self.progress = progress
            active += 1
            peak = max(peak, active)
            defer { active -= 1 }
            try await withCheckedThrowingContinuation { pending = $0 }
        }

        func finish(_ result: Result<Void, Error> = .success(())) {
            let continuation = pending
            pending = nil
            continuation?.resume(with: result)
        }
    }

    private func song(_ key: String) -> CatalogItem { .init(site: .tx, kind: .song, key: key, title: key) }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<1000 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("Download state did not settle")
        throw CancellationError()
    }

    func testSerialQueueDeduplicatesSameQualityAndPublishesProgress() async throws {
        let transfers = Transfers()
        let queue = MusicDownloadManager { item, quality, progress in try await transfers.run(item, quality: quality, progress: progress) }
        let first = queue.enqueue(song("a"), quality: "128k")
        XCTAssertEqual(queue.enqueue(song("a"), quality: "128k"), first)
        let upgraded = queue.enqueue(song("a"), quality: "flac")
        XCTAssertNotEqual(upgraded, first)
        let second = queue.enqueue(song("b"), quality: "320k")
        try await waitUntil { transfers.started.count == 1 }
        transfers.progress?(40, 100)
        XCTAssertEqual(queue.jobs[0].fraction, 0.4)
        transfers.finish()
        try await queue.wait(for: first)
        try await waitUntil { transfers.started.count == 2 }
        transfers.finish()
        try await queue.wait(for: upgraded)
        try await waitUntil { transfers.started.count == 3 }
        transfers.finish()
        try await queue.wait(for: second)
        XCTAssertEqual(transfers.started, ["a:128k", "a:flac", "b:320k"])
        XCTAssertEqual(transfers.peak, 1)
        XCTAssertTrue(queue.jobs.allSatisfy { $0.state == .completed })
    }

    func testPauseAndResumeWaitForCancelledTransferToDrain() async throws {
        let transfers = Transfers()
        let queue = MusicDownloadManager { item, quality, progress in try await transfers.run(item, quality: quality, progress: progress) }
        let first = queue.enqueue(song("a"), quality: "128k")
        let second = queue.enqueue(song("b"), quality: "128k")
        try await waitUntil { transfers.pending != nil }
        let staleProgress = transfers.progress
        queue.pause(first)
        XCTAssertEqual(queue.jobs[0].state, .paused)
        queue.retry(first)
        XCTAssertEqual(queue.jobs[0].state, .queued)
        staleProgress?(90, 100)
        XCTAssertEqual(queue.jobs[0].received, 0)
        XCTAssertEqual(transfers.started.count, 1)
        transfers.finish(.failure(CancellationError()))
        try await waitUntil { transfers.started.count == 2 }
        staleProgress?(99, 100)
        XCTAssertEqual(queue.jobs[0].received, 0)
        transfers.finish()
        try await queue.wait(for: first)
        try await waitUntil { transfers.started.count == 3 }
        transfers.finish()
        try await queue.wait(for: second)
        XCTAssertEqual(transfers.peak, 1)
        XCTAssertEqual(queue.jobs.map(\.state), [.completed, .completed])
    }

    func testCancelQueuedAndActiveJobsAndRetryFailure() async throws {
        let transfers = Transfers()
        let queue = MusicDownloadManager { item, quality, progress in try await transfers.run(item, quality: quality, progress: progress) }
        let first = queue.enqueue(song("a"), quality: "128k")
        let second = queue.enqueue(song("b"), quality: "128k")
        try await waitUntil { transfers.pending != nil }
        queue.cancel(second)
        queue.cancel(first)
        XCTAssertTrue(queue.isBusy(itemIDs: [song("a").id]))
        do { try await queue.wait(for: first); XCTFail("Expected cancellation") } catch is CancellationError {} catch { XCTFail("\(error)") }
        transfers.finish(.failure(CancellationError()))
        try await waitUntil { queue.activeID == nil }
        XCTAssertFalse(queue.isBusy(itemIDs: [song("a").id]))
        XCTAssertEqual(transfers.started.count, 1)
        queue.retry(first)
        try await waitUntil { transfers.started.count == 2 }
        transfers.finish(.failure(MusicScriptError("断网")))
        do { try await queue.wait(for: first); XCTFail("Expected failure") } catch {}
        XCTAssertEqual(queue.jobs[0].state, .failed)
        XCTAssertNotNil(queue.jobs[0].error)
        queue.retry(first)
        try await waitUntil { transfers.started.count == 3 }
        transfers.finish()
        try await queue.wait(for: first)
        queue.clearFinished()
        XCTAssertTrue(queue.jobs.isEmpty)
    }

    func testCancellingWaiterCancelsTransfer() async throws {
        let queue = MusicDownloadManager { _, _, _ in try await Task.sleep(nanoseconds: 60_000_000_000) }
        let id = queue.enqueue(song("a"), quality: "128k")
        let waiter = Task { try await queue.wait(for: id) }
        await Task.yield()
        waiter.cancel()
        do { try await waiter.value; XCTFail("Expected cancellation") } catch {}
        try await waitUntil { queue.activeID == nil }
        XCTAssertEqual(queue.jobs[0].state, .cancelled)
    }
}
