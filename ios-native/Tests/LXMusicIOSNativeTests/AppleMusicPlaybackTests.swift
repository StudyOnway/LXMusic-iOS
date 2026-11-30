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
        { _, _, quality, destination, _ in
            await counter.begin()
            try await Task.sleep(nanoseconds: delay)
            let fixture = AppleMusicPreparationTests.fixture()
            try fixture.media.write(to: destination)
            return .init(url: destination, quality: quality)
        }
    }
    /// 下载入库闭包（T6）：真实 AppleMusicPreparation（非流式路径）+ 合成媒体，产出传统 M4A。
    /// 音质固定为合成媒体声明的 320k（合成 codec 与请求档无关，仅验证整文件准备语义）。
    private func downloadFixture() throws -> AppleMusicPlayback.DownloadPrepare {
        let fixture = AppleMusicPreparationTests.fixture()
        let media = fixture.media, manifest = fixture.manifest
        let listURL = URL(string: "https://media.example/list.m3u8")!
        return { _, _, _, destination in
            try await AppleMusicPreparation.prepare(url: listURL, quality: "320k", destination: destination,
                load: { _, range, _ in range.map { Data(media[$0]) } ?? manifest },
                makeDecryptor: { _ in { Data($0.map { $0 ^ 0xff }) } })
            return .init(url: destination, quality: "320k")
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
        let playback = AppleMusicPlayback(directory: root.appendingPathComponent("cache"), prepare: fixture(counter),
                                          prepareDownload: try downloadFixture())
        let host = ScriptTestHost(); host.site = "am"; host.qualities = ["flac"]
        host.sent = { _, _ in XCTFail("Native Apple media should not lose fields through script musicUrl") }
        let store = MusicScriptStore(file: root.appendingPathComponent("scripts.json"), applePlayback: playback) { host }
        try await store.enable(script)
        let item = CatalogItem(site: .am, kind: .song, key: "123", title: "Synthetic")
        let result = try await store.musicURLInfo(for: item, quality: "flac")
        XCTAssertTrue(AppleMusicPlayback.contains(result.url))
        XCTAssertEqual(result.source.id, script.id)
        // T6：下载意图走独立整文件准备，返回已登记的传统 M4A 成品文件（与播放资源各自独立）
        let downloadURL = try await store.musicURL(for: item, quality: "flac")
        XCTAssertTrue(downloadURL.isFileURL)
        XCTAssertTrue(AppleMusicPlayback.contains(downloadURL))
        XCTAssertNotEqual(downloadURL.standardizedFileURL, result.url.standardizedFileURL)
        playback.invalidate()
        let task = Task { try await store.musicURLInfo(for: item, quality: "flac") }
        try await Task.sleep(nanoseconds: 10_000_000)
        try store.disable(script.id)
        do { _ = try await task.value; XCTFail() } catch { XCTAssertTrue(error is CancellationError) }
    }
}
