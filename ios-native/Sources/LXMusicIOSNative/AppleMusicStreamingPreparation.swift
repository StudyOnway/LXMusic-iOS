import Foundation
import Dispatch
#if canImport(os)
import os
#endif

// T2 分相计时打点：仅 os_log debug 级，内容只有阶段名＋毫秒数（＋整片回退等无敏感
// 计数），不含 URL/密钥/模板内容，不进产品界面（BR-001）。Linux 单测工具链无 os
// 模块：同签名 no-op 桩（打点可观测性经注入回调单测覆盖，不要求断言 os_log 本身）。
#if canImport(os)
enum AppleMusicStreamTiming {
    private static let logger = Logger(subsystem: "com.snowfall.music.amstream", category: "timing")

    /// phase：url（媒体地址解析）/manifest（清单链）/init（初始化段）/key（密钥模板）
    /// /moof（分片头部）/sample（首样本写入）/fragment（首片就绪）/fallback（整片回退）。
    static func emit(phase: String, milliseconds: Int) {
        logger.debug("phase=\(phase, privacy: .public) ms=\(milliseconds, privacy: .public)")
    }

    static func milliseconds(since start: DispatchTime) -> Int {
        Int(DispatchTime.now().uptimeNanoseconds &- start.uptimeNanoseconds) / 1_000_000
    }
}
#else
enum AppleMusicStreamTiming {
    static func emit(phase: String, milliseconds: Int) {}
    static func milliseconds(since start: DispatchTime) -> Int {
        Int(DispatchTime.now().uptimeNanoseconds &- start.uptimeNanoseconds) / 1_000_000
    }
}
#endif

// AppleMusicPreparation 的流式对应物（am-streaming-decrypt T2，am-intra-segment-
// streaming T1 渐进化）：分片计划头部（moof 先行）在滑动窗口内并发预取（默认 3 路），
// 按播放顺序先写重写 moof＋mdat 头，mdat 载荷按块子 Range 流式取回、按样本边界经
// TemariTemplate 的解密流（单生产者/单消费者）解密落盘，产出 fragmented MP4
// （ftyp + moov + moof/mdat 序列），首批样本写入即发首片就绪信号；moof 先行失败
// 自动回退整片取流路径。全程无二次全量复制；取消或失败时终止在途请求并删除
// partial 输出。整文件准备路径 AppleMusicPreparation.prepare 保持原样，供下载入库使用。
enum AppleMusicStreamingPreparation {
    // 渐进取流尺寸（FR-001）：首取分片头部若干 KB 解析 moof 并自带首批载荷，mdat 余量按块续拉。
    static let headBytes = 64 * 1024
    // shortcut: headers above 2MiB use whole-fragment fallback; raise after measuring valid larger sample tables.
    static let maximumHeadBytes = 2 * 1024 * 1024
    static let chunkBytes = 256 * 1024

    // 渐进分片计划：头部字节（moof 完整 + mdat 头 + 载荷前缀）、样本表与 mdat
    // 载荷起点（data 本地坐标）。
    private struct SegmentPlan: Sendable {
        let bytes: Data
        let fragment: [AppleMusicMP4.Sample]
        let mdatBody: Int
    }

    // 模板与初始化段并行获取，失败记录供整片回退前检查。
    private final class Warmup: @unchecked Sendable {
        // 失败匣：预热任务失败时同步记录，汇合点免阻塞判别（免等待 task.result）。
        private final class Failure: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Error?
            func store(_ error: Error) { lock.lock(); value = error; lock.unlock() }
            var stored: Error? { lock.lock(); defer { lock.unlock() }; return value }
        }

        let task: Task<Data, Error>
        private let failures: Failure
        private init(task: Task<Data, Error>, failures: Failure) {
            self.task = task
            self.failures = failures
        }

        static func launch(keyURI: String, template: @escaping @Sendable (String) async throws -> Data,
                           timing: (@Sendable (String, Int) -> Void)?) -> Warmup {
            let failures = Failure()
            let launched = DispatchTime.now()
            return Warmup(task: Task {
                do {
                    let data = try await template(keyURI)
                    timing?("key", AppleMusicStreamTiming.milliseconds(since: launched))
                    return data
                }
                catch { failures.store(error); throw error }
            }, failures: failures)
        }

