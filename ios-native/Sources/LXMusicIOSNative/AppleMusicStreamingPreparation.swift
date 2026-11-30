import Foundation

// AppleMusicPreparation 的流式对应物（am-streaming-decrypt T2）：分片在滑动窗口内
// 并发下载，按播放顺序经 TemariTemplate 的解密流（单生产者/单消费者）解密，产出
// fragmented MP4（ftyp + moov + moof/mdat 序列）逐分片落盘，全程无二次全量复制；
// 取消或失败时终止下载任务并删除 partial 输出。整文件准备路径
// AppleMusicPreparation.prepare 保持原样，供下载入库使用。
enum AppleMusicStreamingPreparation {
    static func prepare(url: URL, quality: String, destination: URL,
                        load: @escaping AppleMusicPreparation.Load,
                        template: @escaping @Sendable (String) async throws -> Data,
                        concurrency: Int = 3,
                        firstFragmentReady: (@Sendable () -> Void)? = nil) async throws {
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
        let initBytes = try await load(playlist.file, playlist.initialization, 2 * 1024 * 1024)
        try AppleMusicMP4.require(initBytes.count == playlist.initialization.count)
        let initialization = try AppleMusicMP4.initialization(initBytes, quality: quality)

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
                decoder = try TemariTemplate(json: await template(keyURI))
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

        let width = max(1, concurrency)
        var window: [(segment: AppleMusicHLS.Segment, download: Task<Data, Error>)] = []
        var pending = 0, samplesTotal = 0, total = 0, firstFragmentSignaled = false
        do {
            while true {
                while window.count < width && pending < playlist.segments.count {
                    let segment = playlist.segments[pending]
                    window.append((segment, Task {
                        try Task.checkCancellation()
                        return try await load(playlist.file, segment.range, 31 * 1024 * 1024)
                    }))
                    pending += 1
                }
                guard let (segment, download) = window.first else { break }
                try Task.checkCancellation()
                // 下载是无结构子任务，不随本任务自动取消；经取消处理器桥接，
                // 引擎被取消时立即终止在途下载。
                let bytes = try await withTaskCancellationHandler {
                    try await download.value
                } onCancel: {
                    download.cancel()
                }
                window.removeFirst()
                try AppleMusicMP4.require(bytes.count == segment.range.count)
                let decryptor = try await decryptStream(segment.keyURI)
                let fragment = try AppleMusicMP4.fragment(bytes, base: segment.range.lowerBound, initialization: initialization)
                try AppleMusicMP4.require(fragment.count <= AppleMusicMP4.maximumSamples - samplesTotal)
                for sample in fragment {
                    try AppleMusicMP4.require(sample.size <= AppleMusicMP4.maximumAudioBytes - total, "Apple Music 曲目超过大小限制。")
                }
                // 每个整样本（或受保护子样本区间）提交一个解密单元，提交顺序即
                // 播放顺序，流按序返还明文；边取结果边写盘。
                for sample in fragment {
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
                // T4 附加式钩子：首分片完整落盘即发信号（播放链路据此提前起播，续流不中断）。
                if !firstFragmentSignaled {
                    firstFragmentSignaled = true
                    firstFragmentReady?()
                }
            }
        } catch {
            for (_, download) in window { download.cancel() }
            for (_, download) in window { _ = try? await download.value }
            throw error
        }
        try Task.checkCancellation()
        try output.synchronize()
        completed = true
    }

    // 将源分片重建为明文分片并逐样本写盘：mfhd/tfdt 原样保留，tfhd 强制
    // default-base-is-moof 并携带样本描述索引，单一 trun 携带逐样本时长/尺寸
    // （数据偏移指向本分片内 mdat 位置），加密箱（senc/PIFF uuid）不再输出。
    // 返回该分片写入的明文字节数。
    private static func writeFragment(_ bytes: Data, fragment: [AppleMusicMP4.Sample],
                                      initialization: AppleMusicMP4.Initialization, output: FileHandle,
                                      plaintext: () throws -> Data) throws -> Int {
        func versioned(_ kind: String, _ flags: Int, _ body: Data) throws -> Data {
            try AppleMusicMP4.make(kind, [try AppleMusicMP4.uint(flags), body])
        }
        let root = AppleMusicMP4.Box(type: "root", start: 0, body: 0, end: bytes.count)
        let sources = try AppleMusicMP4.children(bytes, root).filter { $0.type == "moof" }
        try AppleMusicMP4.require(sources.count == 1)
        let moof = sources[0]
        let mfhd = try AppleMusicMP4.child(bytes, moof, "mfhd")
        let trafs = try AppleMusicMP4.children(bytes, moof).filter { $0.type == "traf" }
        try AppleMusicMP4.require(trafs.count == 1)
        let tfdt = try? AppleMusicMP4.child(bytes, trafs[0], "tfdt")

        var entries = Data(), payload = 0
        for sample in fragment {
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
        var written = 0
        for sample in fragment {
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
        try AppleMusicMP4.require(written == payload)
        return written
    }
}
