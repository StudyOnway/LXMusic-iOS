import Foundation

// Container/sample conventions adapted from KunYin v1.1.0 fairplayMp4.ts and appleHls.ts (MIT).
enum AppleMusicMP4 {
    struct Box { let type: String; let start, body, end: Int }
    struct Defaults { let description, size, duration: Int }
    struct Sample {
        let offset, size, duration, description: Int
        var subsamples: [(clear: Int, protected: Int)] = []
    }
    struct Initialization {
        let ftyp, moov: Data
        let defaults: [Int: Defaults]
        let ivSizes: [Int]
        let trackID, timescale, movieTimescale, frameLength: Int
        let codec: String
        let sampleRate, bitDepth: Int
    }
    static let maximumSamples = 1_000_000
    static let maximumAudioBytes = 512 * 1024 * 1024
    static let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl", "edts", "dinf", "mvex", "sinf", "schi", "wave"]

    static func require(_ condition: Bool, _ message: String = "Apple Music 音频容器无效。") throws {
        guard condition else { throw AppleMusicMediaError(message) }
    }
    static func bytes(_ data: Data, _ offset: Int, _ count: Int, limit: Int? = nil) throws {
        let end = limit ?? data.count
        try require(offset >= 0 && count >= 0 && end <= data.count && offset <= end && count <= end - offset,
                    "Apple Music 音频数据不完整。")
    }
    static func integer(_ data: Data, _ offset: Int, _ count: Int = 4, limit: Int? = nil) throws -> Int {
        try bytes(data, offset, count, limit: limit)
        var result: UInt64 = 0
        for byte in data[offset..<(offset + count)] { result = (result << 8) | UInt64(byte) }
        try require(result <= UInt64(Int.max), "Apple Music 音频字段溢出。")
        return Int(result)
    }
    static func type(_ data: Data, _ offset: Int, limit: Int? = nil) throws -> String {
        try bytes(data, offset, 4, limit: limit)
        return String(decoding: data[offset..<(offset + 4)], as: UTF8.self)
    }
    static func box(_ data: Data, _ start: Int, limit: Int? = nil) throws -> Box {
        let end = limit ?? data.count
        let size32 = try integer(data, start, limit: end)
        let kind = try type(data, start + 4, limit: end)
        let header = size32 == 1 ? 16 : 8
        let size = try size32 == 1 ? integer(data, start + 8, 8, limit: end) : (size32 == 0 ? end - start : size32)
        try require(size >= header && size <= end - start)
        return Box(type: kind, start: start, body: start + header, end: start + size)
    }
    static func children(_ data: Data, _ parent: Box, from: Int? = nil) throws -> [Box] {
        var offset = from ?? parent.body
        try bytes(data, offset, 0, limit: parent.end)
        var result = [Box]()
        while offset < parent.end {
            let child = try box(data, offset, limit: parent.end)
            result.append(child); offset = child.end
        }
        return result
    }
    static func child(_ data: Data, _ parent: Box, _ kind: String) throws -> Box {
        guard let found = try children(data, parent).first(where: { $0.type == kind }) else {
            throw AppleMusicMediaError("Apple Music 音频容器缺少必要字段。")
        }
        return found
    }
    static func find(_ data: Data, _ parent: Box, _ kind: String, depth: Int = 0) throws -> [Box] {
        try require(depth < 20)
        var result = [Box]()
        let start = parent.body + (parent.type == "stsd" ? 8 : (["enca", "alac", "mp4a"].contains(parent.type) ? 28 : 0))
        for item in try children(data, parent, from: start) {
            if item.type == kind { result.append(item) }
            if containers.contains(item.type) || ["stsd", "enca", "alac", "mp4a"].contains(item.type) {
                // alac is also the codec configuration box; descend only into audio entries.
                if ["alac", "mp4a"].contains(item.type) && parent.type != "stsd" { continue }
                result += try find(data, item, kind, depth: depth + 1)
            }
        }
        return result
    }
    static func raw(_ data: Data, _ item: Box) -> Data { Data(data[item.start..<item.end]) }
    static func uint(_ value: Int, width: Int = 4) throws -> Data {
        try require(value >= 0 && (width == 8 || UInt64(value) <= UInt64(UInt32.max)))
        return Data((0..<width).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }
    static func make(_ kind: String, _ parts: [Data]) throws -> Data {
        let size = parts.reduce(8) { $0 + $1.count }
        try require(size <= 64 * 1024 * 1024 && kind.utf8.count == 4)
        var result = try uint(size); result.append(contentsOf: kind.utf8)
        for part in parts { result.append(part) }
        return result
    }
    static func full(_ kind: String, _ body: Data) throws -> Data { try make(kind, [Data(repeating: 0, count: 4), body]) }

    static func transform(_ data: Data, _ item: Box, depth: Int = 0) throws -> Data {
        try require(depth < 20)
        if item.type == "pssh" { return Data() }
        if ["sbgp", "sgpd"].contains(item.type), ["seam", "seig"].contains(try type(data, item.body + 4, limit: item.end)) { return Data() }
        if item.type == "enca" {
            try bytes(data, item.body, 28, limit: item.end)
            var format: String?, parts = [Data(data[item.body..<(item.body + 28)])]
            for nested in try children(data, item, from: item.body + 28) {
                if nested.type == "sinf" {
                    let frma = try child(data, nested, "frma")
                    format = try type(data, frma.body, limit: frma.end)
                } else { parts.append(try transform(data, nested, depth: depth + 1)) }
            }
            guard let format, ["alac", "mp4a"].contains(format) else { throw AppleMusicMediaError("Apple Music 音频编码不受支持。") }
            return try make(format, parts)
        }
        if item.type == "stsd" {
            try bytes(data, item.body, 8, limit: item.end)
            let entries = try children(data, item, from: item.body + 8)
            try require(!entries.isEmpty && entries.count == integer(data, item.body + 4, limit: item.end))
            return try make("stsd", [Data(data[item.body..<(item.body + 8)])] + entries.map { try transform(data, $0, depth: depth + 1) })
        }
        if containers.contains(item.type) { return try make(item.type, children(data, item).map { try transform(data, $0, depth: depth + 1) }) }
        return raw(data, item)
    }

    static func initialization(_ data: Data, quality: String, encrypted: Bool = true) throws -> Initialization {
        let top = Box(type: "root", start: 0, body: 0, end: data.count)
        let ftyp = try child(data, top, "ftyp"), moov = try child(data, top, "moov")
        let tracks = try children(data, moov).filter { $0.type == "trak" }
        try require(tracks.count == 1, "暂不支持多音轨 Apple Music 媒体。")
        let trak = tracks[0], tkhd = try child(data, trak, "tkhd"), mdia = try child(data, trak, "mdia")
        let mdhd = try child(data, mdia, "mdhd"), mvhd = try child(data, moov, "mvhd"), hdlr = try child(data, mdia, "hdlr")
        try require(try type(data, hdlr.body + 8, limit: hdlr.end) == "soun")
        let trackVersion = try integer(data, tkhd.body, 1, limit: tkhd.end)
        try require(trackVersion <= 1)
        let trackID = try integer(data, tkhd.body + (trackVersion == 1 ? 20 : 12), limit: tkhd.end)
        func timescale(_ item: Box) throws -> Int {
            let version = try integer(data, item.body, 1, limit: item.end)
            try require(version <= 1)
            let value = try integer(data, item.body + (version == 1 ? 20 : 12), limit: item.end)
            try require(value > 0)
            return value
        }
        let descriptions = try find(data, moov, "stsd")
        try require(descriptions.count == 1)
        let entries = try children(data, descriptions[0], from: descriptions[0].body + 8)
        try require(!entries.isEmpty && entries.count <= 64)
        var ivSizes = [Int]()
        for entry in entries {
            if !encrypted {
                try require(["alac", "mp4a"].contains(entry.type), "Apple Music 音频编码不受支持。")
                ivSizes.append(0)
                continue
            }
            try require(entry.type == "enca")
            let tenc = try find(data, entry, "tenc")
            try require(tenc.count == 1)
            let item = tenc[0]
            try bytes(data, item.body, 8, limit: item.end)
            try require(data[item.body] <= 1 && (data[item.body] == 0 || data[item.body + 5] & 15 == 0),
                        "暂不支持跳块加密的 Apple Music 媒体。")
            let iv = Int(data[item.body + 7]); try require([0, 8, 16].contains(iv))
            ivSizes.append(iv)
        }
        var defaults = [Int: Defaults]()
        for item in try find(data, moov, "trex") {
            try bytes(data, item.body, 24, limit: item.end)
            let id = try integer(data, item.body + 4, limit: item.end)
            defaults[id] = try Defaults(description: integer(data, item.body + 8, limit: item.end),
                                        size: integer(data, item.body + 16, limit: item.end), duration: integer(data, item.body + 12, limit: item.end))
        }
        let clearMoov = try transform(data, moov), clearRoot = try box(clearMoov, 0)
        let stsd = try find(clearMoov, clearRoot, "stsd")[0]
        let clearEntries = try children(clearMoov, stsd, from: stsd.body + 8)
        let entry = clearEntries[0]
        // Key rotations may use different descriptions, but the decoded format must remain stable.
        try require(clearEntries.allSatisfy { raw(clearMoov, $0) == raw(clearMoov, entry) }, "Apple Music 曲目中途改变了音频格式。")
        var sampleRate = try integer(clearMoov, entry.body + 24, limit: entry.end) >> 16
        var bitDepth = try integer(clearMoov, entry.body + 18, 2, limit: entry.end)
        var frameLength = 0
        if entry.type == "alac" {
            guard let config = try find(clearMoov, entry, "alac").first else { throw AppleMusicMediaError("Apple Music 缺少 ALAC 参数。") }
            for offset in [0, 4, 8, 12] where config.body + offset + 24 <= config.end {
                let at = config.body + offset, frame = try integer(clearMoov, at, limit: config.end)
                let bits = Int(clearMoov[at + 5]), channels = Int(clearMoov[at + 9])
                let rate = try integer(clearMoov, at + 20, limit: config.end)
                if (1...16384).contains(frame) && (16...32).contains(bits) && (1...8).contains(channels) && rate > 0 {
                    frameLength = frame; bitDepth = bits; sampleRate = rate; break
                }
            }
            try require(frameLength > 0)
        }
        let matches = quality == "hires" ? entry.type == "alac" && (sampleRate > 48000 || bitDepth > 16) :
            quality == "flac" ? entry.type == "alac" : ["320k", "128k"].contains(quality) && entry.type == "mp4a"
        try require(matches && sampleRate > 0, "Apple Music 实际音轨与所选音质不符。")
        return try Initialization(ftyp: raw(data, ftyp), moov: clearMoov, defaults: defaults, ivSizes: ivSizes,
                                  trackID: trackID, timescale: timescale(mdhd), movieTimescale: timescale(mvhd),
                                  frameLength: frameLength, codec: entry.type, sampleRate: sampleRate, bitDepth: bitDepth)
    }

    static func fragment(_ data: Data, base: Int, initialization: Initialization) throws -> [Sample] {
        let top = Box(type: "root", start: 0, body: 0, end: data.count)
        let moofs = try children(data, top).filter { $0.type == "moof" }
        try require(moofs.count == 1)
        let moof = moofs[0]
        var mdat = try box(data, moof.end)
        while ["emsg", "prft"].contains(mdat.type) { mdat = try box(data, mdat.end) }
        try require(mdat.type == "mdat")
        return try sampleTable(data, moof: moof, base: base, mdat: mdat, initialization: initialization)
    }

    // 渐进头部计划（FR-001）：从可能截断的分片头部解析 moof 样本表；mdat 只要求
    // 头部在场，载荷区间由声明尺寸给出（data 本地坐标）。头部不完整或样本表无效
    // 时抛错，由调用方回退整片路径。
    static func fragmentPlan(_ head: Data, base: Int,
                             initialization: Initialization) throws -> (fragment: [Sample], mdatBody: Int, mdatEnd: Int) {
        var offset = 0
        repeat {
            try bytes(head, offset, 0)
            let item = try box(head, offset)
            guard item.type == "moof" else { offset = item.end; continue }
            var at = item.end
            var mdat = try declaredBox(head, at)
            while mdat.type != "mdat" {
                // 与 fragment() 的全量解析一致：mdat 之前的 emsg/prft 须完整在场。
                try require(["emsg", "prft"].contains(mdat.type))
                at = (try box(head, at)).end
                mdat = try declaredBox(head, at)
            }
            let fragment = try sampleTable(head, moof: item, base: base, mdat: mdat, initialization: initialization)
            return (fragment, mdat.body, mdat.end)
        } while true
    }

    // 读取 box 声明头：头 8/16 字节须完整在场，声明尺寸允许超出数据长度
    // （mdat 载荷将由渐进管线流式补齐）。
    private static func declaredBox(_ data: Data, _ start: Int) throws -> Box {
        try bytes(data, start, 8)
        let size32 = try integer(data, start)
        let kind = try type(data, start + 4)
        let header = size32 == 1 ? 16 : 8
        let size = try size32 == 1 ? integer(data, start + 8, 8) : size32
        try require(size32 > 0 && size >= header && size <= Int.max - start)
        return Box(type: kind, start: start, body: start + header, end: start + size)
    }

    /// Bytes needed through the mdat header, without requesting its payload.
    static func fragmentHeadLength(_ head: Data, segmentLength: Int) throws -> Int {
        var offset = 0
        while true {
            try require(offset <= segmentLength - 8)
            if head.count < offset + 8 { return offset + 8 }
            if try integer(head, offset) == 1, head.count < offset + 16 {
                try require(offset <= segmentLength - 16)
                return offset + 16
            }
            let item = try declaredBox(head, offset)
            try require(item.end <= segmentLength)
            if item.type == "mdat" { return item.body }
            offset = item.end
        }
    }

    // moof 内样本表（tfhd/trun/senc）；mdat 只提供载荷边界校验。
    private static func sampleTable(_ data: Data, moof: Box, base: Int, mdat: Box,
                                    initialization: Initialization) throws -> [Sample] {
        let trafs = try children(data, moof).filter { $0.type == "traf" }
        try require(trafs.count == 1)
        let traf = trafs[0], tfhd = try child(data, traf, "tfhd")
        let flags = try integer(data, tfhd.body, limit: tfhd.end) & 0xffffff
        let id = try integer(data, tfhd.body + 4, limit: tfhd.end)
        try require(id == initialization.trackID)
        let defaults = initialization.defaults[id]
        var at = tfhd.body + 8, origin = base + moof.start
        if flags & 1 != 0 { origin = try integer(data, at, 8, limit: tfhd.end); at += 8 }
        var description = defaults?.description ?? 1
        if flags & 2 != 0 { description = try integer(data, at, limit: tfhd.end); at += 4 }
        var duration = defaults?.duration ?? 0, size = defaults?.size ?? 0
        if flags & 8 != 0 { duration = try integer(data, at, limit: tfhd.end); at += 4 }
        if flags & 16 != 0 { size = try integer(data, at, limit: tfhd.end); at += 4 }
        if flags & 32 != 0 { try bytes(data, at, 4, limit: tfhd.end) }
        try require(description > 0 && description <= initialization.ivSizes.count)
        var samples = [Sample](), nextOffset: Int?
        for run in try children(data, traf).filter({ $0.type == "trun" }) {
            let flags = try integer(data, run.body, limit: run.end) & 0xffffff
            let count = try integer(data, run.body + 4, limit: run.end)
            try require(count > 0 && count <= maximumSamples - samples.count)
            var cursor = run.body + 8, offset: Int
            if flags & 1 != 0 {
                let value = try integer(data, cursor, limit: run.end)
                let relative = Int(Int32(bitPattern: UInt32(value)))
                let (sum, overflow) = origin.addingReportingOverflow(relative)
                try require(!overflow && sum >= base)
                offset = sum - base; cursor += 4
            } else { offset = nextOffset ?? mdat.body }
            if flags & 4 != 0 { cursor += 4 }
            let width = [0x100, 0x200, 0x400, 0x800].filter { flags & $0 != 0 }.count * 4
            try bytes(data, cursor, 0, limit: run.end)
            try require(width == 0 ? count <= data.count : count <= (run.end - cursor) / width)
            for _ in 0..<count {
                var sampleDuration = duration, sampleSize = size
                if flags & 0x100 != 0 { sampleDuration = try integer(data, cursor, limit: run.end); cursor += 4 }
                if flags & 0x200 != 0 { sampleSize = try integer(data, cursor, limit: run.end); cursor += 4 }
                if flags & 0x400 != 0 { cursor += 4 }
                if flags & 0x800 != 0 { try require(try integer(data, cursor, limit: run.end) == 0); cursor += 4 }
                if sampleDuration == 0 { sampleDuration = initialization.frameLength }
                try require(sampleSize > 0 && sampleDuration > 0 && offset >= mdat.body && offset <= mdat.end && sampleSize <= mdat.end - offset,
                            "Apple Music 音频样本越界。")
                if let previous = samples.last { try require(offset >= previous.offset + previous.size) }
                samples.append(Sample(offset: offset, size: sampleSize, duration: sampleDuration, description: description))
                offset += sampleSize
            }
            try require(cursor == run.end)
            nextOffset = offset
        }
        try require(!samples.isEmpty)
        let piff = Data([0xa2,0x39,0x4f,0x52,0x5a,0x9b,0x4f,0x14,0xa2,0x44,0x6c,0x42,0x7c,0x64,0x8d,0xf4])
        let encryption = try children(data, traf).filter { item in
            item.type == "senc" || (item.type == "uuid" && item.end - item.body >= 16 && Data(data[item.body..<(item.body + 16)]) == piff)
        }
        try require(encryption.count <= 1)
        if let senc = encryption.first {
            let body = senc.body + (senc.type == "uuid" ? 16 : 0)
            let flags = try integer(data, body, limit: senc.end) & 0xffffff
            try require(flags & ~2 == 0 && integer(data, body + 4, limit: senc.end) == samples.count)
            let iv = initialization.ivSizes[description - 1]
            var decoded: [[(clear: Int, protected: Int)]]?
            for candidate in [iv, 0, 8, 16] {
                var cursor = body + 8, patterns = [[(clear: Int, protected: Int)]]()
                do {
                    for sample in samples {
                        try bytes(data, cursor, candidate, limit: senc.end); cursor += candidate
                        var ranges = [(clear: Int, protected: Int)](), total = 0
                        if flags & 2 != 0 {
                            let count = try integer(data, cursor, 2, limit: senc.end); cursor += 2
                            try require(count <= (senc.end - cursor) / 6)
                            for _ in 0..<count {
                                let clear = try integer(data, cursor, 2, limit: senc.end), protected = try integer(data, cursor + 2, limit: senc.end)
                                try require(total <= sample.size && clear <= sample.size - total && protected <= sample.size - total - clear)
                                total += clear + protected; ranges.append((clear, protected)); cursor += 6
                            }
                        }
                        patterns.append(ranges)
                    }
                    try require(cursor == senc.end)
                    decoded = patterns; break
                } catch { continue }
            }
            guard let decoded else { throw AppleMusicMediaError("Apple Music 子样本信息无效。") }
            for index in samples.indices { samples[index].subsamples = decoded[index] }
        }
        return samples
    }

    static func decrypt(_ data: Data, sample: Sample, using decrypt: (Data) throws -> Data) throws -> Data {
        try bytes(data, sample.offset, sample.size)
        var plain = Data(data[sample.offset..<(sample.offset + sample.size)])
        if sample.subsamples.isEmpty {
            let output = try decrypt(plain); try require(output.count == sample.size); return output
        }
        var offset = 0
        for range in sample.subsamples {
            try require(range.clear <= plain.count - offset)
            offset += range.clear
            try require(range.protected <= plain.count - offset)
            let end = offset + range.protected
            if range.protected > 0 {
                let result = try decrypt(Data(plain[offset..<end]))
                try require(result.count == range.protected)
                plain.replaceSubrange(offset..<end, with: result)
            }
            offset = end
        }
        return plain
    }

    static func header(_ initialization: Initialization, samples: [Sample]) throws -> Data {
        try require(!samples.isEmpty && samples.count <= maximumSamples)
        var bytes = 0, duration = 0
        for sample in samples {
            try require(sample.size > 0 && sample.size <= maximumAudioBytes - bytes && sample.duration > 0 && sample.duration <= Int(UInt32.max) - duration)
            bytes += sample.size; duration += sample.duration
        }
        let scaled = Double(duration) * Double(initialization.movieTimescale) / Double(initialization.timescale)
        try require(scaled.isFinite && scaled <= Double(UInt32.max))
        let movieDuration = Int(scaled.rounded())
        let data = initialization.moov, root = try box(data, 0)
        let trak = try child(data, root, "trak"), mdia = try child(data, trak, "mdia"), minf = try child(data, mdia, "minf")
        let stbl = try child(data, minf, "stbl"), stsd = try child(data, stbl, "stsd")
        func withDuration(_ item: Box, _ value: Int) throws -> Data {
            var result = raw(data, item)
            let version = try integer(data, item.body, 1, limit: item.end)
            try require(version <= 1)
            let offset = item.body - item.start + (version == 1 ? (item.type == "tkhd" ? 28 : 24) : (item.type == "tkhd" ? 20 : 16))
            let width = version == 1 ? 8 : 4
            try Self.bytes(result, offset, width)
            result.replaceSubrange(offset..<(offset + width), with: try uint(value, width: width))
            return result
        }
        func build(offset: Int) throws -> Data {
            var runs = [(count: Int, duration: Int)](), chunks = [(first: Int, description: Int)]()
            var sizes = try uint(0), offsets = try uint(samples.count), cursor = offset
            sizes.append(try uint(samples.count))
            for (index, sample) in samples.enumerated() {
                if runs.last?.duration == sample.duration { runs[runs.count - 1].count += 1 }
                else { runs.append((1, sample.duration)) }
                if chunks.last?.description != sample.description { chunks.append((index + 1, sample.description)) }
                sizes.append(try uint(sample.size)); offsets.append(try uint(cursor)); cursor += sample.size
            }
            var timing = try uint(runs.count), mapping = try uint(chunks.count)
            for run in runs { timing.append(try uint(run.count)); timing.append(try uint(run.duration)) }
            for chunk in chunks { mapping.append(try uint(chunk.first)); mapping.append(try uint(1)); mapping.append(try uint(chunk.description)) }
            let table = try make("stbl", [raw(data, stsd), full("stts", timing), full("stsz", sizes), full("stsc", mapping), full("stco", offsets)])
            let minfParts = try children(data, minf).filter { $0.type != "stbl" }.map { raw(data, $0) }
            let mdiaParts = try children(data, mdia).filter { !["mdhd", "minf"].contains($0.type) }.map { raw(data, $0) }
            let newMdia = try make("mdia", [withDuration(child(data, mdia, "mdhd"), duration)] + mdiaParts + [make("minf", minfParts + [table])])
            return try make("moov", [withDuration(child(data, root, "mvhd"), movieDuration), make("trak", [withDuration(child(data, trak, "tkhd"), movieDuration), newMdia])])
        }
        let probe = try build(offset: 0)
        let moov = try build(offset: initialization.ftyp.count + probe.count + 8)
        try require(moov.count == probe.count)
        var header = initialization.ftyp; header.append(moov)
        header.append(try uint(bytes + 8)); header.append(contentsOf: "mdat".utf8)
        return header
    }
}
