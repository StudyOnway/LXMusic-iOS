import XCTest
@testable import LXMusicIOSNative

private actor ApplePreparationCounter {
    var calls = 0
    func begin() { calls += 1 }
    func count() -> Int { calls }
}

@MainActor final class AppleMusicPlaybackTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func fixture(_ counter: ApplePreparationCounter, delay: UInt64 = 50_000_000) -> AppleMusicPlayback.Prepare {
        { _, _, quality, destination in
            await counter.begin()
            try await Task.sleep(nanoseconds: delay)
            let fixture = AppleMusicPreparationTests.fixture()
            try fixture.media.write(to: destination)
            return .init(url: destination, quality: quality)
        }
    }
    private func awaitStart(_ counter: ApplePreparationCounter) async throws {
        for _ in 0..<100 {
            if await counter.count() > 0 { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("Preparation did not start")
    }

    func testConcurrentRequestsShareWorkAndOneCancellationPreservesOther() async throws {
        let root = try directory(), counter = ApplePreparationCounter(), script = try AppleMusicBackendTests.script()
        let backend = try XCTUnwrap(AppleMusicBackend(script: script))
        let playback = AppleMusicPlayback(directory: root, prepare: fixture(counter))
        let first = Task { try await playback.resolve(script: script, songID: "123", quality: "flac", backend: backend) }
        let second = Task { try await playback.resolve(script: script, songID: "123", quality: "flac", backend: backend) }
        try await awaitStart(counter)
        first.cancel()
        do { _ = try await first.value; XCTFail() } catch { XCTAssertTrue(error is CancellationError) }
        let result = try await second.value
        XCTAssertTrue(AppleMusicPlayback.contains(result.url))
        let again = try await playback.resolve(script: script, songID: "123", quality: "flac", backend: backend)
        XCTAssertEqual(again.url, result.url)
        let count = await counter.count(); XCTAssertEqual(count, 1)
        playback.invalidate()
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.url.path), "Clearing lookup must retain a playing file")
        XCTAssertNil(MusicStreamShare(name: "Song", singer: "Singer", url: result.url))
    }

    func testSourceInvalidationCancelsPreparationAndRemovesTemporaryFiles() async throws {
        let root = try directory(), counter = ApplePreparationCounter(), script = try AppleMusicBackendTests.script()
        let backend = try XCTUnwrap(AppleMusicBackend(script: script))
        let playback = AppleMusicPlayback(directory: root, prepare: fixture(counter, delay: 5_000_000_000))
        let task = Task { try await playback.resolve(script: script, songID: "123", quality: "flac", backend: backend) }
        try await awaitStart(counter)
        playback.invalidate(sourceID: script.id)
        do { _ = try await task.value; XCTFail() } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testCompletedResourcesCopyIntoLibraryButArbitraryFilesCannot() async throws {
        let root = try directory(), script = try AppleMusicBackendTests.script(), counter = ApplePreparationCounter()
        let backend = try XCTUnwrap(AppleMusicBackend(script: script))
        let playback = AppleMusicPlayback(directory: root.appendingPathComponent("cache"), prepare: fixture(counter))
        let resource = try await playback.resolve(script: script, songID: "123", quality: "flac", backend: backend)
        let library = MusicLibraryStore(directory: root.appendingPathComponent("library"))
        let item = CatalogItem(site: .am, kind: .song, key: "123", title: "Synthetic")
        try await library.download(item, from: resource.url, quality: "flac")
        let stored = try XCTUnwrap(library.localURL(for: item, quality: "flac"))
        XCTAssertNotEqual(stored, resource.url)
        XCTAssertEqual(try Data(contentsOf: stored), try Data(contentsOf: resource.url))
        let arbitrary = root.appendingPathComponent("untrusted.m4a")
        try Data(contentsOf: resource.url).write(to: arbitrary)
        do { try await library.download(item, from: arbitrary, quality: "hires"); XCTFail() }
        catch { XCTAssertTrue(error is MusicLibraryError) }
        XCTAssertEqual(library.localURL(for: item, quality: "flac"), stored)
        XCTAssertThrowsError(try MusicScript.webURL(resource.url.absoluteString))
    }

    func testStoreNativePathBypassesURLOnlyScriptAndRejectsLateDisabledResult() async throws {
        let root = try directory(), script = try AppleMusicBackendTests.script(), counter = ApplePreparationCounter()
        let playback = AppleMusicPlayback(directory: root.appendingPathComponent("cache"), prepare: fixture(counter))
        let host = ScriptTestHost(); host.site = "am"; host.qualities = ["flac"]
        host.sent = { _, _ in XCTFail("Native Apple media should not lose fields through script musicUrl") }
        let store = MusicScriptStore(file: root.appendingPathComponent("scripts.json"), applePlayback: playback) { host }
        try await store.enable(script)
        let item = CatalogItem(site: .am, kind: .song, key: "123", title: "Synthetic")
        let result = try await store.musicURLInfo(for: item, quality: "flac")
        XCTAssertTrue(AppleMusicPlayback.contains(result.url))
        XCTAssertEqual(result.source.id, script.id)
        let downloadURL = try await store.musicURL(for: item, quality: "flac")
        XCTAssertEqual(downloadURL, result.url)
        playback.invalidate()
        let task = Task { try await store.musicURLInfo(for: item, quality: "flac") }
        try await Task.sleep(nanoseconds: 10_000_000)
        try store.disable(script.id)
        do { _ = try await task.value; XCTFail() } catch { XCTAssertTrue(error is CancellationError) }
    }
}