        func failureIfAny() -> Error? { failures.stored }
        func cancel() { task.cancel() }
    }

    // 模板预热先于计划失败时以包装错误浮出，供调用方与计划自身失败区分（不回退整片）。
    private struct WarmupFailure: Error {
        let underlying: Error
    }

    // Task.value 不传播等待者的取消，必须显式取消两个在途任务。
    private static func resolve(_ plan: Task<SegmentPlan, Error>, warmup: Warmup?) async throws -> SegmentPlan {
        try await withTaskCancellationHandler {
            try await resolveUncancelled(plan, warmup: warmup)
        } onCancel: {
            plan.cancel()
            warmup?.cancel()
        }
    }

    private static func resolveUncancelled(_ plan: Task<SegmentPlan, Error>, warmup: Warmup?) async throws -> SegmentPlan {
        guard let warmup else { return try await plan.value }
        return try await withThrowingTaskGroup(of: SegmentPlan?.self) { group in
            group.addTask { try await plan.value }
            group.addTask {
                do { _ = try await warmup.task.value; return nil }
                catch { throw WarmupFailure(underlying: error) }
            }
            var value: SegmentPlan?
            do {
                while let item = try await group.next() {
                    if let item { value = item; break }
                }
            } catch {
                plan.cancel()
                if !(error is WarmupFailure) { warmup.cancel() }
                group.cancelAll()
                if let failure = error as? WarmupFailure { throw failure.underlying }
                throw error
            }
            guard let value else {
                throw AppleMusicMediaError("Apple Music 音频数据不完整。")
            }
            group.cancelAll()
            _ = try? await group.next()
            return value
        }
    }

    // 按 box 声明补齐头部，避免大样本表触发整片下载。
    private static func segmentHead(_ file: URL, _ segment: AppleMusicHLS.Segment,
                                    load: AppleMusicPreparation.Load) async throws -> Data {
        let headLength = min(headBytes, segment.range.count)
        var head = try await load(file, segment.range.lowerBound..<(segment.range.lowerBound + headLength), headLength)
        try AppleMusicMP4.require(head.count == headLength, "Apple Music 分片头部不完整。")
        while true {
            try Task.checkCancellation()
            let needed = try AppleMusicMP4.fragmentHeadLength(head, segmentLength: segment.range.count)
            if needed <= head.count { break }
            try AppleMusicMP4.require(needed <= maximumHeadBytes, "Apple Music 分片头部超过大小限制。")
            let start = segment.range.lowerBound + head.count
            let extra = try await load(file, start..<(segment.range.lowerBound + needed), needed - head.count)
            try AppleMusicMP4.require(extra.count == needed - head.count, "Apple Music 分片头部不完整。")
            head.append(extra)
        }
        return head
    }

    private static func planSegment(_ head: Data, _ segment: AppleMusicHLS.Segment,
                                    initialization: AppleMusicMP4.Initialization) throws -> SegmentPlan {
        let plan = try AppleMusicMP4.fragmentPlan(head, base: segment.range.lowerBound, initialization: initialization)
        try AppleMusicMP4.require(plan.mdatEnd == segment.range.count, "Apple Music 分片长度与声明不符。")
        return SegmentPlan(bytes: head, fragment: plan.fragment, mdatBody: plan.mdatBody)
    }

    static func checkLimits(_ fragment: [AppleMusicMP4.Sample], samplesTotal: Int, total: Int) throws {
        try AppleMusicMP4.require(fragment.count <= AppleMusicMP4.maximumSamples - samplesTotal)
        var remaining = AppleMusicMP4.maximumAudioBytes - total
        for sample in fragment {
            try AppleMusicMP4.require(sample.size >= 0 && sample.size <= remaining, "Apple Music 曲目超过大小限制。")
            remaining -= sample.size
        }
    }

    static func prepare(url: URL, quality: String, destination: URL,
                        load: @escaping AppleMusicPreparation.Load,
                        template: @escaping @Sendable (String) async throws -> Data,
                        concurrency: Int = 3,
                        firstFragmentReady: (@Sendable (PlaybackAudioDiagnostics) -> Void)? = nil,
                        timing: (@Sendable (_ phase: String, _ milliseconds: Int) -> Void)? = nil) async throws {
        // T2 分相计时：打点仅经注入回调输出「阶段名＋毫秒数」（生产接线见
        // AppleMusicStreamTiming；计时用单调 DispatchTime——ContinuousClock 需 iOS 16，
        // 本包目标 iOS 15）。key/fallback 等非顺序阶段自带起点，不占用 lap 链。
        var phaseStart = DispatchTime.now()
        func lap(_ phase: String) {
            guard let timing else { return }
            timing(phase, AppleMusicStreamTiming.milliseconds(since: phaseStart))
            phaseStart = DispatchTime.now()
        }
        try Task.checkCancellation()
        try AppleMusicMP4.require(destination.isFileURL)
        try AppleMusicMP4.require(concurrency >= 1, "Apple Music 并发路数无效。")
        var playlistURL = url, playlist: AppleMusicHLS?
        for depth in 0..<5 {
            let bytes = try await load(playlistURL, nil, 1024 * 1024)
            try Task.checkCancellation()
            guard bytes.count <= 1024 * 1024, let text = String(data: bytes, encoding: .utf8) else {
                throw AppleMusicMediaError("Apple Music 清单无效。")
            }
            if let next = try AppleMusicHLS.variant(text, url: playlistURL, quality: quality) {
                try AppleMusicMP4.require(depth < 4 && next != playlistURL, "Apple Music 清单嵌套过深。")
                playlistURL = next
            } else { playlist = try AppleMusicHLS(text: text, url: playlistURL); break }
        }
        guard let playlist else { throw AppleMusicMediaError("Apple Music 清单无效。") }
        lap("manifest")
        let warmupKeyURI = playlist.segments.first?.keyURI
        let firstWarmup = warmupKeyURI.map { Warmup.launch(keyURI: $0, template: template, timing: timing) }
        var warmup = firstWarmup
        defer { warmup?.cancel() }
        // The playlist already has both ranges. Parsing needs the initialization, fetching the head doesn't.
        let firstSegment = playlist.segments[0]
        let headStart = DispatchTime.now()
        let firstHead = Task {
            let bytes = try await segmentHead(playlist.file, firstSegment, load: load)
            timing?("moof", AppleMusicStreamTiming.milliseconds(since: headStart))
            return bytes
        }
        defer { firstHead.cancel() }
        let initBytes = try await withTaskCancellationHandler {
            try await load(playlist.file, playlist.initialization, 2 * 1024 * 1024)
        } onCancel: { firstWarmup?.cancel(); firstHead.cancel() }
        try Task.checkCancellation()
        try AppleMusicMP4.require(initBytes.count == playlist.initialization.count)
        let initialization = try AppleMusicMP4.initialization(initBytes, quality: quality)
        lap("init")

        // 每个 keyURI 一条活跃解密流：换 key 在分片间隙 finish 并替换，模板按
        // keyURI 缓存（≤64）。所有 submit/next 都发生在本任务内，满足单生产者/
        // 单消费者契约；流生命周期覆盖整个生产与消费过程。
        var templates = [String: TemariTemplate]()
        var stream: TemariDecryptStream?, streamKey: String?
        func decryptStream(_ keyURI: String) async throws -> TemariDecryptStream {
            if let stream, streamKey == keyURI { return stream }
            stream?.finish()
            stream = nil
            streamKey = nil
            let decoder: TemariTemplate
            if let cached = templates[keyURI] { decoder = cached }
            else {
                try AppleMusicMP4.require(templates.count < 64, "Apple Music 密钥数量超过限制。")
                let json: Data
                if let pending = warmup, keyURI == warmupKeyURI {
                    // 预热消费（仅一次）：等待/失败语义与就地获取一致，取消桥接同计划路径。
                    warmup = nil
                    json = try await withTaskCancellationHandler {
                        try await pending.task.value
                    } onCancel: {
                        pending.cancel()
                    }
                } else {
                    let keyStart = DispatchTime.now()
                    json = try await template(keyURI)
                    timing?("key", AppleMusicStreamTiming.milliseconds(since: keyStart))
                }
                decoder = try TemariTemplate(json: json)
                templates[keyURI] = decoder
            }
            let created = try decoder.makeStream()
            stream = created
            streamKey = keyURI
            return created
        }

        var destinationCreated = false, completed = false
        defer {
            stream?.finish()
            if destinationCreated && !completed { try? FileManager.default.removeItem(at: destination) }
        }
        try Data().write(to: destination, options: .withoutOverwriting)
        destinationCreated = true
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        try output.write(contentsOf: initialization.ftyp + initialization.moov)

        var samplesTotal = 0, total = 0, firstFragmentSignaled = false
        func signalFirstBatch() {
            guard !firstFragmentSignaled else { return }
            firstFragmentSignaled = true
            lap("fragment")
            firstFragmentReady?(PlaybackAudioDiagnostics(codec: initialization.codec == "alac" ? "ALAC" : "AAC",
                sampleRate: Double(initialization.sampleRate), bitDepth: initialization.bitDepth, bitDepthSource: "音轨格式描述"))
        }
        // T2 分相计时：首个明文样本落盘（仅渐进路径打点；整片回退由 fallback 阶段标识）。
        var firstSampleLapped = false
        func lapFirstSample() {
            guard !firstSampleLapped else { return }
            firstSampleLapped = true
            lap("sample")
        }
        // FR-002 兜底：整片取流后按既有路径解密写盘（T2 行为）。
        func consumeWhole(_ segment: AppleMusicHLS.Segment) async throws {
            let bytes = try await load(playlist.file, segment.range, 31 * 1024 * 1024)
            try AppleMusicMP4.require(bytes.count == segment.range.count)
            let fragment = try AppleMusicMP4.fragment(bytes, base: segment.range.lowerBound, initialization: initialization)
            try checkLimits(fragment, samplesTotal: samplesTotal, total: total)
            let decryptor = try await decryptStream(segment.keyURI)
            // 每个整样本（或受保护子样本区间）提交一个解密单元，提交顺序即播放顺序。
            for sample in fragment {
                try Task.checkCancellation()
                if sample.subsamples.isEmpty {
                    try decryptor.submit(Data(bytes[sample.offset..<(sample.offset + sample.size)]))
                } else {
                    var cursor = sample.offset
                    for range in sample.subsamples {
                        cursor += range.clear
                        if range.protected > 0 {
                            try decryptor.submit(Data(bytes[cursor..<(cursor + range.protected)]))
                            cursor += range.protected
                        }
                    }
                }
            }
            total += try writeFragment(bytes, fragment: fragment, initialization: initialization,
                                       output: output) {
                guard let plain = try decryptor.next() else { throw TemariError.streamClosed }
                return plain
            }
            samplesTotal += fragment.count
            signalFirstBatch()
        }
        // FR-001 渐进：先写重写 moof＋mdat 头（尺寸自 trun 预知），头部自带载荷
        // 逐样本解密落盘并触发首片就绪信号，余量按块子 Range 续拉。
        func consumeProgressive(_ segment: AppleMusicHLS.Segment, _ plan: SegmentPlan) async throws {
            try checkLimits(plan.fragment, samplesTotal: samplesTotal, total: total)
            let decryptor = try await decryptStream(segment.keyURI)
            try writeFragmentHeader(plan.bytes, fragment: plan.fragment,
                                    initialization: initialization, output: output)
            var buffer = [UInt8](plan.bytes[plan.mdatBody...])
            var fetched = plan.bytes.count - plan.mdatBody, drop = 0, written = 0
            for sample in plan.fragment {
                try Task.checkCancellation()
                let end = sample.offset + sample.size - plan.mdatBody
                if fetched < end {
                    while fetched < end {
                        let start = segment.range.lowerBound + plan.mdatBody + fetched
                        let wanted = firstFragmentSignaled ? chunkBytes : min(chunkBytes, end - fetched)
                        let stop = min(start + wanted, segment.range.upperBound)
                        let chunk = try await load(playlist.file, start..<stop, chunkBytes)
                        try AppleMusicMP4.require(chunk.count == stop - start, "Apple Music 音频数据不完整。")
                        buffer.append(contentsOf: chunk)
                        fetched += chunk.count
                    }
                }
                // 每个整样本（或受保护子样本区间）经解密流取明文并立即落盘。
                if sample.subsamples.isEmpty {
                    let start = end - sample.size - drop
                    try decryptor.submit(Data(buffer[start..<(end - drop)]))
                    guard let plain = try decryptor.next() else { throw TemariError.streamClosed }
                    try AppleMusicMP4.require(plain.count == sample.size)
                    try output.write(contentsOf: plain)
                } else {
                    var cursor = sample.offset
                    for range in sample.subsamples {
                        if range.clear > 0 {
                            let start = cursor - plan.mdatBody - drop
                            try output.write(contentsOf: Data(buffer[start..<(start + range.clear)]))
                        }
                        cursor += range.clear
                        if range.protected > 0 {
                            let start = cursor - plan.mdatBody - drop
                            try decryptor.submit(Data(buffer[start..<(start + range.protected)]))
                            guard let plain = try decryptor.next() else { throw TemariError.streamClosed }
                            try AppleMusicMP4.require(plain.count == range.protected)
                            try output.write(contentsOf: plain)
                            cursor += range.protected
                        }
                    }
                    try AppleMusicMP4.require(cursor == sample.offset + sample.size)
                }
                written += sample.size
                lapFirstSample()
                signalFirstBatch()
                if end - drop >= chunkBytes { buffer.removeFirst(end - drop); drop = end }
            }
            signalFirstBatch()
            total += written
            samplesTotal += plan.fragment.count
        }

        let width = max(1, concurrency)
        var window: [(segment: AppleMusicHLS.Segment, plan: Task<SegmentPlan, Error>)] = []
        var pending = 0
        do {
            while true {
                while window.count < width && pending < playlist.segments.count {
                    let segment = playlist.segments[pending]
                    let isFirst = pending == 0
                    window.append((segment, Task {
                        try Task.checkCancellation()
                        let head: Data
                        if isFirst {
                            head = try await withTaskCancellationHandler { try await firstHead.value }
                                onCancel: { firstHead.cancel() }
                        } else {
                            head = try await Self.segmentHead(playlist.file, segment, load: load)
                        }
                        return try Self.planSegment(head, segment, initialization: initialization)
                    }))
                    pending += 1
                }
                guard let (segment, plan) = window.first else { break }
                try Task.checkCancellation()
                let progressive: SegmentPlan
                do {
                    progressive = try await Self.resolve(plan, warmup: warmup)
                } catch {
                    window.removeFirst()
                    // FR-002：moof 先行失败（子范围请求失败/解析失败/截断）回退整片；
                    // 取消不回退（取消后不得派发新请求），直接终止。模板预热已失败
                    // 同理：解析阶段失败直接浮出，不对已知失败密钥重复拉流。
                    if error is CancellationError || Task.isCancelled { throw error }
                    if let pendingWarmup = warmup, let failure = pendingWarmup.failureIfAny() {
                        guard failure is CancellationError else { throw failure }
                        if let key = warmupKeyURI {
                            warmup = Warmup.launch(keyURI: key, template: template, timing: timing)
                        }
                    }
                    // 头部请求失败后回退整片，已取消的模板由回退重新获取。
                    let fallbackStart = DispatchTime.now()
                    try await consumeWhole(segment)
                    timing?("fallback", AppleMusicStreamTiming.milliseconds(since: fallbackStart))
                    continue
                }
                window.removeFirst()
                try await consumeProgressive(segment, progressive)
            }
        } catch {
            for (_, plan) in window { plan.cancel() }
            for (_, plan) in window { _ = try? await plan.value }
            throw error
        }
        try Task.checkCancellation()
        try output.synchronize()
        completed = true
    }

    // 将源分片重建为明文分片头并写盘：mfhd/tfdt 原样保留，tfhd 强制
    // default-base-is-moof 并携带样本描述索引，单一 trun 携带逐样本时长/尺寸
    // （数据偏移指向本分片内 mdat 位置），加密箱（senc/PIFF uuid）不再输出；
    // mdat 头尺寸自 trun 样本尺寸总和预知，渐进路径写载荷前即可落盘。返回
    // mdat 载荷总字节数。
    @discardableResult
    private static func writeFragmentHeader(_ bytes: Data, fragment: [AppleMusicMP4.Sample],
                                            initialization: AppleMusicMP4.Initialization,
                                            output: FileHandle) throws -> Int {
        func versioned(_ kind: String, _ flags: Int, _ body: Data) throws -> Data {
            try AppleMusicMP4.make(kind, [try AppleMusicMP4.uint(flags), body])
        }
        // 渐进路径的 bytes 是截断头部：只定位首个 moof，不越过它扫描（mdat 载荷
        // 尚未在场）。整片路径的 moof 唯一性已由 fragment() 校验。
        var offset = 0, source: AppleMusicMP4.Box
        repeat {
            try AppleMusicMP4.require(offset < bytes.count)
            source = try AppleMusicMP4.box(bytes, offset)
            if source.type != "moof" { offset = source.end }
        } while source.type != "moof"
        let mfhd = try AppleMusicMP4.child(bytes, source, "mfhd")
        let trafs = try AppleMusicMP4.children(bytes, source).filter { $0.type == "traf" }
        try AppleMusicMP4.require(trafs.count == 1)
        let tfdt = try? AppleMusicMP4.child(bytes, trafs[0], "tfdt")

        var entries = Data(), payload = 0
        for sample in fragment {
            try Task.checkCancellation()
            let entry = try AppleMusicMP4.uint(sample.duration) + AppleMusicMP4.uint(sample.size)
            entries += entry
            payload += sample.size
        }
        func trun(_ offset: Int) throws -> Data {
            let head = try AppleMusicMP4.uint(fragment.count) + AppleMusicMP4.uint(offset)
            return try versioned("trun", 0x301, head + entries)
        }
        func clearMoof(_ offset: Int) throws -> Data {
            let identity = try AppleMusicMP4.uint(initialization.trackID) + AppleMusicMP4.uint(fragment[0].description)
            var parts = [try versioned("tfhd", 0x020002, identity)]
            if let tfdt { parts.append(AppleMusicMP4.raw(bytes, tfdt)) }
            parts.append(try trun(offset))
            return try AppleMusicMP4.make("moof", [AppleMusicMP4.raw(bytes, mfhd), try AppleMusicMP4.make("traf", parts)])
        }
        let probe = try clearMoof(0)
        let cleared = try clearMoof(probe.count + 8)
        try AppleMusicMP4.require(cleared.count == probe.count)
        try output.write(contentsOf: cleared)
        try output.write(contentsOf: try AppleMusicMP4.uint(payload + 8) + Data("mdat".utf8))
        return payload
    }

    // 整片路径：fragment 头落盘后逐样本写明文（渐进路径的样本写盘在
    // consumeProgressive 内逐样本进行，两者输出逐字节一致）。
    private static func writeFragment(_ bytes: Data, fragment: [AppleMusicMP4.Sample],
                                      initialization: AppleMusicMP4.Initialization, output: FileHandle,
                                      plaintext: () throws -> Data) throws -> Int {
        try writeFragmentHeader(bytes, fragment: fragment, initialization: initialization, output: output)
        var written = 0
        for sample in fragment {
            try Task.checkCancellation()
            if sample.subsamples.isEmpty {
                let plain = try plaintext()
                try AppleMusicMP4.require(plain.count == sample.size)
                try output.write(contentsOf: plain)
            } else {
                var cursor = sample.offset
                for range in sample.subsamples {
                    if range.clear > 0 { try output.write(contentsOf: Data(bytes[cursor..<(cursor + range.clear)])) }
                    cursor += range.clear
                    if range.protected > 0 {
                        let plain = try plaintext()
                        try AppleMusicMP4.require(plain.count == range.protected)
                        try output.write(contentsOf: plain)
                        cursor += range.protected
                    }
                }
                try AppleMusicMP4.require(cursor == sample.offset + sample.size)
            }
            written += sample.size
        }
        return written
    }
}
