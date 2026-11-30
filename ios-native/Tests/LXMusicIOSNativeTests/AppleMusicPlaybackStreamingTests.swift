import Foundation
import XCTest
@testable import LXMusicIOSNative

// T4 播放链路切换：合成 load/template 闭包 + 流式引擎驱动的解析语义单测。
// 断言：首分片就绪即返回（返回时整曲未下载完）、整曲流完以真实文件 URL 登记会话缓存、
// 重播命中零网络等待、跳歌取消清理且重播重新起流、并发解析去重、下载路径等待成品文件、
// store 链路对播放发放通道代理 URL。
@MainActor final class AppleMusicPlaybackStreamingTests: XCTestCase {
    // MARK: - 并发脚手架

    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var released = false
        func open() { lock.lock(); released = true; lock.unlock() }
        /// 轮询等待放行；任务取消即返回（供引擎的 checkCancellation 生效）。
        func wait() async {
            var waited = 0.0
            while !isOpen, !Task.isCancelled, waited < 60 {
                try? await Task.sleep(nanoseconds: 10_000_000)
                waited += 0.01
            }
        }
        private var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return released }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.lock(); count += 1; lock.unlock() }
        func value() -> Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    /// 可翻转的故障开关：开启时段下载等待放行后抛错，关闭后返回真实数据（供重试成功）。
    private final class Switch: @unchecked Sendable {
        private let lock = NSLock()
        private var on = true
        func off() { lock.lock(); on = false; lock.unlock() }
        var isOn: Bool { lock.lock(); defer { lock.unlock() }; return on }
    }

    private static func waitUntil(seconds: Double = 10, _ condition: @escaping () -> Bool) async throws {
        var waited = 0.0
        while !condition() {
            guard waited < seconds else { throw AppleMusicMediaError("测试等待超时。") }
            try await Task.sleep(nanoseconds: 10_000_000)
            waited += 0.01
        }
    }

    // MARK: - 受控缓存目录（通道注册要求 Caches/LXAppleAudio/<会话>/ 布局）

    private let session = StreamingMediaChannel.controlledCacheRoot()
        .appendingPathComponent("t4-\(UUID().uuidString)", isDirectory: true)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: session)
    }

    // MARK: - 合成多分片加密媒体（单 key、三段、senc 交替模式）

    private static func u16(_ value: Int) -> Data { Data([UInt8(value >> 8 & 0xff), UInt8(value & 0xff)]) }
    private static func u32(_ value: Int) -> Data { Data((0..<4).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
    private static func box(_ type: String, _ body: Data) -> Data { u32(body.count + 8) + Data(type.utf8) + body }
    private static func full(_ type: String, _ body: Data, flags: Int = 0) -> Data { box(type, u32(flags) + body) }
    private static func fields(_ size: Int, _ fields: [Int: Int]) -> Data {
        var data = Data(repeating: 0, count: size)
        for (offset, value) in fields { data.replaceSubrange(offset..<(offset + 4), with: u32(value)) }
        return data
    }
    private static func cipher(_ length: Int, seed: UInt64) -> Data {
        var state = seed &* 0x9E37_79B9_7F4A_7C15 &+ 0xD1B5_4A32_D192_ED03
        func next() -> UInt8 {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return UInt8(truncatingIfNeeded: state)
        }
        return Data((0..<length).map { _ in next() })
    }
    private static func initializationSegment() -> Data {
        let mvhd = box("mvhd", fields(100, [12: 1000]))
        let tkhd = box("tkhd", fields(84, [12: 1]))
        let mdhd = box("mdhd", fields(24, [12: 48000]))
        let hdlr = box("hdlr", fields(8, [:]) + Data("soun".utf8) + fields(12, [:]))
        let sinf = box("sinf", box("frma", Data("mp4a".utf8)) + box("schi", box("tenc", fields(8, [:]))))
        let enca = box("enca", fields(28, [16: (2 << 16) | 16, 24: 48000 << 16]) + sinf)
        let stsd = full("stsd", u32(1) + enca)
        let minf = box("minf", box("stbl", stsd))
        let trex = full("trex", u32(1) + u32(1) + u32(1024) + u32(16) + u32(0))
        let moov = box("moov", mvhd + box("trak", tkhd + box("mdia", mdhd + hdlr + minf)) + box("mvex", trex))
        return box("ftyp", Data("M4A ".utf8) + u32(0) + Data("M4A isom".utf8)) + moov
    }
    private static func fragment(sequence: Int, sizes: [Int], payload: Data) -> Data {
        var entries = Data()
        var senc = u32(2) + u32(sizes.count)
        for (j, size) in sizes.enumerated() {
            entries += u32(size * 2) + u32(size)
            // 子样本条目为 clear(2) + protected(4)，与引擎的 fragment() 解析一致。
            let pattern = j % 2 == 0 ? (clear: 8, protected: size - 8) : (clear: size, protected: 0)
            senc += u16(1) + u16(pattern.clear) + u32(pattern.protected)
        }
        func moofBox(_ offset: Int) -> Data {
            box("moof", full("mfhd", u32(sequence))
                + box("traf", full("tfhd", u32(1), flags: 0x020000)
                    + full("trun", u32(sizes.count) + u32(offset) + entries, flags: 0x301)
                    + box("senc", senc)))
        }
        let probe = moofBox(0)
        return moofBox(probe.count + 8) + box("mdat", payload)
    }
    private static func synthetic(perSegment: [[Int]]) -> (manifest: Data, media: Data, initializationLength: Int) {
        let initSegment = initializationSegment()
        var media = initSegment
        var manifest = """
        #EXTM3U
        #EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://itunes.apple.com/key-t4",KEYFORMAT="com.apple.streamingkeydelivery"
        #EXT-X-MAP:URI="audio.mp4",BYTERANGE="\(initSegment.count)@0"
        """
        for (index, sizes) in perSegment.enumerated() {
            var payload = Data()
            for (j, size) in sizes.enumerated() { payload += cipher(size, seed: UInt64(index &* 257 &+ j &+ 3)) }
            let fragmentData = fragment(sequence: index + 1, sizes: sizes, payload: payload)
            manifest += "\n#EXTINF:1,\n#EXT-X-BYTERANGE:\(fragmentData.count)@\(media.count)\naudio.mp4"
            media += fragmentData
        }
        manifest += "\n#EXT-X-ENDLIST\n"
        return (Data(manifest.utf8), media, initSegment.count)
    }

    // MARK: - 播放解析闭包：流式引擎 + 门控分段下载（首段即时，其余等放行）

    private func fixture(gate: Gate, downloads: Counter, prepares: Counter) throws -> AppleMusicPlayback.Prepare {
        let synthetic = Self.synthetic(perSegment: [[16, 33, 24], [96, 16, 56], [24, 48, 16]])
        let media = synthetic.media, manifest = synthetic.manifest, initLength = synthetic.initializationLength
        let listURL = URL(string: "https://media.example/list.m3u8")!
        let json = Self.templateJSON(seed: 11)
        return { _, _, quality, destination, signal in
            prepares.add()
            try await AppleMusicStreamingPreparation.prepare(url: listURL, quality: quality, destination: destination,
                load: { _, range, _ in
                    guard let range else { return manifest }
                    if range.lowerBound == 0 { return Data(media[range]) }
                    if range.lowerBound != initLength { await gate.wait() }
                    downloads.add()
                    return Data(media[range])
                },
                template: { _ in json },
                concurrency: 1,
                firstFragmentReady: { signal.fire($0) })
            return .init(url: destination, quality: quality)
        }
    }

    private static func templateJSON(seed: UInt8) -> Data {
        var context = Data(repeating: 0, count: 0x8000); context[0] = seed
        return try! JSONSerialization.data(withJSONObject: [
            "ctx": context.base64EncodedString(),
            "state": Data(repeating: 0, count: 0x2000).base64EncodedString(),
        ])
    }

    private func awaitCompleted(_ playback: AppleMusicPlayback, script: MusicScript,
                                backend: AppleMusicBackend, songID: String = "123") async throws -> AppleMusicPlayback.Resource {
        for _ in 0..<500 {
            let resource = try await playback.resolve(script: script, songID: songID, quality: "320k", backend: backend)
            if resource.url.isFileURL { return resource }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw AppleMusicMediaError("流完成等待超时。")
    }

    /// 中途致命失败注入：媒体分段等测试放行；放行后按 `failure` 开关决定抛错或返回数据。
    /// 首个分段在放行前挂起（首分片未交付、early 未发放），失败路径可被等待者直接观测。
    private func streamFailureFixture(gate: Gate, failure: Switch, prepares: Counter) throws -> AppleMusicPlayback.Prepare {
        let synthetic = Self.synthetic(perSegment: [[16, 33, 24], [96, 16, 56], [24, 48, 16]])
        let media = synthetic.media, manifest = synthetic.manifest
        let listURL = URL(string: "https://media.example/list.m3u8")!
        let json = Self.templateJSON(seed: 11)
        return { _, _, quality, destination, signal in
            prepares.add()
            try await AppleMusicStreamingPreparation.prepare(url: listURL, quality: quality, destination: destination,
                load: { _, range, _ in
                    guard let range else { return manifest }
                    if range.lowerBound == 0 { return Data(media[range]) } // init 段即时
                    await gate.wait()
                    if failure.isOn { throw AppleMusicMediaError("注入的中途流失败。") }
                    return Data(media[range])
                },
                template: { _ in json },
                concurrency: 1,
                firstFragmentReady: { signal.fire($0) })
            return .init(url: destination, quality: quality)
        }
    }

    // MARK: - T6 下载入库：独立整文件准备（传统 M4A）

    /// 下载入库闭包：走真实 AppleMusicPreparation（T2 非流式路径）+ 合成清单/分片媒体，
    /// 产出传统 M4A（ftyp+moov+mdat，全样本表 moov）；`gate` 可控制媒体段读取节奏。
    private func downloadFixture(gate: Gate? = nil, prepares: Counter? = nil) throws -> AppleMusicPlayback.DownloadPrepare {
        let fixture = AppleMusicPreparationTests.fixture()
        let media = fixture.media, manifest = fixture.manifest
        let listURL = URL(string: "https://media.example/list.m3u8")!
        return { _, _, quality, destination in
            prepares?.add()
            try await AppleMusicPreparation.prepare(url: listURL, quality: quality, destination: destination,
                load: { _, range, _ in
                    if let range, range.lowerBound != 0 { await gate?.wait() }
                    return range.map { Data(media[$0]) } ?? manifest
                },
                makeDecryptor: { _ in { Data($0.map { $0 ^ 0xff }) } })
            return .init(url: destination, quality: quality)
        }
    }

    /// 传统容器形态断言（FR-010）：顶层 ftyp+moov+mdat，moov 含完整样本表
    /// （stts/stsz/stsc/stco），全文件无 fMP4 分片序列（无 moof）。
    private func assertTraditionalM4A(at url: URL) throws {
        let data = try Data(contentsOf: url)
        let root = AppleMusicMP4.Box(type: "root", start: 0, body: 0, end: data.count)
        let boxes = try AppleMusicMP4.children(data, root)
        XCTAssertEqual(boxes.map(\.type), ["ftyp", "moov", "mdat"], "入库成品必须是传统 MP4 布局")
        let moov = try XCTUnwrap(boxes.first { $0.type == "moov" })
        for table in ["stts", "stsz", "stsc", "stco"] {
            XCTAssertFalse(try AppleMusicMP4.find(data, moov, table).isEmpty, "moov 缺少样本表 \(table)")
        }
        XCTAssertTrue(try AppleMusicMP4.find(data, root, "moof").isEmpty, "不得是 fMP4 分片序列")
    }

    // MARK: - 用例

    func testResolveReturnsAtFirstFragmentWithFullSongStillPending() async throws {
        let gate = Gate(), downloads = Counter(), prepares = Counter()
        let playback = AppleMusicPlayback(directory: session, prepare: try fixture(gate: gate, downloads: downloads, prepares: prepares))
        let script = try AppleMusicBackendTests.script()
        let backend = try XCTUnwrap(AppleMusicBackend(script: script))
        let resource = try await playback.resolve(script: script, songID: "123", quality: "320k", backend: backend)
        // 返回的是通道代理 URL，播放 URL 不含真实路径
        let file = try XCTUnwrap(StreamingMediaChannel.fileURL(for: resource.url), "resolve 必须返回通道代理 URL")
        XCTAssertFalse(resource.url.isFileURL)
        XCTAssertEqual(downloads.value(), 1, "返回时只应落盘首分片")
        let bytesAtReturn = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        XCTAssertNil(StreamingMediaChannel.completedLength(for: file))
        // 后台续流完成后以真实文件 URL 登记会话缓存
        gate.open()
        let completed = try await awaitCompleted(playback, script: script, backend: backend)
        XCTAssertTrue(AppleMusicPlayback.contains(completed.url))
        XCTAssertEqual(completed.url.resolvingSymlinksInPath(), file.resolvingSymlinksInPath(),
                       "流式产物从一开始就落定最终路径（无改名）")
        let fullBytes = try completed.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        XCTAssertEqual(StreamingMediaChannel.completedLength(for: file), Int64(fullBytes))
        XCTAssertLessThan(bytesAtReturn, fullBytes, "起播时整曲尚未下载完")
        // 重播命中缓存：零网络等待（不新增准备与下载）
        let replay = try await playback.resolve(script: script, songID: "123", quality: "320k", backend: backend)
        XCTAssertTrue(AppleMusicPlayback.contains(replay.url))
        XCTAssertEqual(replay.url, completed.url)
        XCTAssertEqual(downloads.value(), 3)
        XCTAssertEqual(prepares.value(), 1)
    }

    func testSkipCancelsStreamCleansFileAndNextResolveRestartsStreaming() async throws {
        let gate = Gate(), downloads = Counter(), prepares = Counter()
        let playback = AppleMusicPlayback(directory: session, prepare: try fixture(gate: gate, downloads: downloads, prepares: prepares))
        let script = try AppleMusicBackendTests.script()
        let backend = try XCTUnwrap(AppleMusicBackend(script: script))
        let resource = try await playback.resolve(script: script, songID: "123", quality: "320k", backend: backend)
        let file = try XCTUnwrap(StreamingMediaChannel.fileURL(for: resource.url))
        // 跳歌：取消其它歌曲的在途流并清理产物
        playback.cancelStreaming(except: "456")
        try await Self.waitUntil { !FileManager.default.fileExists(atPath: file.path) }
        XCTAssertFalse(AppleMusicPlayback.contains(file))
        XCTAssertNil(StreamingMediaChannel.fileURL(for: resource.url))
        // 重播重新起流：新播放 URL、新的准备（取消后引擎会收尾一个在途分段，
        // 下载计数依赖引擎内部时序，不作断言）
        let again = try await playback.resolve(script: script, songID: "123", quality: "320k", backend: backend)
        XCTAssertNotEqual(again.url, resource.url)
        XCTAssertEqual(prepares.value(), 2)
        // 收尾：放行续流并整体失效，目录无残留
        gate.open()
        playback.invalidate()
        try await Self.waitUntil {
            (try? FileManager.default.contentsOfDirectory(atPath: self.session.path))?.isEmpty == true
        }
    }

    func testConcurrentResolvesShareOneStream() async throws {
        let gate = Gate(), downloads = Counter(), prepares = Counter()
        let playback = AppleMusicPlayback(directory: session, prepare: try fixture(gate: gate, downloads: downloads, prepares: prepares))
        let script = try AppleMusicBackendTests.script()
        let backend = try XCTUnwrap(AppleMusicBackend(script: script))
        async let first = playback.resolve(script: script, songID: "123", quality: "320k", backend: backend)
        async let second = playback.resolve(script: script, songID: "123", quality: "320k", backend: backend)
        let (a, b) = try await (first, second)
        XCTAssertEqual(a.url, b.url, "并发解析必须去重到同一条流")
        XCTAssertEqual(prepares.value(), 1)
        gate.open()
        let completed = try await awaitCompleted(playback, script: script, backend: backend)
        XCTAssertTrue(AppleMusicPlayback.contains(completed.url))
        XCTAssertEqual(prepares.value(), 1)
    }

    func testFastProducerPublishesRealLengthBeforeDelivery() async throws {
        let playback = AppleMusicPlayback(directory: session, prepare: { _, _, quality, destination, signal in
            try Data([1, 2, 3, 4]).write(to: destination)
            signal.fire()
            return .init(url: destination, quality: quality)
        })
        let script = try AppleMusicBackendTests.script()
        let backend = try XCTUnwrap(AppleMusicBackend(script: script))
        let resource = try await playback.resolve(script: script, songID: "fast", quality: "320k", backend: backend)
        let file = StreamingMediaChannel.fileURL(for: resource.url) ?? resource.url
        try await Self.waitUntil { StreamingMediaChannel.completedLength(for: file) != nil }
        XCTAssertEqual(StreamingMediaChannel.completedLength(for: file), 4)
        let replay = try await awaitCompleted(playback, script: script, backend: backend, songID: "fast")
        XCTAssertEqual(replay.url, file)
    }

    func testDirectResultClearsUnusedDestinationProgress() async throws {
        let marker = session.appendingPathComponent("destination.txt")
        let remote = URL(string: "https://media.example/direct.m4a")!
        let playback = AppleMusicPlayback(directory: session, prepare: { _, _, quality, destination, _ in
            StreamingMediaChannel.recordReceivedBytes(128, file: destination)
            try Data(destination.absoluteString.utf8).write(to: marker)
            return .init(url: remote, quality: quality)
        })
        let script = try AppleMusicBackendTests.script()
        let backend = try XCTUnwrap(AppleMusicBackend(script: script))
        let result = try await playback.resolve(script: script, songID: "direct", quality: "320k", backend: backend)
        XCTAssertEqual(result.url, remote)
        let destination = try XCTUnwrap(URL(string: String(contentsOf: marker, encoding: .utf8)))
        XCTAssertEqual(StreamingMediaChannel.receivedByteCount(for: destination), 0)
        XCTAssertNil(StreamingMediaChannel.completedLength(for: destination))
        XCTAssertNil(StreamingMediaChannel.proxyURL(for: destination))
    }

    // MARK: - T6：下载入库独立整文件准备（FR-010/AC-010/FR-011/AC-011）

    /// 下载成品：传统（非分片）M4A、已登记会话缓存白名单（contains 与播放缓存同一判定）、
    /// 不产出通道代理 URL、私有缓存路径过不了分享闸；经 MusicLibraryStore 本地分支拷贝入库。
    func testDownloadPreparesTraditionalM4ARegistersAndStagesIntoLibrary() async throws {
        let prepares = Counter()
        let playback = AppleMusicPlayback(directory: session,
            prepare: try fixture(gate: Gate(), downloads: Counter(), prepares: Counter()),
            prepareDownload: try downloadFixture(prepares: prepares))
        let script = try AppleMusicBackendTests.script()
        let backend = try XCTUnwrap(AppleMusicBackend(script: script))
        let resource = try await playback.download(script: script, songID: "123", quality: "320k", backend: backend)
        XCTAssertTrue(resource.url.isFileURL, "下载成品必须是真实文件 URL")
        XCTAssertTrue(AppleMusicPlayback.contains(resource.url), "登记后与播放缓存共用 contains 判定")
        XCTAssertEqual(prepares.value(), 1, "下载走独立整文件准备，不经播放流式引擎")
        try assertTraditionalM4A(at: resource.url)
        // 分享边界：下载产物不产出通道代理 URL，私有缓存路径不得通过分享链接闸
        XCTAssertNil(StreamingMediaChannel.fileURL(for: resource.url))
        XCTAssertThrowsError(try MusicScript.webURL(resource.url.absoluteString), "私有缓存路径不得成为分享链接")
        // 入库：MusicLibraryStore 本地分支拷贝（与播放缓存登记产物同一入库路径）
        let library = MusicLibraryStore(directory: session.appendingPathComponent("library"))
        let item = CatalogItem(site: .am, kind: .song, key: "123", title: "Synthetic")
        try await library.download(item, from: resource.url, quality: "320k")
        let stored = try XCTUnwrap(library.localURL(for: item, quality: "320k"))
        XCTAssertNotEqual(stored.standardizedFileURL, resource.url.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: stored), try Data(contentsOf: resource.url))
        // 会话目录无准备中间产物残留（samples 已清理，仅剩成品与资料库目录）
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: session.path)
            .filter { $0 != "library" && !$0.hasSuffix(".m4a") }
        XCTAssertTrue(leftovers.isEmpty, "残留中间产物：\(leftovers)")
    }

    /// 下载与在播流互不等待、互不取消：续流被拦在半途时下载独立完成并登记；
    /// 跳歌取消在播流清理其产物，已登记的下载成品不受影响。
    func testDownloadRunsIndependentOfInFlightStream() async throws {
        let gate = Gate(), streamSegments = Counter(), streamPrepares = Counter()
        let playback = AppleMusicPlayback(directory: session,
            prepare: try fixture(gate: gate, downloads: streamSegments, prepares: streamPrepares),
            prepareDownload: try downloadFixture())
        let script = try AppleMusicBackendTests.script()
        let backend = try XCTUnwrap(AppleMusicBackend(script: script))
        // 在播流在途（首分片已交付，续流被门拦住），下载不共享该工作、不等续流完成
        let stream = try await playback.resolve(script: script, songID: "123", quality: "320k", backend: backend)
        let streamFile = try XCTUnwrap(StreamingMediaChannel.fileURL(for: stream.url))
        let downloaded = try await playback.download(script: script, songID: "123", quality: "320k", backend: backend)
        XCTAssertTrue(downloaded.url.isFileURL)
        XCTAssertTrue(AppleMusicPlayback.contains(downloaded.url))
        try assertTraditionalM4A(at: downloaded.url)
        XCTAssertNotEqual(downloaded.url.standardizedFileURL, streamFile.standardizedFileURL,
                          "下载与在播流必须各自落盘，不共享工作")
        XCTAssertEqual(streamSegments.value(), 1, "下载期间续流保持原状（停在首分片）")
        // 跳歌取消在播流：流产物清理，已登记的下载成品不受影响
        playback.cancelStreaming(except: "456")
        try await Self.waitUntil { !FileManager.default.fileExists(atPath: streamFile.path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: downloaded.url.path), "跳歌不得波及下载成品")
        XCTAssertTrue(AppleMusicPlayback.contains(downloaded.url))
        playback.invalidate()
    }

    /// store 链路：下载意图（musicURL）取得已登记的传统 M4A 文件 URL；播放意图
    /// （musicURLInfo）契约不变——通道代理 URL。
    func testStoreDownloadIntentReturnsRegisteredFileWhilePlaybackKeepsProxy() async throws {
        let gate = Gate()
        let playback = AppleMusicPlayback(directory: session,
            prepare: try fixture(gate: gate, downloads: Counter(), prepares: Counter()),
            prepareDownload: try downloadFixture())
        let host = ScriptTestHost()
        host.site = "am"
        host.qualities = ["320k"]
        let store = MusicScriptStore(file: session.appendingPathComponent("scripts.json"), applePlayback: playback) { host }
        try await store.enable(try AppleMusicBackendTests.script())
        let item = CatalogItem(site: .am, kind: .song, key: "123", title: "Synthetic")
        let download = try await store.musicURL(for: item, quality: "320k")
        XCTAssertTrue(download.isFileURL, "下载意图必须拿到已登记的成品文件 URL")
        XCTAssertTrue(AppleMusicPlayback.contains(download))
        try assertTraditionalM4A(at: download)
        // 播放意图（另一首，不命中下载登记的缓存）：通道代理 URL 契约不变
        let song = CatalogItem(site: .am, kind: .song, key: "456", title: "Synthetic II")
        let info = try await store.musicURLInfo(for: song, quality: "320k")
        XCTAssertEqual(info.url.scheme?.lowercased(), StreamingMediaChannel.scheme, "播放链路应拿到通道代理 URL")
        gate.open()
    }

    func testStoreDeliversChannelProxyURLForStreamingResolve() async throws {
        let gate = Gate(), downloads = Counter(), prepares = Counter()
        let playback = AppleMusicPlayback(directory: session, prepare: try fixture(gate: gate, downloads: downloads, prepares: prepares))
        let host = ScriptTestHost()
        host.site = "am"
        host.qualities = ["320k"]
        let store = MusicScriptStore(file: session.appendingPathComponent("scripts.json"), applePlayback: playback) { host }
        let script = try AppleMusicBackendTests.script()
        try await store.enable(script)
        let item = CatalogItem(site: .am, kind: .song, key: "123", title: "Synthetic")
        let info = try await store.musicURLInfo(for: item, quality: "320k")
        XCTAssertEqual(info.url.scheme?.lowercased(), StreamingMediaChannel.scheme, "播放链路应拿到通道代理 URL")
        XCTAssertEqual(info.source.id, script.id)
    }

    // MARK: - T5：预取流与当前播放流互不干扰、取消互不误伤

    /// 预取取消（落地清理 except=当前歌）不得误伤当前播放流：预取流被取消并清理产物，
    /// 当前流继续续流完成并登记缓存；预取歌重播重新起流。
    func testCancelStreamingForCurrentSongSparesItAndKillsPrefetchStream() async throws {
        let gate = Gate(), downloads = Counter(), prepares = Counter()
        let playback = AppleMusicPlayback(directory: session, prepare: try fixture(gate: gate, downloads: downloads, prepares: prepares))
        let script = try AppleMusicBackendTests.script()
        let backend = try XCTUnwrap(AppleMusicBackend(script: script))
        // 当前播放流（123）与预取流（456）各自在途（首分片即返、后台续流被门拦住）
        let current = try await playback.resolve(script: script, songID: "123", quality: "320k", backend: backend)
        let prefetch = try await playback.resolve(script: script, songID: "456", quality: "320k", backend: backend)
        let currentFile = try XCTUnwrap(StreamingMediaChannel.fileURL(for: current.url))
        let prefetchFile = try XCTUnwrap(StreamingMediaChannel.fileURL(for: prefetch.url))
        XCTAssertNotEqual(currentFile.standardizedFileURL, prefetchFile.standardizedFileURL)
        // 落地清理（except=当前歌）：预取流取消清理，当前播放流不受影响
        playback.cancelStreaming(except: "123")
        try await Self.waitUntil { !FileManager.default.fileExists(atPath: prefetchFile.path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: currentFile.path), "当前流不得被预取清理误伤")
        // 当前流续流完成并登记缓存
        gate.open()
        let completed = try await awaitCompleted(playback, script: script, backend: backend)
        XCTAssertTrue(AppleMusicPlayback.contains(completed.url))
        XCTAssertEqual(prepares.value(), 2)
        // 预取歌重播重新起流：新代理 URL、新准备
        let again = try await playback.resolve(script: script, songID: "456", quality: "320k", backend: backend)
        XCTAssertNotEqual(again.url.standardizedFileURL, prefetch.url.standardizedFileURL)
        XCTAssertEqual(prepares.value(), 3)
        // 收尾：失效未完成的预取流，其产物清理
        playback.invalidate()
        try await Self.waitUntil {
            let file = StreamingMediaChannel.fileURL(for: again.url)?.path ?? ""
            return !FileManager.default.fileExists(atPath: file)
        }
    }

    /// 跳歌（except=落地的预取歌）： outgoing 当前流被清理，落地歌曲自身的预取流保留并续流完成。
    func testSkipCancelsOutgoingStreamAndKeepsLandingSongStream() async throws {
        let gate = Gate(), downloads = Counter(), prepares = Counter()
        let playback = AppleMusicPlayback(directory: session, prepare: try fixture(gate: gate, downloads: downloads, prepares: prepares))
        let script = try AppleMusicBackendTests.script()
        let backend = try XCTUnwrap(AppleMusicBackend(script: script))
        let outgoing = try await playback.resolve(script: script, songID: "123", quality: "320k", backend: backend)
        let landing = try await playback.resolve(script: script, songID: "456", quality: "320k", backend: backend)
        let outgoingFile = try XCTUnwrap(StreamingMediaChannel.fileURL(for: outgoing.url))
        let landingFile = try XCTUnwrap(StreamingMediaChannel.fileURL(for: landing.url))
        // 切到预取歌落地（except=456）：旧流清理，落地歌自身的流保留
        playback.cancelStreaming(except: "456")
        try await Self.waitUntil { !FileManager.default.fileExists(atPath: outgoingFile.path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: landingFile.path), "落地歌自身的预取流不得被跳歌清理误伤")
        gate.open()
        let completed = try await awaitCompleted(playback, script: script, backend: backend, songID: "456")
        XCTAssertTrue(AppleMusicPlayback.contains(completed.url))
        XCTAssertEqual(completed.url.resolvingSymlinksInPath(), landingFile.resolvingSymlinksInPath(),
                       "落地歌流式产物路径自始稳定")
        XCTAssertEqual(prepares.value(), 2)
    }

    /// 中途致命失败注入（流中抛错）：失败以明确错误退还全部等待者（不静默吞错）、
    /// 先摘登记后清理产物、不登记缓存；重试（重解析）重新起流并完整成功。
    func testMidStreamFailureDeliversErrorToWaitersCleansFileAndRetryCompletes() async throws {
        let gate = Gate(), failure = Switch(), prepares = Counter()
        let playback = AppleMusicPlayback(directory: session,
            prepare: try streamFailureFixture(gate: gate, failure: failure, prepares: prepares))
        let script = try AppleMusicBackendTests.script()
        let backend = try XCTUnwrap(AppleMusicBackend(script: script))
        // 两个播放等待者挂在同一条流上（首个媒体分段被拦，首分片未交付、early 未发放）
        async let first = playback.resolve(script: script, songID: "123", quality: "320k", backend: backend)
        async let second = playback.resolve(script: script, songID: "123", quality: "320k", backend: backend)
        try await Self.waitUntil {
            (try? FileManager.default.contentsOfDirectory(atPath: self.session.path))?
                .contains { $0.hasSuffix(".m4a") } == true
        }
        gate.open()
        do {
            _ = try await (first, second)
            XCTFail("中途流失败必须显式报错，不静默吞错")
        } catch {
            XCTAssertFalse(error is CancellationError, "中途失败必须以原始错误呈现，而非取消")
        }
        // T5 失败顺序：错误送达即登记已摘除（先退还等待者），产物随后清理（后清理产物）
        try await Self.waitUntil {
            (try? FileManager.default.contentsOfDirectory(atPath: self.session.path))?.isEmpty == true
        }
        // 重试当前源：重新起流并完整成功（失败不残留，重解析从头来；首分片即返，续流后台完成）
        failure.off()
        let retry = try await playback.resolve(script: script, songID: "123", quality: "320k", backend: backend)
        let retryFile = try XCTUnwrap(StreamingMediaChannel.fileURL(for: retry.url))
        let completed = try await awaitCompleted(playback, script: script, backend: backend)
        XCTAssertTrue(AppleMusicPlayback.contains(completed.url), "重试流完成后登记缓存")
        XCTAssertEqual(completed.url.resolvingSymlinksInPath(), retryFile.resolvingSymlinksInPath(),
                       "重试流产物路径自始稳定")
        XCTAssertEqual(prepares.value(), 2)
        playback.invalidate()
    }

    /// 脚本失效 invalidate 于流式中（TRACK T4 风险场景）：在途流取消、产物清理；
    /// 恢复路径的重解析重新起流（不静默吞错的兜底入口在会话层，host 验证流可重启）。
    func testInvalidateMidStreamCancelsStreamAndRetryRestarts() async throws {
        let gate = Gate(), downloads = Counter(), prepares = Counter()
        let playback = AppleMusicPlayback(directory: session, prepare: try fixture(gate: gate, downloads: downloads, prepares: prepares))
        let script = try AppleMusicBackendTests.script()
        let backend = try XCTUnwrap(AppleMusicBackend(script: script))
        let resource = try await playback.resolve(script: script, songID: "123", quality: "320k", backend: backend)
        let file = try XCTUnwrap(StreamingMediaChannel.fileURL(for: resource.url))
        // 在播中脚本失效：取消在途流并清理
        playback.invalidate()
        try await Self.waitUntil { !FileManager.default.fileExists(atPath: file.path) }
        XCTAssertFalse(AppleMusicPlayback.contains(file))
        // 既有恢复路径的重解析重新起流
        let again = try await playback.resolve(script: script, songID: "123", quality: "320k", backend: backend)
        XCTAssertNotEqual(again.url.standardizedFileURL, resource.url.standardizedFileURL)
        XCTAssertEqual(prepares.value(), 2)
        gate.open()
        playback.invalidate()
        try await Self.waitUntil {
            (try? FileManager.default.contentsOfDirectory(atPath: self.session.path))?.isEmpty == true
        }
    }
}
