import Foundation
import XCTest
@testable import LXMusicIOSNative

// T2 流式准备引擎：合成多分片加密媒体，断言 fMP4 结构、与整文件路径逐字节一致、
// 取消清理、并发窗口与边界（密钥缓存 ≤64、分片损坏、模板失败）。
final class AppleMusicStreamingPreparationTests: XCTestCase, @unchecked Sendable {
    // MARK: - 合成模板与计数器

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var counts = [String: Int](), total = 0
        func add(_ key: String? = nil) {
            lock.lock(); defer { lock.unlock() }
            total += 1
            if let key { counts[key, default: 0] += 1 }
        }
        var all: Int { lock.lock(); defer { lock.unlock() }; return total }
        func times(_ key: String) -> Int { lock.lock(); defer { lock.unlock() }; return counts[key] ?? 0 }
    }

    private final class Peak: @unchecked Sendable {
        private let lock = NSLock()
        private var active = 0, high = 0
        func enter() { lock.lock(); active += 1; high = max(high, active); lock.unlock() }
        func leave() { lock.lock(); active -= 1; lock.unlock() }
        var peak: Int { lock.lock(); defer { lock.unlock() }; return high }
    }

    private final class SizeProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Int64 = 0
        var bytes: Int64 {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    private final class Tally: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func add(_ amount: Int = 1) { lock.lock(); value += amount; lock.unlock() }
        var current: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    // 分相计时收集器：打点通道只收「阶段名＋毫秒数」。
    private final class TimingLog: @unchecked Sendable {
        private let lock = NSLock()
        private var laps = [(phase: String, milliseconds: Int)]()
        func add(_ phase: String, _ milliseconds: Int) {
            lock.lock(); laps.append((phase, milliseconds)); lock.unlock()
        }
        var all: [(phase: String, milliseconds: Int)] {
            lock.lock(); defer { lock.unlock() }; return laps
        }
    }

    // 取流请求日志：按区间记录 load 调用，供渐进管线断言请求形态。
    private final class RequestLog: @unchecked Sendable {
        private let lock = NSLock()
        private var ranges = [Range<Int>]()
        func add(_ range: Range<Int>) { lock.lock(); ranges.append(range); lock.unlock() }
        func within(_ bounds: Range<Int>) -> [Range<Int>] {
            lock.lock(); defer { lock.unlock() }
            return ranges.filter { $0.lowerBound >= bounds.lowerBound && $0.upperBound <= bounds.upperBound }
        }
    }

    private static func templateJSON(seed: UInt8) -> Data {
        var context = Data(repeating: 0, count: 0x8000); context[0] = seed
        return try! JSONSerialization.data(withJSONObject: [
            "ctx": context.base64EncodedString(),
            "state": Data(repeating: 0, count: 0x2000).base64EncodedString(),
        ])
    }

    private static func template(seed: UInt8) -> TemariTemplate {
        try! TemariTemplate(json: templateJSON(seed: seed))
    }

    // MARK: - 合成多分片加密媒体

    private struct SegmentSpec {
        let keyURI: String
        let senc: Bool
        let sizes: [Int]
        var tfdt: Bool = false
    }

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

    private static func fragment(sequence: Int, tfdtTime: Int?, sizes: [Int],
                                 subsamplePatterns: [[(clear: Int, protected: Int)]]?, payload: Data) -> Data {
        var entries = Data()
        for size in sizes { entries += u32(size * 2) + u32(size) }
        var senc = Data()
        if let subsamplePatterns {
            senc = u32(2) + u32(sizes.count)
            for pattern in subsamplePatterns {
                senc += u16(pattern.count)
                // 子样本条目为 clear(2) + protected(4)，与 fragment() 解析一致。
                for range in pattern { senc += u16(range.clear) + u32(range.protected) }
            }
        }
        func moofBox(_ offset: Int) -> Data {
            var parts = [full("tfhd", u32(1), flags: 0x020000),
                         full("trun", u32(sizes.count) + u32(offset) + entries, flags: 0x301)]
            if let tfdtTime { parts.insert(full("tfdt", u32(tfdtTime)), at: 1) }
            if !senc.isEmpty { parts.append(box("senc", senc)) }
            return box("moof", full("mfhd", u32(sequence)) + box("traf", parts.reduce(Data(), +)))
        }
        let probe = moofBox(0)
        return moofBox(probe.count + 8) + box("mdat", payload)
    }

    private static func fixture(_ specs: [SegmentSpec]) -> (manifest: Data, media: Data, initializationLength: Int) {
        let initSegment = initializationSegment()
        var media = initSegment
        var manifest = """
        #EXTM3U
        #EXT-X-KEY:METHOD=SAMPLE-AES,URI="\(specs[0].keyURI)",KEYFORMAT="com.apple.streamingkeydelivery"
        #EXT-X-MAP:URI="audio.mp4",BYTERANGE="\(initSegment.count)@0"
        """
        for (index, spec) in specs.enumerated() {
            if index > 0, spec.keyURI != specs[index - 1].keyURI {
                manifest += "\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"\(spec.keyURI)\",KEYFORMAT=\"com.apple.streamingkeydelivery\""
            }
            var payload = Data()
            var patterns: [[(clear: Int, protected: Int)]] = []
            for (j, size) in spec.sizes.enumerated() {
                payload += cipher(size, seed: UInt64(index &* 257 &+ j &+ 3))
                if spec.senc { patterns.append(j % 2 == 0 ? [(8, size - 8)] : [(size, 0)]) }
            }
            let fragmentData = fragment(sequence: index + 1, tfdtTime: spec.tfdt ? 48000 * (index + 1) : nil,
                                        sizes: spec.sizes, subsamplePatterns: spec.senc ? patterns : nil, payload: payload)
            manifest += "\n#EXTINF:1,\n#EXT-X-BYTERANGE:\(fragmentData.count)@\(media.count)\naudio.mp4"
            media += fragmentData
        }
        manifest += "\n#EXT-X-ENDLIST\n"
        return (Data(manifest.utf8), media, initSegment.count)
    }

    // 既有解密原语（整文件路径语义）给出的期望明文序列。
    private static func expectedPayload(_ fixture: (manifest: Data, media: Data, initializationLength: Int),
                                        templates: [String: TemariTemplate]) throws -> Data {
        let playlist = try AppleMusicHLS(text: String(decoding: fixture.manifest, as: UTF8.self),
                                         url: URL(string: "https://media.example/list.m3u8")!)
        let initialization = try AppleMusicMP4.initialization(Data(fixture.media[playlist.initialization]), quality: "320k")
        var payload = Data()
        for segment in playlist.segments {
            guard let template = templates[segment.keyURI] else { fatalError("缺少模板 \(segment.keyURI)") }
            let bytes = Data(fixture.media[segment.range])
            let fragment = try AppleMusicMP4.fragment(bytes, base: segment.range.lowerBound, initialization: initialization)
            for sample in fragment {
                payload += try AppleMusicMP4.decrypt(bytes, sample: sample, using: { try template.decrypt($0) })
            }
        }
        return payload
    }

    private static func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    // 流式输出（ftyp + moov + 逐分片 moof/mdat）中的全部 mdat 载荷。
    private static func streamedPayload(_ data: Data) throws -> Data {
        let root = AppleMusicMP4.Box(type: "root", start: 0, body: 0, end: data.count)
        let boxes = try AppleMusicMP4.children(data, root)
        var payload = Data()
        for index in stride(from: 2, to: boxes.count, by: 2) {
            try AppleMusicMP4.require(boxes[index].type == "moof" && boxes[index + 1].type == "mdat")
            payload += Data(data[boxes[index + 1].body..<boxes[index + 1].end])
        }
        return payload
    }

    // MARK: - T1 分片内渐进拉流与解密管线

    func testFragmentBudgetSumsSamplesWithoutAllocatingPayload() throws {
        func samples(_ sizes: [Int]) -> [AppleMusicMP4.Sample] {
            sizes.map { .init(offset: 0, size: $0, duration: 1, description: 1) }
        }
        let limit = AppleMusicMP4.maximumAudioBytes
        XCTAssertNoThrow(try AppleMusicStreamingPreparation.checkLimits(samples([limit - 10, 5]), samplesTotal: 0, total: 5))
        XCTAssertThrowsError(try AppleMusicStreamingPreparation.checkLimits(samples([limit - 10, 6]), samplesTotal: 0, total: 5))
        XCTAssertThrowsError(try AppleMusicStreamingPreparation.checkLimits(samples([1]), samplesTotal: AppleMusicMP4.maximumSamples, total: 0))
        XCTAssertThrowsError(try AppleMusicStreamingPreparation.checkLimits(samples([-1]), samplesTotal: 0, total: 0))
    }

    func testFirstHeadStartsWhileInitializationIsStillInFlight() async throws {
        let fixture = Self.fixture(Self.progressiveSpecs())
        let (playlist, first) = try Self.progressivePlaylist(fixture)
        let headStarted = Tally()
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        try await AppleMusicStreamingPreparation.prepare(url: playlist.file, quality: "320k", destination: destination,
            load: { _, range, _ in
                guard let range else { return fixture.manifest }
                if range.lowerBound == first.lowerBound { headStarted.add() }
                if range == playlist.initialization { try await Self.waitUntil { headStarted.current > 0 } }
                return Data(fixture.media[range])
            }, template: { _ in Self.templateJSON(seed: 31) })
        XCTAssertEqual(headStarted.current, 1)
    }

    func testLargeMoofGrowsHeadWithoutWholeSegmentFallback() async throws {
        let fixture = Self.fixture([.init(keyURI: "skd://k", senc: true,
                                          sizes: [Int](repeating: 32, count: 4500))])
        let (playlist, segment) = try Self.progressivePlaylist(fixture)
        let log = RequestLog(), timings = TimingLog()
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        try await AppleMusicStreamingPreparation.prepare(url: playlist.file, quality: "320k", destination: destination,
            load: { _, range, _ in
                guard let range else { return fixture.manifest }
                log.add(range)
                return Data(fixture.media[range])
            }, template: { _ in Self.templateJSON(seed: 31) }, timing: { timings.add($0, $1) })
        XCTAssertFalse(timings.all.contains { $0.phase == "fallback" })
        let requests = log.within(segment)
        XCTAssertGreaterThan(requests.count, 1)
        XCTAssertFalse(requests.contains(segment))
        XCTAssertTrue(requests.allSatisfy { $0.count <= 2 * 1024 * 1024 })
        XCTAssertEqual(try Self.streamedPayload(Data(contentsOf: destination)),
                       try Self.expectedPayload(fixture, templates: ["skd://k": Self.template(seed: 31)]))
    }

    func testFirstMissingSampleDoesNotWaitForPayloadChunk() async throws {
        let fixture = Self.fixture([.init(keyURI: "skd://k", senc: false,
                                          sizes: [Int](repeating: 80_000, count: 6))])
        let (playlist, segment) = try Self.progressivePlaylist(fixture)
        let log = RequestLog(), fetchedAtSignal = SizeProbe()
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        try await AppleMusicStreamingPreparation.prepare(url: playlist.file, quality: "320k", destination: destination,
            load: { _, range, _ in
                guard let range else { return fixture.manifest }
                log.add(range)
                return Data(fixture.media[range])
            }, template: { _ in Self.templateJSON(seed: 32) }, firstFragmentReady: { format in
                XCTAssertEqual(format.codec, "AAC")
                XCTAssertEqual(format.sampleRate, 48000)
                fetchedAtSignal.bytes = Int64(log.within(segment).reduce(0) { $0 + $1.count })
            })
        XCTAssertLessThan(fetchedAtSignal.bytes, 100_000)
    }

    func testCancellationCancelsTemplateWhenHeadAlreadyReady() async throws {
        let fixture = Self.fixture(Self.fallbackSpecs())
        let (playlist, segment) = try Self.progressivePlaylist(fixture)
        let headReady = Tally(), templateCancelled = Tally(), templateStarted = Tally()
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        let task = Task {
            try await AppleMusicStreamingPreparation.prepare(url: playlist.file, quality: "320k", destination: destination,
                load: { _, range, _ in
                    guard let range else { return fixture.manifest }
                    if range.lowerBound == segment.lowerBound { headReady.add() }
                    return Data(fixture.media[range])
                }, template: { _ in
                    templateStarted.add()
                    do { try await Task.sleep(nanoseconds: 500_000_000) }
                    catch { templateCancelled.add(); throw error }
                    return Self.templateJSON(seed: 33)
                })
        }
        try await Self.waitUntil { headReady.current > 0 && templateStarted.current > 0 }
        task.cancel()
        do { try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(templateCancelled.current, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testKeyTimingEmitsWhenFetchCompletesBeforeInitialization() async throws {
        let fixture = Self.fixture(Self.fallbackSpecs())
        let collector = TimingLog()
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        try await AppleMusicStreamingPreparation.prepare(url: URL(string: "https://media.example/list.m3u8")!,
            quality: "320k", destination: destination, load: { _, range, _ in
                guard let range else { return fixture.manifest }
                if range.lowerBound == 0 {
                    try await Self.waitUntil(seconds: 0.3) { collector.all.contains { $0.phase == "key" } }
                }
                return Data(fixture.media[range])
            }, template: { _ in Self.templateJSON(seed: 34) }, timing: { collector.add($0, $1) })
        XCTAssertEqual(collector.all.filter { $0.phase == "key" }.count, 1)
    }

    func testHeadFailureCancelsPendingWarmupAndRestartsItForFallback() async throws {
        let fixture = Self.fixture(Self.fallbackSpecs())
        let (playlist, segment) = try Self.progressivePlaylist(fixture)
        let fetches = Tally(), cancellations = Tally(), timings = TimingLog()
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        try await AppleMusicStreamingPreparation.prepare(url: playlist.file, quality: "320k", destination: destination,
            load: { _, range, _ in
                guard let range else { return fixture.manifest }
                if range.lowerBound == segment.lowerBound, range.count < segment.count {
                    try await Self.waitUntil { fetches.current > 0 }
                    throw AppleMusicMediaError("不支持子范围")
                }
                return Data(fixture.media[range])
            }, template: { _ in
                fetches.add()
                if fetches.current == 1 {
                    do { try await Task.sleep(nanoseconds: 500_000_000) }
                    catch { cancellations.add(); throw error }
                }
                return Self.templateJSON(seed: 35)
            }, timing: { timings.add($0, $1) })
        XCTAssertEqual(cancellations.current, 1)
        XCTAssertEqual(fetches.current, 2)
        XCTAssertTrue(timings.all.contains { $0.phase == "fallback" })
        XCTAssertEqual(try Self.streamedPayload(Data(contentsOf: destination)),
                       try Self.expectedPayload(fixture, templates: ["skd://k": Self.template(seed: 35)]))
    }

    // 首分片载荷超过 头部＋单块，迫使渐进管线先取头部再按块续拉。
    private static func progressiveSpecs() -> [SegmentSpec] {
        let count = (AppleMusicStreamingPreparation.headBytes + 2 * AppleMusicStreamingPreparation.chunkBytes) / 4096 + 4
        return [
            .init(keyURI: "skd://k", senc: true, sizes: [Int](repeating: 4096, count: count)),
            .init(keyURI: "skd://k", senc: true, sizes: [16, 32]),
        ]
    }

    // 回退用例分段：首段载荷大于头部尺寸，使头部请求成为真正的子 Range。
    private static func fallbackSpecs() -> [SegmentSpec] {
        let count = (AppleMusicStreamingPreparation.headBytes + 32 * 1024) / 4096
        return [
            .init(keyURI: "skd://k", senc: true, sizes: [Int](repeating: 4096, count: count)),
            .init(keyURI: "skd://k", senc: true, sizes: [96, 16]),
            .init(keyURI: "skd://k", senc: false, sizes: [24, 48]),
        ]
    }

    private static func progressivePlaylist(_ fixture: (manifest: Data, media: Data, initializationLength: Int)) throws -> (playlist: AppleMusicHLS, firstSegment: Range<Int>) {
        let playlist = try AppleMusicHLS(text: String(decoding: fixture.manifest, as: UTF8.self),
                                         url: URL(string: "https://media.example/list.m3u8")!)
        return (playlist, playlist.segments[0].range)
    }

    func testProgressivePipelineFetchesSubRangesWithIdenticalOutput() async throws {
        let fixture = Self.fixture(Self.progressiveSpecs())
        let (playlist, seg1) = try Self.progressivePlaylist(fixture)
        let json = Self.templateJSON(seed: 11)
        let log = RequestLog()
        let load: AppleMusicPreparation.Load = { _, range, _ in
            guard let range else { return fixture.manifest }
            log.add(range)
            return Data(fixture.media[range])
        }
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        try await AppleMusicStreamingPreparation.prepare(url: playlist.file, quality: "320k", destination: destination,
                                                         load: load, template: { _ in json })

        // FR-001：首请求是头部子 Range，其后按块顺序续拉直至恰好覆盖整段区间。
        let requests = log.within(seg1)
        XCTAssertGreaterThanOrEqual(requests.count, 3, "首分片必须经多次子 Range 渐进取流")
        guard let first = requests.first else { XCTFail("首分片没有任何取流记录"); return }
        XCTAssertEqual(first.count, min(AppleMusicStreamingPreparation.headBytes, seg1.count), "首请求必须是头部子 Range")
        var covered = first.lowerBound
        for request in requests {
            XCTAssertEqual(request.lowerBound, covered, "渐进子 Range 必须顺序衔接")
            covered = request.upperBound
        }
        XCTAssertEqual(covered, seg1.upperBound, "渐进子 Range 必须恰好覆盖整段区间")

        // 输出与既有解密原语逐字节一致。
        let streamed = try Data(contentsOf: destination)
        XCTAssertEqual(try Self.streamedPayload(streamed),
                       try Self.expectedPayload(fixture, templates: ["skd://k": Self.template(seed: 11)]))
    }

    func testFirstBatchSignalFiresBeforeFirstSegmentFullyFetched() async throws {
        let fixture = Self.fixture(Self.progressiveSpecs())
        let (playlist, seg1) = try Self.progressivePlaylist(fixture)
        let json = Self.templateJSON(seed: 12)
        let log = RequestLog(), signals = Counter(), bytesAtSignal = SizeProbe(), sizeAtSignal = SizeProbe()
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        let load: AppleMusicPreparation.Load = { _, range, _ in
            guard let range else { return fixture.manifest }
            log.add(range)
            return Data(fixture.media[range])
        }
        let task = Task {
            try await AppleMusicStreamingPreparation.prepare(url: playlist.file, quality: "320k", destination: destination,
                                                             load: load, template: { _ in json },
                                                             firstFragmentReady: { _ in
                signals.add()
                bytesAtSignal.bytes = Int64(log.within(seg1).map { $0.count }.reduce(0, +))
                let attributes = (try? FileManager.default.attributesOfItem(atPath: destination.path)) ?? [:]
                sizeAtSignal.bytes = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            })
        }
        try await Self.waitUntil { signals.all > 0 }
        try await task.value
        XCTAssertEqual(signals.all, 1, "首片就绪信号只发一次")
        let fetched = Int(bytesAtSignal.bytes)
        XCTAssertGreaterThan(fetched, 0)
        XCTAssertLessThan(fetched, seg1.count, "首批样本写入时首分片尚未拉完")
        let finalBytes = (try FileManager.default.attributesOfItem(atPath: destination.path)[.size] as! NSNumber).int64Value
        XCTAssertGreaterThan(sizeAtSignal.bytes, Int64(fixture.initializationLength), "信号时已有分片头与样本落盘")
        XCTAssertLessThan(sizeAtSignal.bytes, finalBytes, "信号触发时整曲尚未写完")
    }

    func testSubRangeFailureFallsBackToWholeSegmentWithIdenticalOutput() async throws {
        let fixture = Self.fixture(Self.fallbackSpecs())
        let (playlist, seg1) = try Self.progressivePlaylist(fixture)
        let json = Self.templateJSON(seed: 13)
        let log = RequestLog()
        let load: AppleMusicPreparation.Load = { _, range, _ in
            guard let range else { return fixture.manifest }
            log.add(range)
            // 首段子 Range 一律失败（模拟服务器不支持分片区间内子范围）。
            if range.lowerBound == seg1.lowerBound && range.upperBound <= seg1.upperBound && range.count < seg1.count {
                throw AppleMusicMediaError("Apple Music 子范围请求失败。")
            }
            return Data(fixture.media[range])
        }
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        try await AppleMusicStreamingPreparation.prepare(url: playlist.file, quality: "320k", destination: destination,
                                                         load: load, template: { _ in json })

        // FR-002：先尝试子 Range，失败即回退整片；输出与既有解密原语逐字节一致。
        let attempts = log.within(seg1)
        XCTAssertGreaterThanOrEqual(attempts.count, 2, "回退前必须先尝试子 Range")
        XCTAssertLessThan(attempts.first!.count, seg1.count, "回退前必须先尝试子 Range")
        let streamed = try Data(contentsOf: destination)
        XCTAssertEqual(try Self.streamedPayload(streamed),
                       try Self.expectedPayload(fixture, templates: ["skd://k": Self.template(seed: 13)]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathExtension("samples").path))
    }

    func testTruncatedMoofHeadFallsBackToWholeSegment() async throws {
        let fixture = Self.fixture(Self.fallbackSpecs())
        let (playlist, seg1) = try Self.progressivePlaylist(fixture)
        let json = Self.templateJSON(seed: 14)
        let log = RequestLog()
        let load: AppleMusicPreparation.Load = { _, range, _ in
            guard let range else { return fixture.manifest }
            log.add(range)
            // 首段头部请求返回截断数据（不足请求数）。
            if range.lowerBound == seg1.lowerBound && range.upperBound <= seg1.upperBound && range.count < seg1.count {
                return Data(fixture.media[range.lowerBound..<(range.lowerBound + range.count / 2)])
            }
            return Data(fixture.media[range])
        }
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        try await AppleMusicStreamingPreparation.prepare(url: playlist.file, quality: "320k", destination: destination,
                                                         load: load, template: { _ in json })

        let attempts = log.within(seg1)
        XCTAssertGreaterThanOrEqual(attempts.count, 2, "回退前必须先尝试子 Range")
        XCTAssertLessThan(attempts.first!.count, seg1.count, "回退前必须先尝试子 Range")
        let streamed = try Data(contentsOf: destination)
        XCTAssertEqual(try Self.streamedPayload(streamed),
                       try Self.expectedPayload(fixture, templates: ["skd://k": Self.template(seed: 14)]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathExtension("samples").path))
    }

    func testGarbledMoofHeadFallsBackToWholeSegment() async throws {
        let fixture = Self.fixture(Self.fallbackSpecs())
        let (playlist, seg1) = try Self.progressivePlaylist(fixture)
        let json = Self.templateJSON(seed: 15)
        let log = RequestLog()
        let load: AppleMusicPreparation.Load = { _, range, _ in
            guard let range else { return fixture.manifest }
            log.add(range)
            // 首段头部请求返回长度字段损坏的 moof（解析失败）。
            if range.lowerBound == seg1.lowerBound && range.upperBound <= seg1.upperBound && range.count < seg1.count {
                var head = Data(fixture.media[range])
                head[0] ^= 0xff
                return head
            }
            return Data(fixture.media[range])
        }
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        try await AppleMusicStreamingPreparation.prepare(url: playlist.file, quality: "320k", destination: destination,
                                                         load: load, template: { _ in json })

        let attempts = log.within(seg1)
        XCTAssertGreaterThanOrEqual(attempts.count, 2, "回退前必须先尝试子 Range")
        XCTAssertLessThan(attempts.first!.count, seg1.count, "回退前必须先尝试子 Range")
        let streamed = try Data(contentsOf: destination)
        XCTAssertEqual(try Self.streamedPayload(streamed),
                       try Self.expectedPayload(fixture, templates: ["skd://k": Self.template(seed: 15)]))
    }

    func testCancellationDuringProgressivePayloadLeavesNoResidue() async throws {
        let fixture = Self.fixture(Self.progressiveSpecs())
        let (playlist, seg1) = try Self.progressivePlaylist(fixture)
        let json = Self.templateJSON(seed: 16)
        let chunkStarted = Tally(), log = RequestLog()
        let load: AppleMusicPreparation.Load = { _, range, _ in
            guard let range else { return fixture.manifest }
            log.add(range)
            // 首段头部之后的续块请求挂起，直到任务被取消。
            if range.lowerBound > seg1.lowerBound && range.upperBound <= seg1.upperBound {
                chunkStarted.add()
                var waited = 0.0
                while !Task.isCancelled {
                    guard waited < 10 else { throw AppleMusicMediaError("取消用例等待超时。") }
                    try await Task.sleep(nanoseconds: 10_000_000)
                    waited += 0.01
                }
                throw CancellationError()
            }
            return Data(fixture.media[range])
        }
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        let task = Task {
            try await AppleMusicStreamingPreparation.prepare(url: playlist.file, quality: "320k", destination: destination,
                                                             load: load, template: { _ in json })
        }
        try await Self.waitUntil { chunkStarted.current > 0 }
        task.cancel()
        do {
            try await task.value
            XCTFail("取消后引擎必须报错返回")
        } catch {
            XCTAssertTrue(error is CancellationError, "意外错误：\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathExtension("samples").path))
        // 载荷阶段失败不得回退整片：fragment 头已落盘，回退会写出重复数据。
        XCTAssertFalse(log.within(seg1).contains { $0.count == seg1.count }, "载荷阶段不得派发整片请求")
    }

    func testFallbackThatAlsoFailsLeavesNoPartialOutput() async throws {
        let fixture = Self.fixture(Self.fallbackSpecs())
        let (playlist, seg1) = try Self.progressivePlaylist(fixture)
        let load: AppleMusicPreparation.Load = { _, range, _ in
            guard let range else { return fixture.manifest }
            // 首段子 Range 与整片请求全部失败（回退也失败 → 既有分片失败处理）。
            if range.lowerBound >= seg1.lowerBound && range.upperBound <= seg1.upperBound {
                throw AppleMusicMediaError("Apple Music 分片不可用。")
            }
            return Data(fixture.media[range])
        }
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        do {
            try await AppleMusicStreamingPreparation.prepare(url: playlist.file, quality: "320k", destination: destination,
                                                             load: load, template: { _ in Self.templateJSON(seed: 17) })
            XCTFail()
        } catch {
            XCTAssertEqual(error as? AppleMusicMediaError, AppleMusicMediaError("Apple Music 分片不可用。"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathExtension("samples").path))
    }

    private static func waitUntil(seconds: Double = 5, _ condition: () -> Bool) async throws {
        var waited = 0.0
        while !condition() {
            guard waited < seconds else { throw AppleMusicMediaError("测试等待超时。") }
            try await Task.sleep(nanoseconds: 10_000_000)
            waited += 0.01
        }
    }

    // MARK: - T2 模板并行与分相计时

    // 模板获取与首分片数据拉取并行发起：互为门闩——头部子 Range 等模板请求已在途，
    // 模板请求等头部子 Range 已在途，串行实现必然双边超时。
    func testTemplateFetchStartsConcurrentlyWithFirstFragmentPull() async throws {
        let fixture = Self.fixture(Self.progressiveSpecs())
        let (playlist, seg1) = try Self.progressivePlaylist(fixture)
        let json = Self.templateJSON(seed: 21)
        let templateStarted = Tally(), headStarted = Tally(), fetches = Counter()
        let log = RequestLog()
        let load: AppleMusicPreparation.Load = { _, range, _ in
            guard let range else { return fixture.manifest }
            log.add(range)
            if range.lowerBound == seg1.lowerBound && range.upperBound <= seg1.upperBound && range.count < seg1.count {
                headStarted.add()
                try await Self.waitUntil(seconds: 2) { templateStarted.current > 0 }
                return Data(fixture.media[range])
            }
            return Data(fixture.media[range])
        }
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        try await AppleMusicStreamingPreparation.prepare(url: playlist.file, quality: "320k", destination: destination,
                                                         load: load, template: { uri in
            fetches.add(uri)
            templateStarted.add()
            try await Self.waitUntil(seconds: 2) { headStarted.current > 0 }
            return json
        })
        XCTAssertEqual(fetches.times("skd://k"), 1, "首个 keyURI 模板只取一次")
        // 互为门闩的双边都须按时通过：首请求为头部子 Range 且无整片回退（串行实现会
        // 因门闩超时回退整片，请求形态立刻暴露）。
        let requests = log.within(seg1)
        XCTAssertEqual(requests.first?.count, min(AppleMusicStreamingPreparation.headBytes, seg1.count), "首请求必须是头部子 Range")
        XCTAssertFalse(requests.contains { $0.count == seg1.count }, "不得回退整片（回退即门闩超时所致）")
    }

    // 分相计时打点：全部引擎阶段就位；经注入闭包只收到「阶段名＋毫秒数」，
    // 阶段名限定在固定集合内（无 URL/密钥/模板内容流经打点通道）。
    func testTimingCoversAllEnginePhasesWithPlainNamesOnly() async throws {
        let fixture = Self.fixture([
            .init(keyURI: "skd://k", senc: true, sizes: [16, 32]),
            .init(keyURI: "skd://k", senc: true, sizes: [24, 16]),
        ])
        let collector = TimingLog()
        let load: AppleMusicPreparation.Load = { _, range, _ in range.map { Data(fixture.media[$0]) } ?? fixture.manifest }
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        try await AppleMusicStreamingPreparation.prepare(url: URL(string: "https://media.example/list.m3u8")!,
                                                         quality: "320k", destination: destination, load: load,
                                                         template: { _ in Self.templateJSON(seed: 23) }, timing: {
            collector.add($0, $1)
        })
        let laps = collector.all
        for phase in ["manifest", "init", "key", "moof", "sample", "fragment"] {
            XCTAssertTrue(laps.contains { $0.phase == phase }, "缺少 \(phase) 阶段打点")
        }
        for lap in laps {
            XCTAssertTrue(["manifest", "init", "key", "moof", "sample", "fragment", "fallback"].contains(lap.phase),
                          "打点通道出现非阶段内容：\(lap.phase)")
            XCTAssertGreaterThanOrEqual(lap.milliseconds, 0)
        }
    }

    // 模板失败语义不变（解析阶段失败）：浮出既有模板错误、取消在途首分片头部拉取、
    // 不派发整片回退请求、无残留产物——仅失败时机随并行发起而提前。
    func testTemplateFailureAbortsInFlightFirstFragmentWithoutFallback() async throws {
        let fixture = Self.fixture(Self.fallbackSpecs())
        let (playlist, seg1) = try Self.progressivePlaylist(fixture)
        let log = RequestLog()
        let load: AppleMusicPreparation.Load = { _, range, _ in
            guard let range else { return fixture.manifest }
            log.add(range)
            // 首分片头部子 Range 挂起直至被取消（模板先失败应取消此路）。
            if range.lowerBound == seg1.lowerBound && range.count < seg1.count {
                var waited = 0.0
                while !Task.isCancelled {
                    guard waited < 10 else { throw AppleMusicMediaError("取消用例等待超时。") }
                    try await Task.sleep(nanoseconds: 10_000_000)
                    waited += 0.01
                }
                throw CancellationError()
            }
            return Data(fixture.media[range])
        }
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        do {
            try await AppleMusicStreamingPreparation.prepare(url: playlist.file, quality: "320k", destination: destination,
                                                             load: load, template: { _ in throw TemariError.invalidTemplate })
            XCTFail()
        } catch {
            XCTAssertEqual(error as? TemariError, .invalidTemplate, "模板失败必须以既有模板错误浮出")
        }
        XCTAssertFalse(log.within(seg1).contains { $0.count == seg1.count }, "模板失败不得派发整片回退请求")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathExtension("samples").path))
    }

    // MARK: - 用例

    func testStreamedFragmentsMatchWholeFilePreparationByteForByte() async throws {
        let specs: [SegmentSpec] = [
            .init(keyURI: "skd://itunes.apple.com/key-a", senc: true, sizes: [16, 33, 24, 48, 64, 40]),
            .init(keyURI: "skd://itunes.apple.com/key-a", senc: true, sizes: [96, 16, 56], tfdt: true),
            .init(keyURI: "skd://itunes.apple.com/key-a", senc: false, sizes: [24, 48, 16]),
            .init(keyURI: "skd://itunes.apple.com/key-a", senc: true, sizes: [72, 16, 88, 32, 16]),
        ]
        let fixture = Self.fixture(specs), json = Self.templateJSON(seed: 7)
        let expectedTemplate = Self.template(seed: 7)
        let url = URL(string: "https://media.example/list.m3u8")!
        let load: AppleMusicPreparation.Load = { _, range, _ in range.map { Data(fixture.media[$0]) } ?? fixture.manifest }

        let streamedDestination = Self.temporaryFile(), wholeDestination = Self.temporaryFile()
        defer {
            try? FileManager.default.removeItem(at: streamedDestination)
            try? FileManager.default.removeItem(at: wholeDestination)
        }
        try await AppleMusicStreamingPreparation.prepare(url: url, quality: "320k", destination: streamedDestination,
                                                         load: load, template: { _ in json })
        try await AppleMusicPreparation.prepare(url: url, quality: "320k", destination: wholeDestination,
                                                load: load, makeDecryptor: { _ in { try expectedTemplate.decrypt($0) } })

        let streamed = try Data(contentsOf: streamedDestination), whole = try Data(contentsOf: wholeDestination)

        // 对照基准：整文件路径输出 ftyp + moov + mdat，mdat 即全部明文样本。
        let wholeRoot = AppleMusicMP4.Box(type: "root", start: 0, body: 0, end: whole.count)
        let wholeBoxes = try AppleMusicMP4.children(whole, wholeRoot)
        XCTAssertEqual(wholeBoxes.map(\.type), ["ftyp", "moov", "mdat"])
        let wholePayload = Data(whole[wholeBoxes[2].body..<wholeBoxes[2].end])

        // 流式输出：ftyp + moov + 每分片一对 moof/mdat。
        let root = AppleMusicMP4.Box(type: "root", start: 0, body: 0, end: streamed.count)
        let boxes = try AppleMusicMP4.children(streamed, root)
        XCTAssertEqual(boxes.map(\.type), ["ftyp", "moov"] + Array(repeating: ["moof", "mdat"], count: specs.count).flatMap { $0 })

        // init：干净 moov（无 enca/sinf 加密壳），保留 mvex/trex 供分片播放。
        let moov = boxes[1]
        XCTAssertTrue(try AppleMusicMP4.find(streamed, moov, "enca").isEmpty)
        XCTAssertTrue(try AppleMusicMP4.find(streamed, moov, "sinf").isEmpty)
        XCTAssertFalse(try AppleMusicMP4.find(streamed, moov, "trex").isEmpty)

        var streamedPayload = Data()
        for index in 0..<specs.count {
            let moofBox = boxes[2 + index * 2], mdatBox = boxes[3 + index * 2]
            let fragmentBoxes = try AppleMusicMP4.children(streamed, moofBox)
            XCTAssertEqual(fragmentBoxes.map(\.type), ["mfhd", "traf"])
            let sequence = try AppleMusicMP4.integer(streamed, fragmentBoxes[0].body + 4, limit: fragmentBoxes[0].end)
            XCTAssertEqual(sequence, index + 1)
            let trafBoxes = try AppleMusicMP4.children(streamed, fragmentBoxes[1])
            XCTAssertEqual(trafBoxes.map(\.type), specs[index].tfdt ? ["tfhd", "tfdt", "trun"] : ["tfhd", "trun"])
            if specs[index].tfdt {
                let tfdt = trafBoxes[1]
                XCTAssertEqual(try AppleMusicMP4.integer(streamed, tfdt.body + 4, limit: tfdt.end), 48000 * (index + 1))
            }
            let tfhd = trafBoxes[0]
            let tfhdFlags = try AppleMusicMP4.integer(streamed, tfhd.body, limit: tfhd.end) & 0xffffff
            XCTAssertTrue(tfhdFlags & 0x020000 != 0, "输出 moof 必须以 moof 为数据基点")
            XCTAssertEqual(try AppleMusicMP4.integer(streamed, tfhd.body + 4, limit: tfhd.end), 1)
            XCTAssertEqual(try AppleMusicMP4.integer(streamed, tfhd.body + 8, limit: tfhd.end), 1)
            let trun = trafBoxes.last!
            let trunFlags = try AppleMusicMP4.integer(streamed, trun.body, limit: trun.end) & 0xffffff
            XCTAssertEqual(trunFlags, 0x301)
            let count = try AppleMusicMP4.integer(streamed, trun.body + 4, limit: trun.end)
            XCTAssertEqual(count, specs[index].sizes.count)
            let dataOffset = try AppleMusicMP4.integer(streamed, trun.body + 8, limit: trun.end)
            XCTAssertEqual(dataOffset, mdatBox.body - moofBox.start)
            var cursor = trun.body + 12, sizes = 0
            for _ in 0..<count { cursor += 4; sizes += try AppleMusicMP4.integer(streamed, cursor, limit: trun.end); cursor += 4 }
            XCTAssertEqual(cursor, trun.end)
            XCTAssertEqual(sizes, mdatBox.end - mdatBox.body)
            streamedPayload += Data(streamed[mdatBox.body..<mdatBox.end])
        }
        XCTAssertTrue(try AppleMusicMP4.find(streamed, root, "senc").isEmpty)
        XCTAssertTrue(try AppleMusicMP4.find(streamed, root, "uuid").isEmpty)

        // 逐字节一致：流式 == 整文件路径 == 既有解密原语。
        XCTAssertEqual(streamedPayload, wholePayload)
        let expected = try Self.expectedPayload(fixture, templates: ["skd://itunes.apple.com/key-a": expectedTemplate])
        XCTAssertEqual(streamedPayload, expected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: streamedDestination.appendingPathExtension("samples").path))
    }

    func testKeyRotationAcrossSegmentsStaysByteIdentical() async throws {
        let specs: [SegmentSpec] = [
            .init(keyURI: "skd://key-a", senc: true, sizes: [16, 48, 24]),
            .init(keyURI: "skd://key-b", senc: true, sizes: [32, 16]),
            .init(keyURI: "skd://key-b", senc: false, sizes: [40, 16]),
            .init(keyURI: "skd://key-a", senc: true, sizes: [16, 56, 24]),
        ]
        let fixture = Self.fixture(specs)
        let jsons = ["skd://key-a": Self.templateJSON(seed: 1), "skd://key-b": Self.templateJSON(seed: 2)]
        let templates = ["skd://key-a": Self.template(seed: 1), "skd://key-b": Self.template(seed: 2)]
        let fetches = Counter()
        let url = URL(string: "https://media.example/list.m3u8")!
        let load: AppleMusicPreparation.Load = { _, range, _ in range.map { Data(fixture.media[$0]) } ?? fixture.manifest }

        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        try await AppleMusicStreamingPreparation.prepare(url: url, quality: "320k", destination: destination,
                                                         load: load, template: { uri in
            fetches.add(uri)
            return jsons[uri]!
        })

        let streamed = try Data(contentsOf: destination)
        let root = AppleMusicMP4.Box(type: "root", start: 0, body: 0, end: streamed.count)
        let boxes = try AppleMusicMP4.children(streamed, root)
        var streamedPayload = Data()
        for index in 0..<specs.count {
            let mdatBox = boxes[3 + index * 2]
            streamedPayload += Data(streamed[mdatBox.body..<mdatBox.end])
        }
        XCTAssertEqual(streamedPayload, try Self.expectedPayload(fixture, templates: templates))
        XCTAssertEqual(fetches.times("skd://key-a"), 1, "每个 keyURI 的模板只取一次")
        XCTAssertEqual(fetches.times("skd://key-b"), 1)
    }

    func testConcurrentSegmentDownloadsOverlap() async throws {
        let fixture = Self.fixture([
            .init(keyURI: "skd://k", senc: true, sizes: [16, 32]),
            .init(keyURI: "skd://k", senc: true, sizes: [16]),
            .init(keyURI: "skd://k", senc: true, sizes: [24, 16]),
            .init(keyURI: "skd://k", senc: false, sizes: [16]),
        ])
        let peak = Peak(), json = Self.templateJSON(seed: 5)
        let load: AppleMusicPreparation.Load = { _, range, _ in
            guard let range else { return fixture.manifest }
            if range.lowerBound == 0 { return Data(fixture.media[range]) }
            peak.enter()
            try await Task.sleep(nanoseconds: 100_000_000)
            peak.leave()
            return Data(fixture.media[range])
        }
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        try await AppleMusicStreamingPreparation.prepare(url: URL(string: "https://media.example/list.m3u8")!,
                                                         quality: "320k", destination: destination,
                                                         load: load, template: { _ in json }, concurrency: 3)
        XCTAssertGreaterThanOrEqual(peak.peak, 2, "分片下载必须并发重叠")
    }

    func testCancellationStopsDownloadsAndRemovesPartialOutput() async throws {
        let specs: [SegmentSpec] = (0..<6).map {
            .init(keyURI: "skd://k", senc: $0 != 4, sizes: [16, 32, 24])
        }
        let fixture = Self.fixture(specs), json = Self.templateJSON(seed: 9)
        let starts = Counter(), initLength = fixture.initializationLength
        let load: AppleMusicPreparation.Load = { _, range, _ in
            guard let range else { return fixture.manifest }
            if range.lowerBound == 0 { return Data(fixture.media[range]) }
            starts.add()
            if range.lowerBound == initLength {
                var waited = 0.0
                while !Task.isCancelled {
                    guard waited < 10 else { throw AppleMusicMediaError("取消用例等待超时。") }
                    try await Task.sleep(nanoseconds: 10_000_000)
                    waited += 0.01
                }
                throw CancellationError()
            }
            return Data(fixture.media[range])
        }
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        let url = URL(string: "https://media.example/list.m3u8")!
        let task = Task {
            try await AppleMusicStreamingPreparation.prepare(url: url, quality: "320k", destination: destination,
                                                             load: load, template: { _ in json })
        }
        try await Self.waitUntil { starts.all > 0 }
        task.cancel()
        do {
            try await task.value
            XCTFail("取消后引擎必须报错返回")
        } catch {
            XCTAssertTrue(error is CancellationError, "意外错误：\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathExtension("samples").path))
        XCTAssertLessThanOrEqual(starts.all, 3, "并发窗口为 3，取消后不得派发新下载")
    }

    func testTemplateFailureLeavesNoPartialOutput() async throws {
        let fixture = Self.fixture([
            .init(keyURI: "skd://k", senc: true, sizes: [16, 32]),
            .init(keyURI: "skd://k", senc: true, sizes: [24, 16]),
        ])
        let load: AppleMusicPreparation.Load = { _, range, _ in range.map { Data(fixture.media[$0]) } ?? fixture.manifest }
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        do {
            try await AppleMusicStreamingPreparation.prepare(url: URL(string: "https://media.example/list.m3u8")!,
                                                             quality: "320k", destination: destination, load: load,
                                                             template: { _ in throw TemariError.invalidTemplate })
            XCTFail()
        } catch {
            XCTAssertEqual(error as? TemariError, .invalidTemplate)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathExtension("samples").path))
    }

    func testShortSegmentLeavesNoPartialOutput() async throws {
        let fixture = Self.fixture([
            .init(keyURI: "skd://k", senc: true, sizes: [16, 32]),
            .init(keyURI: "skd://k", senc: true, sizes: [24, 16]),
        ])
        let initLength = fixture.initializationLength
        let load: AppleMusicPreparation.Load = { _, range, _ in
            guard let range else { return fixture.manifest }
            if range.lowerBound == initLength {
                return Data(fixture.media[range.lowerBound..<(range.upperBound - 1)])
            }
            return Data(fixture.media[range])
        }
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        do {
            try await AppleMusicStreamingPreparation.prepare(url: URL(string: "https://media.example/list.m3u8")!,
                                                             quality: "320k", destination: destination, load: load,
                                                             template: { _ in Self.templateJSON(seed: 3) })
            XCTFail()
        } catch {
            XCTAssertEqual(error as? AppleMusicMediaError, AppleMusicMediaError("Apple Music 音频容器无效。"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    // T4 附加式钩子：首分片落盘即发信号（仅一次），信号时输出仍为半成品。
    func testFirstFragmentSignalFiresOnceWithPartialOutputOnDisk() async throws {
        let specs: [SegmentSpec] = [
            .init(keyURI: "skd://k", senc: true, sizes: [16, 33, 24]),
            .init(keyURI: "skd://k", senc: true, sizes: [96, 16, 56]),
            .init(keyURI: "skd://k", senc: false, sizes: [24, 48, 16]),
        ]
        let fixture = Self.fixture(specs), json = Self.templateJSON(seed: 4)
        let signals = Counter(), sizeAtSignal = SizeProbe()
        let initLength = fixture.initializationLength
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        let load: AppleMusicPreparation.Load = { _, range, _ in
            guard let range else { return fixture.manifest }
            if range.lowerBound == 0 { return Data(fixture.media[range]) }
            if range.lowerBound != initLength {
                // 首分片信号即放行后续分段下载
                try await Self.waitUntil { signals.all > 0 || Task.isCancelled }
            }
            return Data(fixture.media[range])
        }
        let task = Task {
            try await AppleMusicStreamingPreparation.prepare(url: URL(string: "https://media.example/list.m3u8")!,
                                                             quality: "320k", destination: destination, load: load,
                                                             template: { _ in json }, concurrency: 1,
                                                             firstFragmentReady: { _ in
                signals.add()
                let attributes = (try? FileManager.default.attributesOfItem(atPath: destination.path)) ?? [:]
                sizeAtSignal.bytes = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            })
        }
        try await Self.waitUntil { signals.all > 0 }
        try await task.value
        XCTAssertEqual(signals.all, 1, "首分片信号只发一次")
        let finalBytes = (try FileManager.default.attributesOfItem(atPath: destination.path)[.size] as! NSNumber).int64Value
        XCTAssertGreaterThan(sizeAtSignal.bytes, 0)
        XCTAssertLessThan(sizeAtSignal.bytes, finalBytes, "信号触发时整曲尚未写完")
    }

    func testKeyCacheLimitRejectsSixtyFifthKey() async throws {
        let specs: [SegmentSpec] = (0..<65).map { .init(keyURI: "skd://key-\($0)", senc: false, sizes: [16]) }
        let fixture = Self.fixture(specs)
        var built = [String: Data]()
        for (index, spec) in specs.enumerated() { built[spec.keyURI] = Self.templateJSON(seed: UInt8(index + 1)) }
        let jsons = built
        let load: AppleMusicPreparation.Load = { _, range, _ in range.map { Data(fixture.media[$0]) } ?? fixture.manifest }
        let destination = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: destination) }
        do {
            try await AppleMusicStreamingPreparation.prepare(url: URL(string: "https://media.example/list.m3u8")!,
                                                             quality: "320k", destination: destination, load: load,
                                                             template: { uri in jsons[uri]! })
            XCTFail()
        } catch {
            XCTAssertEqual(error as? AppleMusicMediaError, AppleMusicMediaError("Apple Music 密钥数量超过限制。"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }
}
