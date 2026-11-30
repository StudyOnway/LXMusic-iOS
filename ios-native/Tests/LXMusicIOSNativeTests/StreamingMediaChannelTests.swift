import Foundation
import XCTest

@testable import LXMusicIOSNative

// T3 流式媒体通道：注册白名单（受控缓存目录）、不透明代理 URL（C-001）、
// 增长文件读取、Range/顺序供给语义与播放路由/水位策略。
final class StreamingMediaChannelTests: XCTestCase, @unchecked Sendable {

    // MARK: - 供给收集器

    private final class DataSink: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var sizes: [Int] = []
        func push(_ chunk: Data) {
            lock.lock(); data.append(chunk); sizes.append(chunk.count); lock.unlock()
        }
        var all: Data { lock.lock(); defer { lock.unlock() }; return data }
        var chunkSizes: [Int] { lock.lock(); defer { lock.unlock() }; return sizes }
    }

    // MARK: - 受控目录脚手架（host 单测使用真实 Caches/LXAppleAudio）

    private static let sessionDirectory = StreamingMediaChannel.controlledCacheRoot()
        .appendingPathComponent("t3-tests", isDirectory: true)

    private static func sessionURL(_ name: String) -> URL {
        sessionDirectory.appendingPathComponent(name)
    }

    private static func prepareSession() throws {
        try FileManager.default.createDirectory(at: sessionDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: Self.sessionDirectory)
        super.tearDown()
    }

    private static func pseudorandom(_ count: Int) -> Data {
        var state: UInt64 = 0x2026_1129_07F4_AC15
        return Data((0..<count).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return UInt8(truncatingIfNeeded: state >> 33)
        })
    }

    private static func append(_ data: Data, to url: URL) {
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }

    // MARK: - 注册白名单（C-001：通道只服务 Caches/LXAppleAudio/<会话>/ 内的文件）

    func testRegistrationRejectsFilesOutsideControlledCacheLayout() throws {
        try Self.prepareSession()
        let outside = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("audio.m4a")
        XCTAssertNil(StreamingMediaChannel.register(file: outside))
        let caches = StreamingMediaChannel.controlledCacheRoot().deletingLastPathComponent()
        XCTAssertNil(StreamingMediaChannel.register(file: caches.appendingPathComponent("audio.m4a")))
        // 根目录直下与两层嵌套都不构成 <会话>/<文件> 布局
        let root = StreamingMediaChannel.controlledCacheRoot()
        XCTAssertNil(StreamingMediaChannel.register(file: root.appendingPathComponent("audio.m4a")))
        XCTAssertNil(StreamingMediaChannel.register(file: Self.sessionDirectory
            .appendingPathComponent("nested", isDirectory: true).appendingPathComponent("audio.m4a")))
    }

    func testProxyURLHidesRealPathAndRoundTripsThroughRegistry() throws {
        try Self.prepareSession()
        let file = Self.sessionURL("stream-a.partial")
        try Data([0]).write(to: file)
        let proxy = try XCTUnwrap(StreamingMediaChannel.register(file: file))
        XCTAssertEqual(proxy.scheme?.lowercased(), StreamingMediaChannel.scheme)
        // C-001：宿主为不透明 token，URL 不得出现真实路径片段
        let text = proxy.absoluteString
        XCTAssertFalse(text.contains("LXAppleAudio"))
        XCTAssertFalse(text.contains("t3-tests"))
        XCTAssertFalse(text.contains(file.lastPathComponent))
        XCTAssertEqual(proxy.host?.count, UUID().uuidString.count)
        XCTAssertEqual(StreamingMediaChannel.fileURL(for: proxy), file.standardizedFileURL)
        // 重复注册同一文件复用同一 token（代理 URL 稳定）
        XCTAssertEqual(StreamingMediaChannel.proxyURL(for: file), proxy)
    }

    // MARK: - 播放路由与水位

    func testPlaybackRouteServesRegisteredStreamingFilesThroughChannel() throws {
        try Self.prepareSession()
        let file = Self.sessionURL("stream-b.partial")
        try Data([0]).write(to: file)
        XCTAssertEqual(PlaybackStreamRoute.resolve(file), .direct(file))
        XCTAssertEqual(PlaybackStreamRoute.resolve(file).forwardBufferDuration, 0)
        let format = PlaybackAudioDiagnostics(codec: "ALAC", sampleRate: 96000, bitDepth: 24)
        let proxy = try XCTUnwrap(StreamingMediaChannel.register(file: file, format: format))
        XCTAssertEqual(StreamingMediaChannel.startupFormat(for: proxy), format)
        XCTAssertEqual(PlaybackStreamRoute.resolve(file), .proxied(proxy))
        // T4：播放链路直接传入通道代理 URL 时同样按通道路由（45s 水位）
        XCTAssertEqual(PlaybackStreamRoute.resolve(proxy), .proxied(proxy))
        XCTAssertEqual(PlaybackStreamRoute.resolve(proxy).startupBufferDuration, 1)
        let watermark = PlaybackStreamRoute.resolve(file).forwardBufferDuration
        XCTAssertEqual(watermark, StreamingMediaChannel.streamingForwardBufferDuration)
        XCTAssertTrue((30.0...60.0).contains(watermark))
        // 远程 URL 保持既有直连行为与 10s 水位
        let remote = try XCTUnwrap(URL(string: "https://example.com/song.m3u8"))
        XCTAssertEqual(PlaybackStreamRoute.resolve(remote), .direct(remote))
        XCTAssertEqual(PlaybackStreamRoute.resolve(remote).startupBufferDuration, StreamingMediaChannel.remoteForwardBufferDuration)
        XCTAssertEqual(PlaybackStreamRoute.resolve(remote).forwardBufferDuration,
                       StreamingMediaChannel.remoteForwardBufferDuration)
    }

    // MARK: - 增长文件读取

    func testGrowingFileSourceReportsSizeAndReadsAvailableRanges() throws {
        try Self.prepareSession()
        let file = Self.sessionURL("source.partial")
        let data = Self.pseudorandom(10)
        try data.write(to: file)
        let source = GrowingFileByteSource(url: file)
        XCTAssertEqual(source.availableByteCount(), 10)
        XCTAssertEqual(source.read(offset: 0, maxLength: 10), data)
        XCTAssertEqual(source.read(offset: 2, maxLength: 4), data.subdata(in: 2..<6))
        // 短读：请求超出当前长度时返回现有部分（增长等待由 serveBytes 负责）
        XCTAssertEqual(source.read(offset: 6, maxLength: 8), data.subdata(in: 6..<10))
        try FileManager.default.removeItem(at: file)
        XCTAssertNil(source.availableByteCount())
        XCTAssertNil(source.read(offset: 0, maxLength: 4))
    }

    // MARK: - Range/顺序供给语义

    func testServeBytesDeliversFullyAvailableRangeInOrder() async throws {
        try Self.prepareSession()
        let file = Self.sessionURL("serve-a.partial")
        let data = Self.pseudorandom(64)
        try data.write(to: file)
        let sink = DataSink()
        let outcome = await StreamingMediaChannel.serveBytes(
            offset: 0, length: 64, source: GrowingFileByteSource(url: file),
            deliver: { sink.push($0) }, isCancelled: { false })
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(sink.all, data)
        // Range 起点：offset 16 起 32 字节
        let ranged = DataSink()
        let rangedOutcome = await StreamingMediaChannel.serveBytes(
            offset: 16, length: 32, source: GrowingFileByteSource(url: file),
            deliver: { ranged.push($0) }, isCancelled: { false })
        XCTAssertEqual(rangedOutcome, .completed)
        XCTAssertEqual(ranged.all, data.subdata(in: 16..<48))
    }

    func testServeBytesWaitsForGrowthAndReturnsBytesInOrder() async throws {
        try Self.prepareSession()
        let file = Self.sessionURL("serve-b.partial")
        try Data([1, 2, 3, 4]).write(to: file)
        // 流式落盘进行中：读到当前 EOF 属正常态，等待增长后按序补齐
        let appender = Task.detached(priority: .userInitiated) {
            try? await Task.sleep(nanoseconds: 120_000_000)
            Self.append(Data([5, 6, 7, 8]), to: file)
            try? await Task.sleep(nanoseconds: 120_000_000)
            Self.append(Data([9, 10, 11, 12]), to: file)
        }
        let sink = DataSink()
        let outcome = await StreamingMediaChannel.serveBytes(
            offset: 0, length: 12, source: GrowingFileByteSource(url: file),
            deliver: { sink.push($0) }, isCancelled: { false })
        _ = await appender.result
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(sink.all, Data([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]))
    }

    func testServeBytesReportsFileGoneWhenFileRemoved() async throws {
        try Self.prepareSession()
        let file = Self.sessionURL("serve-c.partial")
        try Data([1, 2, 3, 4]).write(to: file)
        // T2 失败/取消会删除输出文件：等待中的读取必须终止为 fileGone
        let remover = Task.detached(priority: .userInitiated) {
            try? await Task.sleep(nanoseconds: 120_000_000)
            try? FileManager.default.removeItem(at: file)
        }
        let sink = DataSink()
        let outcome = await StreamingMediaChannel.serveBytes(
            offset: 8, length: 4, source: GrowingFileByteSource(url: file),
            deliver: { sink.push($0) }, isCancelled: { false })
        _ = await remover.result
        XCTAssertEqual(outcome, .fileGone)
        XCTAssertEqual(sink.all, Data())
    }

    func testServeBytesStopsWhenCancelled() async throws {
        try Self.prepareSession()
        let file = Self.sessionURL("serve-d.partial")
        try Data([1, 2, 3, 4]).write(to: file)
        let sink = DataSink()
        let outcome = await StreamingMediaChannel.serveBytes(
            offset: 8, length: 4, source: GrowingFileByteSource(url: file),
            deliver: { sink.push($0) }, isCancelled: { true })
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(sink.all, Data())
    }

    func testGrowingReadWaitsUntilProducerCompletesThenFinishesAtRealEOF() async throws {
        try Self.prepareSession()
        let file = Self.sessionURL("finish-growing.partial")
        try Data([1, 2]).write(to: file)
        defer { StreamingMediaChannel.unregister(file: file) }
        let sink = DataSink()
        let reader = Task {
            await StreamingMediaChannel.serveBytes(offset: 0, length: Int.max,
                source: GrowingFileByteSource(url: file), deliver: { sink.push($0) },
                isCancelled: { false }, pollNanos: 1_000_000)
        }
        let timeout = Task { try await Task.sleep(nanoseconds: 1_000_000_000); reader.cancel() }
        defer { timeout.cancel() }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(sink.all, Data([1, 2]))
        XCTAssertNil(StreamingMediaChannel.completedLength(for: file))
        Self.append(Data([3, 4]), to: file)
        StreamingMediaChannel.complete(file: file)
        let outcome = await reader.value
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(sink.all, Data([1, 2, 3, 4]))
        XCTAssertEqual(StreamingMediaChannel.completedLength(for: file), 4)
    }

    func testCompletedFileFinishesRequestsAtAndPastEOFWithoutWaiting() async throws {
        try Self.prepareSession()
        let file = Self.sessionURL("finished.partial")
        let bytes = Data([1, 2, 3, 4])
        try bytes.write(to: file)
        StreamingMediaChannel.complete(file: file)
        let proxy = try XCTUnwrap(StreamingMediaChannel.register(file: file))
        defer { StreamingMediaChannel.unregister(file: file) }
        XCTAssertEqual(StreamingMediaChannel.completedLength(for: file), 4,
                       "Fast producer completion must survive later registration")
        for offset: Int64 in [0, 2, 4, 9] {
            let sink = DataSink()
            let reader = Task {
                await StreamingMediaChannel.serveBytes(offset: offset, length: Int.max,
                    source: GrowingFileByteSource(url: file), deliver: { sink.push($0) },
                    isCancelled: { false }, pollNanos: 1_000_000)
            }
            let timeout = Task { try await Task.sleep(nanoseconds: 1_000_000_000); reader.cancel() }
            let outcome = await reader.value
            timeout.cancel()
            XCTAssertEqual(outcome, .completed)
            XCTAssertEqual(sink.all, offset < 4 ? Data(bytes.dropFirst(Int(offset))) : Data())
        }
        StreamingMediaChannel.unregister(file: file)
        XCTAssertNil(StreamingMediaChannel.fileURL(for: proxy))
        XCTAssertNil(StreamingMediaChannel.completedLength(for: file))
    }

    func testTaskCancellationStopsReadWaitingForGrowth() async throws {
        try Self.prepareSession()
        let file = Self.sessionURL("cancel-growing.partial")
        try Data([1]).write(to: file)
        let reader = Task {
            await StreamingMediaChannel.serveBytes(offset: 1, length: 10,
                source: GrowingFileByteSource(url: file), deliver: { _ in XCTFail("No data expected") },
                isCancelled: { false }, pollNanos: 1_000_000)
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        reader.cancel()
        let outcome = await reader.value
        XCTAssertEqual(outcome, .cancelled)
    }

    func testInvalidRangesFailWithoutTrappingOrDelivering() async {
        let source = GrowingFileByteSource(url: Self.sessionURL("invalid.partial"))
        for (offset, length) in [(Int64(-1), 1), (Int64(0), -1)] {
            let outcome = await StreamingMediaChannel.serveBytes(offset: offset, length: length,
                source: source, deliver: { _ in XCTFail("Invalid range must not deliver data") },
                isCancelled: { false })
            XCTAssertEqual(outcome, .invalidRange)
        }
    }

    func testServeBytesCompletesEmptyRequestWithoutDelivering() async throws {
        try Self.prepareSession()
        let file = Self.sessionURL("serve-e.partial")
        try Data([1]).write(to: file)
        let sink = DataSink()
        let outcome = await StreamingMediaChannel.serveBytes(
            offset: 0, length: 0, source: GrowingFileByteSource(url: file),
            deliver: { sink.push($0) }, isCancelled: { false })
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(sink.chunkSizes, [])
    }

    func testServeBytesChunksLargeRangesWithinLimit() async throws {
        try Self.prepareSession()
        let file = Self.sessionURL("serve-f.partial")
        let data = Self.pseudorandom(2 * StreamingMediaChannel.maxChunkSize + 512 * 1024)
        try data.write(to: file)
        let sink = DataSink()
        let outcome = await StreamingMediaChannel.serveBytes(
            offset: 0, length: data.count, source: GrowingFileByteSource(url: file),
            deliver: { sink.push($0) }, isCancelled: { false })
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(sink.all, data)
        XCTAssertEqual(sink.chunkSizes,
                       [StreamingMediaChannel.maxChunkSize, StreamingMediaChannel.maxChunkSize, 512 * 1024])
    }

    // MARK: - 名义总长（流式输出总长下载完成前不可知）

    func testNominalContentLengthCoversAnySessionFile() {
        XCTAssertGreaterThanOrEqual(StreamingMediaChannel.nominalContentLength,
                                    Int64(2 * 1024 * 1024 * 1024))
        XCTAssertGreaterThan(StreamingMediaChannel.maxChunkSize, 0)
        XCTAssertGreaterThan(StreamingMediaChannel.growthPollNanos, 0)
    }
}
