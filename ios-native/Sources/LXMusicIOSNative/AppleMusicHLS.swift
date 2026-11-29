import Foundation

// HLS conventions adapted from KunYin v1.1.0, src/main/audio/fairplayMp4.ts (MIT).
struct AppleMusicMediaError: LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct AppleMusicHLS {
    struct Segment: Sendable {
        let range: Range<Int>
        let keyURI: String
    }
    let file: URL
    let initialization: Range<Int>
    let segments: [Segment]

    static func webURL(_ value: String, relativeTo base: URL) throws -> URL {
        guard let url = URL(string: value, relativeTo: base)?.absoluteURL,
              ["http", "https"].contains(url.scheme?.lowercased()),
              url.host != nil, url.user == nil, url.password == nil else {
            throw AppleMusicMediaError("Apple Music 媒体地址无效。")
        }
        return url
    }

    static func attributes(_ value: String) throws -> [String: String] {
        var fields = [String](), current = "", quoted = false
        for character in value {
            if character == "\"" { quoted.toggle() }
            if character == "," && !quoted { fields.append(current); current = "" }
            else { current.append(character) }
        }
        guard !quoted else { throw AppleMusicMediaError("Apple Music 清单属性不完整。") }
        fields.append(current)
        var result = [String: String]()
        for field in fields {
            let pair = field.split(separator: "=", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, result[pair[0]] == nil else { throw AppleMusicMediaError("Apple Music 清单属性无效。") }
            result[pair[0]] = pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        return result
    }

    static func variant(_ text: String, url: URL, quality: String) throws -> URL? {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        var variants: [(URL, String, Int)] = []
        var pending: [String: String]?
        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                guard pending == nil else { throw AppleMusicMediaError("Apple Music 清单缺少音轨地址。") }
                pending = try attributes(String(line.dropFirst(18)))
            } else if !line.isEmpty && !line.hasPrefix("#"), let info = pending {
                variants.append((try webURL(line, relativeTo: url), info["CODECS"] ?? "", Int(info["BANDWIDTH"] ?? "") ?? 0))
                pending = nil
            }
        }
        guard pending == nil else { throw AppleMusicMediaError("Apple Music 清单缺少音轨地址。") }
        guard !variants.isEmpty else { return nil }
        let codec = ["flac", "hires"].contains(quality) ? "alac" : "mp4a"
        var matches = variants.filter { $0.1.split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix(codec) } }
        if matches.isEmpty { matches = variants.filter { $0.1.isEmpty } }
        guard let selected = matches.max(by: { $0.2 < $1.2 }) else { throw AppleMusicMediaError("Apple Music 清单没有所选音质。") }
        return selected.0
    }

    init(text: String, url: URL) throws {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U"), text.contains("#EXT-X-ENDLIST") else {
            throw AppleMusicMediaError("Apple Music 清单不是完整曲目。")
        }
        var file: URL?, mapFile: URL?, mapRange: Range<Int>?, pending: String?, next: Int?
        var key = "", segments = [Segment]()
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-KEY:") {
                let attrs = try Self.attributes(String(line.dropFirst(11)))
                guard attrs["METHOD"] == "SAMPLE-AES", attrs["KEYFORMAT"] == "com.apple.streamingkeydelivery",
                      let uri = attrs["URI"], uri.hasPrefix("skd://"), uri.utf8.count <= 8192 else {
                    throw AppleMusicMediaError("Apple Music 加密方式不受支持。")
                }
                key = uri
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let attrs = try Self.attributes(String(line.dropFirst(11)))
                guard mapFile == nil, let uri = attrs["URI"], let bytes = attrs["BYTERANGE"] else {
                    throw AppleMusicMediaError("Apple Music 初始化段无效。")
                }
                mapFile = try Self.webURL(uri, relativeTo: url)
                mapRange = try Self.byteRange(bytes, next: 0, limit: 2 * 1024 * 1024)
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                guard pending == nil else { throw AppleMusicMediaError("Apple Music 分片缺少地址。") }
                pending = String(line.dropFirst(17))
            } else if !line.isEmpty && !line.hasPrefix("#") {
                guard let bytes = pending, !key.isEmpty, segments.count < 4096 else {
                    throw AppleMusicMediaError("Apple Music 分片信息无效。")
                }
                let target = try Self.webURL(line, relativeTo: url)
                if let file, file != target { throw AppleMusicMediaError("暂不支持多个媒体文件的 Apple Music 曲目。") }
                let range = try Self.byteRange(bytes, next: next, limit: 31 * 1024 * 1024)
                if let next, range.lowerBound < next { throw AppleMusicMediaError("Apple Music 分片范围重叠。") }
                file = target; next = range.upperBound; pending = nil
                segments.append(Segment(range: range, keyURI: key))
            }
        }
        guard pending == nil, let file, let first = segments.first else { throw AppleMusicMediaError("Apple Music 清单没有分片。") }
        if let mapFile, mapFile != file { throw AppleMusicMediaError("Apple Music 初始化段来源不一致。") }
        let initialization = mapRange ?? 0..<first.range.lowerBound
        guard !initialization.isEmpty, initialization.count <= 2 * 1024 * 1024,
              initialization.upperBound <= first.range.lowerBound else { throw AppleMusicMediaError("Apple Music 初始化段范围无效。") }
        self.file = file; self.initialization = initialization; self.segments = segments
    }

    static func byteRange(_ text: String, next: Int?, limit: Int) throws -> Range<Int> {
        let parts = text.split(separator: "@", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let length = Int(parts[0]), length > 0, length <= limit,
              let start = parts.count == 2 ? Int(parts[1]) : next, start >= 0,
              start <= Int.max - length else { throw AppleMusicMediaError("Apple Music 字节范围无效。") }
        return start..<(start + length)
    }
}
