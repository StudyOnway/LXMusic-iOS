import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Header measurements and explicitly labelled averages; never network throughput or decoded PCM guesses.
struct StreamingAudioMetadata: Equatable, Sendable {
    var codec: String?
    var sampleRate: Double?
    var bitDepth: Int?
    var channels: Int?
    var estimatedBitRate: Double?
    var bitDepthSource: String?
    var bitRateSource: String?
    var fileBytes: Int64?

    static let prefixLimit = 65_536

    /// 文件头启发式的适用分流：本地文件与远程直链是完整来源，头部参数可靠；
    /// 流式通道代理 URL（lx-stream://）指向持续增长中的文件，总长/平均码率
    /// 不可靠 → 跳过（通道项参数由系统音轨取得）。
    static func headerInspectionApplies(to url: URL) -> Bool {
        url.scheme?.lowercased() != StreamingMediaChannel.scheme
    }

    static func inspect(url: URL, duration: Double? = nil, session: URLSession = .shared) async throws -> Self {
        try Task.checkCancellation()
        if url.isFileURL {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init)
            let data = try file.read(upToCount: prefixLimit) ?? Data()
            try Task.checkCancellation()
            return parse(data, totalBytes: size, duration: duration)
        }
        _ = try MusicScript.webURL(url.absoluteString)
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpShouldHandleCookies = false
        request.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (data, response) = try await MusicScriptHTTP.fetch(request, session: session, limit: prefixLimit, prefixOnly: true)
        guard [200, 206].contains(response.statusCode) else { throw MusicScriptError("无法读取音频参数。") }
        let total = try totalBytes(response, received: data.count)
        return parse(data, totalBytes: total, duration: duration)
    }

    static func totalBytes(_ response: HTTPURLResponse, received: Int) throws -> Int64? {
        let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        guard encoding == nil || encoding == "identity" else { throw MusicScriptError("音频参数响应使用了内容编码。") }
        if response.statusCode == 206 {
            guard let range = response.value(forHTTPHeaderField: "Content-Range"), range.count <= 128,
                  range.hasPrefix("bytes 0-") else { throw MusicScriptError("音频参数响应范围无效。") }
            let parts = range.dropFirst(8).split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let end = Int64(parts[0]), end >= 0,
                  end < Int64.max, Int64(received) == min(Int64(prefixLimit), end + 1) else { throw MusicScriptError("音频参数响应范围无效。") }
            if let length = response.value(forHTTPHeaderField: "Content-Length"), Int64(length) != end + 1 {
                throw MusicScriptError("音频参数响应长度不一致。")
            }
            if parts[1] == "*" { return nil }
            guard let total = Int64(parts[1]), total > end else { throw MusicScriptError("音频总长度无效。") }
            return total
        }
        guard response.statusCode == 200 else { throw MusicScriptError("无法读取音频参数。") }
        guard let length = response.value(forHTTPHeaderField: "Content-Length"), let total = Int64(length),
              total > 0, total >= Int64(received) else { return nil }
        return total
    }

    static func parse(_ data: Data, totalBytes: Int64?, duration: Double? = nil) -> Self {
        let bytes = Array(data.prefix(prefixLimit))
        let total = totalBytes.flatMap { $0 > 0 && $0 >= bytes.count ? $0 : nil }
        switch MusicLinkValidator.sniff(Data(bytes)) {
        case .unrecognized, .encryptedContainer: return Self()
        default: break
        }
        var result = Self()
        result.fileBytes = total
        if let rate = average(bytes: total, duration: duration) {
            result.estimatedBitRate = rate
            result.bitRateSource = "文件大小 ÷ 时长（含容器元数据）"
        }
        var start = 0
        if bytes.starts(with: Array("ID3".utf8)) {
            guard bytes.count >= 10, bytes[6...9].allSatisfy({ $0 < 128 }) else { return result }
            let size = bytes[6...9].reduce(0) { ($0 << 7) | Int($1) }
            start = 10 + size + (bytes[3] == 4 && bytes[5] & 0x10 != 0 ? 10 : 0)
            guard start <= bytes.count else { return result }
        }
        if bytes.dropFirst(start).starts(with: Array("fLaC".utf8)) {
            return flac(bytes, start: start, total: total, fallbackDuration: duration) ?? result
        }
        if bytes.starts(with: Array("RIFF".utf8)), bytes.count >= 12,
           bytes[8..<12].elementsEqual("WAVE".utf8) {
            return wave(bytes, total: total) ?? result
        }
        // shortcut: other containers use AVFoundation parameters, extend header parsing only with format fixtures.
        return result
    }

    private static func flac(_ bytes: [UInt8], start: Int, total: Int64?, fallbackDuration: Double?) -> Self? {
        guard bytes.count - start >= 42, bytes[start + 4] & 0x7f == 0,
              be(bytes, start + 5, 3) == 34 else { return nil }
        let info = start + 8
        let minimum = be(bytes, info, 2), maximum = be(bytes, info + 2, 2)
        let packed = be(bytes, info + 10, 8)
        let sampleRate = Double(packed >> 44), bits = Int((packed >> 36) & 31) + 1
        guard minimum >= 16, maximum >= minimum, sampleRate > 0, (4...32).contains(bits) else { return nil }
        var result = Self(codec: "FLAC", sampleRate: sampleRate, bitDepth: bits,
                          channels: Int((packed >> 41) & 7) + 1, bitDepthSource: "FLAC STREAMINFO 流头", fileBytes: total)
        let samples = packed & 0x0f_ffff_ffff
        let duration = samples == 0 ? fallbackDuration : Double(samples) / sampleRate
        let durationSource = samples == 0 ? "播放器时长" : "STREAMINFO 时长"
        var offset = start + 4
        var audioOffset: Int?
        while bytes.count - offset >= 4 {
            let type = bytes[offset] & 0x7f
            guard type != 127, offset == start + 4 || type != 0 else { return result }
            let last = bytes[offset] & 0x80 != 0
            let length = Int(be(bytes, offset + 1, 3))
            guard length <= bytes.count - offset - 4 else { break }
            offset += 4 + length
            if last { audioOffset = offset; break }
        }
        if let audioOffset {
            if let total, total > audioOffset,
               let rate = average(bytes: total - Int64(audioOffset), duration: duration) {
                result.estimatedBitRate = rate
                result.bitRateSource = "FLAC 音频区大小 ÷ \(durationSource)"
            }
        } else if let rate = average(bytes: total, duration: duration) {
            result.estimatedBitRate = rate
            result.bitRateSource = "文件大小 ÷ \(durationSource)（含容器元数据）"
        }
        return result
    }

    private static func wave(_ bytes: [UInt8], total: Int64?) -> Self? {
        let riffEnd = Int(le(bytes, 4, 4)) + 8
        guard riffEnd >= 12, total.map({ $0 >= riffEnd }) ?? true else { return nil }
        var offset = 12
        while bytes.count - offset >= 8 && riffEnd - offset >= 8 {
            let length = Int(le(bytes, offset + 4, 4)), content = offset + 8
            guard length <= riffEnd - content else { return nil }
            if bytes[offset..<(offset + 4)].elementsEqual("fmt ".utf8) {
                guard length >= 16, length <= bytes.count - content else { return nil }
                var tag = le(bytes, content, 2)
                let channels = Int(le(bytes, content + 2, 2)), rate = le(bytes, content + 4, 4)
                let byteRate = le(bytes, content + 8, 4), alignment = le(bytes, content + 12, 2)
                let containerBits = Int(le(bytes, content + 14, 2))
                var validBits = containerBits
                if tag == 0xfffe {
                    guard length >= 40, le(bytes, content + 16, 2) >= 22,
                          bytes[(content + 28)..<(content + 40)].elementsEqual([0, 0, 16, 0, 128, 0, 0, 170, 0, 56, 155, 113]) else { return nil }
                    tag = le(bytes, content + 24, 4)
                    validBits = Int(le(bytes, content + 18, 2))
                }
                guard tag == 1 || tag == 3, channels > 0, rate > 0,
                      (1...64).contains(containerBits), validBits > 0, validBits <= containerBits,
                      alignment == UInt64(channels * ((containerBits + 7) / 8)), byteRate == rate * alignment,
                      tag != 3 || ([32, 64].contains(containerBits) && validBits == containerBits) else { return nil }
                return Self(codec: "PCM", sampleRate: Double(rate), bitDepth: validBits, channels: channels,
                            estimatedBitRate: Double(byteRate) * 8,
                            bitDepthSource: tag == 3 ? "WAV 浮点格式头（存储精度）" : "WAV 格式头（有效位深）",
                            bitRateSource: "WAV PCM 字节率 × 8", fileBytes: total)
            }
            guard length + (length & 1) <= bytes.count - content else { break }
            offset = content + length + (length & 1)
        }
        return nil
    }

    private static func average(bytes: Int64?, duration: Double?) -> Double? {
        guard let bytes, bytes > 0, let duration, duration.isFinite, duration > 0 else { return nil }
        let value = Double(bytes) * 8 / duration
        return value.isFinite && value > 0 ? value : nil
    }

    private static func be(_ bytes: [UInt8], _ start: Int, _ count: Int) -> UInt64 {
        bytes[start..<(start + count)].reduce(0) { ($0 << 8) | UInt64($1) }
    }

    private static func le(_ bytes: [UInt8], _ start: Int, _ count: Int) -> UInt64 {
        bytes[start..<(start + count)].reversed().reduce(0) { ($0 << 8) | UInt64($1) }
    }
}
