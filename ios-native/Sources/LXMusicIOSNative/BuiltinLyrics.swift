import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum BuiltinLyricsError: LocalizedError, Equatable {
    case noLyrics, unsupportedFormat

    var errorDescription: String? {
        switch self {
        case .noLyrics: "该站点没有这首歌的歌词。"
        case .unsupportedFormat: "该站点只提供不支持的歌词格式。"
        }
    }
}

struct BuiltinLyrics: Sendable {
    private let catalog: NativeCatalog
    private let transport: NativeCatalog.Transport

    init(transport: @escaping NativeCatalog.Transport = { try await URLSession.shared.data(for: $0) }) {
        self.transport = transport
        self.catalog = NativeCatalog(transport: transport)
    }

    func lyric(for item: CatalogItem) async throws -> String {
        guard item.kind == .song, !item.key.isEmpty, !item.key.hasPrefix("local:") else {
            throw NativeCatalogError.unsupported
        }
        let text: String = switch item.site {
        case .kw: try await kuwo(item.key)
        case .kg: try await kugou(item.fields["hash"] ?? item.key)
        case .tx: try await qq(item.fields["songmid"] ?? item.key)
        case .wy: try await netease(item.key)
        case .mg: try await migu(item)
        case .am: try await matchingLyrics(for: item)
        }
        return try Self.checkedText(text)
    }

    private func matchingLyrics(for item: CatalogItem) async throws -> String {
        guard !MusicSourceMatcher.normalized(item.title).isEmpty, !MusicSourceMatcher.normalized(item.subtitle).isEmpty else {
            throw BuiltinLyricsError.noLyrics
        }
        for site in [MusicSite.wy, .tx, .kw] {
            try Task.checkCancellation()
            do {
                let songs = try await catalog.search(MusicSourceMatcher.searchQuery(for: item), site: site, kind: .song)
                guard let song = MusicSourceMatcher.lyricMatch(songs, for: item) else { continue }
                let raw = try await lyric(for: song)
                if !Self.timedLines(from: raw).isEmpty { return raw }
            } catch is CancellationError { throw CancellationError() }
            catch { try Task.checkCancellation() }
        }
        throw BuiltinLyricsError.noLyrics
    }

    /// 字级歌词原文（FR-033 原生直连，实测取证 2026-11-22）：网易 yrc 明文直连（POST
    /// /api/song/lyric/v1 带 `yv=1`，Content-Type 必须 x-www-form-urlencoded，
    /// application/json 会被 400 拒绝）；QQ qrc 密文直连（musicu.fcg GetPlayLyricInfo，
    /// songMID 直取 + 空 names/interval 即可用，data.lyric 为大写 hex）；酷狗 krc 密文
    /// 直连（download fmt=krc，"krc1" 魔数）。解密链见 KaraokeDecryptor；酷我/咪咕无
    /// 字级直连接口 → unsupported，上层回退逐行。
    func wordLyric(for item: CatalogItem) async throws -> String {
        guard item.kind == .song, !item.key.isEmpty, !item.key.hasPrefix("local:") else {
            throw NativeCatalogError.unsupported
        }
        let text: String = switch item.site {
        case .kg: try await kugouKrc(item.fields["hash"] ?? item.key)
        case .tx: try await qqQrc(item.fields["songmid"] ?? item.key)
        case .wy: try await neteaseYrc(item.key)
        case .kw, .mg, .am: throw NativeCatalogError.unsupported
        }
        return text
    }

    /// 网易 yrc 明文（解析见 KaraokeLyrics.parse(yrc:)）。
    private func neteaseYrc(_ id: String) async throws -> String {
        let row = try await catalog.post("https://music.163.com/api/song/lyric/v1",
            body: Data("id=\(id)&yv=1".utf8),
            headers: ["Content-Type": "application/x-www-form-urlencoded", "Referer": "https://music.163.com/"])
        try row.check("code", equals: "200")
        guard let text = row.at("yrc.lyric") as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BuiltinLyricsError.noLyrics
        }
        return text
    }

    /// QQ qrc 密文（解密见 KaraokeDecryptor.qqQrc；解析见 KaraokeLyrics.parse(qrc:)）。
    /// qrc_t = 0 = 站点只提供逐行 lrc（无加密逐字）→ unsupportedFormat（通道未命中）。
    private func qqQrc(_ songmid: String) async throws -> String {
        let param: [String: Any] = [
            "albumName": "", "crypt": 1, "ct": 19, "cv": 2111, "interval": 0,
            "lrc_t": 0, "qrc": 1, "qrc_t": 0, "roma": 1, "roma_t": 0, "singerName": "",
            "songMID": songmid, "songName": "", "trans": 1, "trans_t": 0, "type": 0,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: [
            "music.musichallSong.PlayLyricInfo": [
                "method": "GetPlayLyricInfo", "module": "music.musichallSong.PlayLyricInfo", "param": param,
            ],
        ])).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let result = try await catalog.get("https://u.y.qq.com/cgi-bin/musicu.fcg",
            ["g_tk": "5381", "data": data], referer: "https://y.qq.com/")
        try result.check("code", equals: "0")
        guard let payload = result["music.musichallSong.PlayLyricInfo"] as? CatalogRow,
              let row = payload["data"] as? CatalogRow else { throw NativeCatalogError.malformed }
        try payload.check("code", equals: "0")
        guard row.text("qrc_t") != "0" else { throw BuiltinLyricsError.unsupportedFormat }
        guard let hex = row["lyric"] as? String, !hex.isEmpty else { throw BuiltinLyricsError.noLyrics }
        guard let text = KaraokeDecryptor.qqQrc(hex) else { throw NativeCatalogError.malformed }
        return text
    }

    /// 酷狗 krc 密文（解密见 KaraokeDecryptor.kugouKrc；解析见 KaraokeLyrics.parse(kwlrc:)）。
    private func kugouKrc(_ hash: String) async throws -> String {
        let candidate = try await kugouCandidate(hash)
        let result = try await catalog.get("https://lyrics.kugou.com/download",
            ["ver": "1", "client": "mobi", "id": candidate.id, "accesskey": candidate.accessKey, "fmt": "krc", "charset": "utf8"])
        try result.check("status", equals: "200")
        if result["error_code"] != nil { try result.check("error_code", equals: "0") }
        // contenttype=2 = 站点只回逐行明文（无 krc 密文）→ unsupportedFormat（通道未命中）。
        guard result.text("fmt") == "krc", result.text("contenttype") == "0",
              let content = result["content"] as? String, let data = Data(base64Encoded: content) else {
            throw BuiltinLyricsError.unsupportedFormat
        }
        guard let text = KaraokeDecryptor.kugouKrc(data) else { throw NativeCatalogError.malformed }
        return text
    }

    /// 官方翻译轨（T9/FR-304 统一取词）：按站点取逐行官方翻译并解析为带时刻的译文行
    /// （网易 tlyric / QQ trans / 酷狗 krc 翻译块）；站点无官方翻译轨接口或回包无译文
    /// 一律抛 `noLyrics`（= 官方轨未命中，上层走 iOS 18 离线翻译兜底）。
    /// BR-302：结果只进视图层内存状态，不写回歌词缓存/持久化。
    func translationTrack(for item: CatalogItem) async throws -> [LyricLine] {
        guard item.kind == .song, !item.key.isEmpty, !item.key.hasPrefix("local:") else {
            throw NativeCatalogError.unsupported
        }
        let lines: [LyricLine] = switch item.site {
        case .wy: Self.timedLines(from: try await neteaseTranslation(item.key))
        case .tx: Self.timedLines(from: try await qqTranslation(item.fields["songmid"] ?? item.key))
        case .kg: try await kugouTranslationTrack(item.fields["hash"] ?? item.key)
        case .kw, .mg, .am: throw BuiltinLyricsError.noLyrics
        }
        guard !lines.isEmpty else { throw BuiltinLyricsError.noLyrics }
        return lines
    }

    /// 网易 tlyric：逐行歌词同一 GET 端点带 `tv=-1`，译文在 `tlyric.lyric`（LRC 带时间戳）。
    private func neteaseTranslation(_ id: String) async throws -> String {
        let result = try await catalog.get("https://music.163.com/api/song/lyric", ["id": id, "lv": "-1", "tv": "-1"], referer: "https://music.163.com/")
        try result.check("code", equals: "200")
        guard let text = result.at("tlyric.lyric") as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw BuiltinLyricsError.noLyrics }
        return text
    }

    /// QQ trans：fcg_query_lyric_new.fcg 回包 `trans` 字段（nobase64=1 时同为明文 LRC；
    /// 与 lyric 同请求形态，站点无翻译时为空/缺失）。
    private func qqTranslation(_ id: String) async throws -> String {
        let idKey = id.allSatisfy(\.isNumber) ? "musicid" : "songmid"
        let result = try await catalog.get("https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg",
            [idKey: id, "g_tk": "5381", "format": "json", "nobase64": "1", "inCharset": "utf8", "outCharset": "utf-8", "platform": "yqq"],
            referer: "https://y.qq.com/portal/player.html")
        try result.check("code", equals: "0")
        for key in ["retcode", "subcode"] where result[key] != nil { try result.check(key, equals: "0") }
        guard let text = result["trans"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw BuiltinLyricsError.noLyrics }
        return text
    }

    /// 酷狗 krc 翻译块：解密产物为 kwlrc（`[language:]` 标签带逐行翻译）或 content 变体
    /// （`trans,` 块），两种解析均可承接（见 KaraokeLyrics.parse(kwlrc:)/parse(krc:)）。
    private func kugouTranslationTrack(_ hash: String) async throws -> [LyricLine] {
        let text = try await kugouKrc(hash)
        let lyrics = KaraokeLyrics.parse(kwlrc: text) ?? KaraokeLyrics.parse(krc: text)
        let track = lyrics?.translationTrack ?? []
        guard !track.isEmpty else { throw BuiltinLyricsError.noLyrics }
        return track
    }

    private func kuwo(_ id: String) async throws -> String {
        let result = try await catalog.get("https://www.kuwo.cn/openapi/v1/www/lyric/getlyric", ["musicId": id], referer: "https://www.kuwo.cn/")
        try result.check("code", equals: "200")
        return try result.list("data.lrclist").map { row in
            guard let seconds = Double(row.text("time")), seconds >= 0,
                  let ms = Int(exactly: (seconds * 1_000).rounded()),
                  let line = row["lineLyric"] as? String else { throw NativeCatalogError.malformed }
            return String(format: "[%02lld:%02lld.%03lld]", Int64(ms / 60_000), Int64(ms / 1_000 % 60), Int64(ms % 1_000)) + line
        }.joined(separator: "\n")
    }

    private func kugou(_ hash: String) async throws -> String {
        let candidate = try await kugouCandidate(hash)
        let result = try await catalog.get("https://lyrics.kugou.com/download",
            ["ver": "1", "client": "pc", "id": candidate.id, "accesskey": candidate.accessKey, "fmt": "lrc", "charset": "utf8"])
        try result.check("status", equals: "200")
        if result["error_code"] != nil { try result.check("error_code", equals: "0") }
        guard result.text("fmt") == "lrc", let content = result["content"] as? String,
              let data = Data(base64Encoded: content), let text = String(data: data, encoding: .utf8) else { throw NativeCatalogError.malformed }
        return text
    }

    /// 逐行/字级共用的酷狗歌词候选定位（hash → id + accesskey）。
    private func kugouCandidate(_ hash: String) async throws -> (id: String, accessKey: String) {
        // A title search can return lyrics for an entirely different recording.
        guard hash.utf8.count == 32, hash.allSatisfy(\.isHexDigit) else { throw NativeCatalogError.malformed }
        let search = try await catalog.get("https://lyrics.kugou.com/search", ["ver": "1", "client": "pc", "man": "yes", "lrctxt": "1", "hash": hash])
        try search.check("status", equals: "200")
        guard let first = try search.list("candidates").first else { throw BuiltinLyricsError.noLyrics }
        let id = first.text("id"), key = first.text("accesskey")
        guard !id.isEmpty, !key.isEmpty else { throw NativeCatalogError.malformed }
        return (id, key)
    }

    private func qq(_ id: String) async throws -> String {
        let idKey = id.allSatisfy(\.isNumber) ? "musicid" : "songmid"
        let result = try await catalog.get("https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg",
            [idKey: id, "g_tk": "5381", "format": "json", "nobase64": "1", "inCharset": "utf8", "outCharset": "utf-8", "platform": "yqq"],
            referer: "https://y.qq.com/portal/player.html")
        try result.check("code", equals: "0")
        for key in ["retcode", "subcode"] where result[key] != nil { try result.check(key, equals: "0") }
        guard let text = result["lyric"] as? String else { throw NativeCatalogError.malformed }
        return text
    }

    private func netease(_ id: String) async throws -> String {
        let result = try await catalog.get("https://music.163.com/api/song/lyric", ["id": id, "lv": "-1"], referer: "https://music.163.com/")
        try result.check("code", equals: "200")
        if result["nolyric"] as? Bool == true || result["uncollected"] as? Bool == true { throw BuiltinLyricsError.noLyrics }
        guard let text = result.at("lrc.lyric") as? String else { throw NativeCatalogError.malformed }
        return Self.repairedLegacyTimestamps(text)
    }

    private func migu(_ item: CatalogItem) async throws -> String {        var path = item.fields["lrcUrl"] ?? ""
        if path.isEmpty {
            var query = ["resourceType": "2"]
            if let copyright = item.fields["copyrightId"], !copyright.isEmpty { query["copyrightId"] = copyright }
            else { query["resourceId"] = item.fields["songmid"] ?? item.key }
            let result = try await catalog.get("https://c.musicapp.migu.cn/MIGUM2.0/v1.0/content/resourceinfo.do", query)
            try result.check("code", equals: "000000")
            guard let row = try result.list("resource").first else { throw BuiltinLyricsError.noLyrics }
            path = row.text("lrcUrl")
            if path.isEmpty {
                if !row.text("mrcUrl", "trcUrl").isEmpty { throw BuiltinLyricsError.unsupportedFormat }
                throw BuiltinLyricsError.noLyrics
            }
        }
        guard var parts = URLComponents(string: path), let host = parts.host?.lowercased(),
              host.hasSuffix(".migu.cn"), [nil, "http", "https"].contains(parts.scheme?.lowercased()),
              parts.user == nil, parts.password == nil, parts.port == nil else { throw NativeCatalogError.malformed }
        parts.scheme = "https"
        guard let url = parts.url else { throw NativeCatalogError.malformed }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("https://app.c.nf.migu.cn/", forHTTPHeaderField: "Referer")
        request.setValue("0146921", forHTTPHeaderField: "channel")
        try Task.checkCancellation()
        let (data, response) = try await transport(request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw NativeCatalogError.unavailable }
        guard response.mimeType != "text/html", response.mimeType != "application/json",
              let text = String(data: data, encoding: .utf8) else { throw NativeCatalogError.malformed }
        if let first = text.first(where: { !$0.isWhitespace }), first == "{" || first == "[",
           (try? JSONSerialization.jsonObject(with: data)) != nil { throw NativeCatalogError.malformed }
        return text
    }

    /// NetEase legacy timestamps `[mm:ss:cc|ccc]` cannot be parsed by lrc-file-parser
    /// (its timeExp only matches dotted fractions), so rewrite them to dotted form.
    /// Mirrors lrc-file-parser 2.5.0 time semantics (lyswhut/lrc-file-parser commit 103e29a7,
    /// "fix: improve millisecond time parsing logic"): a fractional part is 2-digit
    /// centiseconds (x10 to milliseconds) or 3-digit milliseconds (kept as-is). Emitting the
    /// canonical 3-digit millisecond form keeps the value unambiguous regardless of the
    /// parser's whole-file ms/centiseconds mode inference. Components accept 1-3 digits like
    /// upstream's grammar; 1-digit fractions and 4-component tags stay untouched there, as
    /// upstream drops those lines too.
    private static func repairedLegacyTimestamps(_ text: String) -> String {
        let regex = try! NSRegularExpression(pattern: #"\[(\d{1,3}):(\d{1,3}):(\d{2,3})\]"#)
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }
        var repaired = ""
        var cursor = text.startIndex
        for match in matches {
            guard let full = Range(match.range, in: text),
                  let minutes = Range(match.range(at: 1), in: text),
                  let seconds = Range(match.range(at: 2), in: text),
                  let fraction = Range(match.range(at: 3), in: text) else { continue }
            let milliseconds = text.distance(from: fraction.lowerBound, to: fraction.upperBound) == 2 ? text[fraction] + "0" : text[fraction]
            repaired += String(text[cursor..<full.lowerBound]) + "[\(text[minutes]):\(text[seconds]).\(milliseconds)]"
            cursor = full.upperBound
        }
        repaired += String(text[cursor...])
        return repaired
    }

    private static func checkedText(_ raw: String) throws -> String {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        // A CDN may serve an HTML/JSON error document with HTTP 200.
        if text.hasPrefix("<") || text.utf8.contains(0) { throw NativeCatalogError.malformed }
        let words = text.replacingOccurrences(of: #"(?m)^(?:\[(?:\d+:\d+(?:[.:]\d+)?|[a-zA-Z]+:[^\]\n]*)\]\s*)+"#, with: "", options: .regularExpression)
        let absent = ["暂无歌词", "暂时没有歌词", "纯音乐，请欣赏", "纯音乐，请您欣赏"]
        guard words.components(separatedBy: "\n").contains(where: {
            let line = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !line.isEmpty && !absent.contains(line)
        }) else { throw BuiltinLyricsError.noLyrics }
        return text
    }

    // MARK: - 同步歌词解析（纯函数，Linux 可测）

    /// 一行歌词：`time` 为该行起始秒（LRC 时间标签），静态文本行（无时间戳）为 nil。
    struct LyricLine: Equatable, Sendable {
        let time: Double?
        let text: String
    }

    private static let timeTag = try! NSRegularExpression(pattern: #"^\[(\d+):(\d+)(?:\.(\d+))?\]"#)
    private static let metaTag = try! NSRegularExpression(pattern: #"^\[[a-zA-Z]+:[^\]\n]*\]"#)
    /// LRC 全局偏移标签 `[offset:±毫秒]`（大小写不敏感，允许 +/− 前缀；仅取全文首个）。
    private static let offsetTag = try! NSRegularExpression(pattern: #"\[offset:([+-]?\d+)\]"#, options: .caseInsensitive)
    private static let lineTrim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))

    static func normalizedLineBreaks(_ text: String) -> String {
        text.replacingOccurrences(of: #"\\r\\n|\\[nr]|<br\s*/?>|\R"#, with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"(?<=[^\s\]])[\t ]*(?=\[\d+:\d+(?:[.:]\d+)?\])"#, with: "\n", options: .regularExpression)
    }

    /// 把整段歌词文本解析为歌词行（播放页同步歌词与歌词页共用）：
    /// - 行首连续的 LRC 标签被剥掉只留文本：时间标签 `[分:秒(.小数)]` 逐个生效——多时间标签行
    ///   展开为多行同文本（上游 lrc-file-parser 2.5.0 语义），元数据标签 `[ti:…]` 仅剥离；
    ///   时间语义与上游一致——冒号毫秒 `[mm:ss:cc|ccc]` 先经 `repairedLegacyTimestamps` 修复为
    ///   点分形式，小数部分按十进制位权解释（2 位=厘秒、3 位=毫秒），上游会丢弃的形态保持原样
    ///   （4 段标签=静态文本、无小数标签=时间行——我们不跟随上游丢弃）。
    /// - 同刻合并只保留该时刻首个文本（含行内重复标签与跨行同刻）：对应上游按时刻并入
    ///   extendedLyrics 的合并语义，本模型无扩展行概念 → 后续文本不保留。
    /// - 全局偏移标签 `[offset:±毫秒]` 只取全文首个，作用于全部时间标签（含多标签行的每个时间）：
    ///   **有效行时间 = 原时间 − offset/1000，正偏移 = 歌词提前显示、负偏移 = 延后**
    ///   （减法应用，与 lrc-file-parser / LX 桌面惯例一致）；非法值（非 ±纯数字）忽略，
    ///   无标签时不偏移、行为与旧版完全一致。
    /// - 无时间戳行 `time` 为 nil；全部行都无时间戳时整体为静态文本（time 全 nil）。
    /// - 时间行按时间稳定排序，无时间戳行保持原顺序附在末尾；
    ///   空文本行（含纯时间戳的间奏行）不保留。
    static func timedLines(from text: String) -> [LyricLine] {
        let normalized = repairedLegacyTimestamps(normalizedLineBreaks(text))
        let offset = offsetTag.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized))
            .flatMap { match in Range(match.range(at: 1), in: normalized) }
            .flatMap { Double(normalized[$0]).map { $0 / 1_000 } } ?? 0 // 毫秒 → 秒；正=提前（减法应用）
        var lines: [LyricLine] = []
        var seenInstants = Set<Double>() // 同刻去重：只保留该时刻首个文本
        for raw in normalized.components(separatedBy: "\n") {
            let trimmed = raw.trimmingCharacters(in: lineTrim)
            var rest = trimmed[...]
            var times: [Double] = []
            // Examine one tag at a time; copying the full remaining line per tag is quadratic.
            while rest.first == "[", let end = rest.firstIndex(of: "]") {
                let tag = String(rest[...end])
                let range = NSRange(tag.startIndex..., in: tag)
                if let match = timeTag.firstMatch(in: tag, range: range), let seconds = tagSeconds(match, in: tag) {
                    times.append(seconds - offset)
                } else if metaTag.firstMatch(in: tag, range: range) == nil {
                    break
                }
                rest = rest[rest.index(after: end)...]
            }
            let content = rest.replacingOccurrences(of: #"<\d+:\d+(?:[.:]\d+)?>"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: lineTrim)
            guard !content.isEmpty else { continue }
            if times.isEmpty {
                lines.append(LyricLine(time: nil, text: content))
            } else {
                for time in times where !seenInstants.contains(time) {
                    seenInstants.insert(time)
                    lines.append(LyricLine(time: time, text: content))
                }
            }
        }
        return lines.enumerated().sorted {
            ($0.element.time ?? .infinity, $0.offset) < ($1.element.time ?? .infinity, $1.offset)
        }.map(\.element)
    }

    /// 当前应高亮的行：最后一个 `time ≤ position + 0.3` 的行（0.3 秒提前量）；
    /// position 早于首个时间行返回首行（时间行），超出末尾返回最后一个带时间的行；
    /// 无时间行（静态文本）返回 nil。纯函数，行序以 `timedLines` 输出为准。
    static func currentLineIndex(in lines: [LyricLine], at position: Double) -> Int? {
        let lead = position + 0.3
        var current: Int?
        for (index, line) in lines.enumerated() where line.time != nil {
            if lead < line.time! { break }
            current = index
        }
        return current ?? lines.firstIndex { $0.time != nil }
    }

    /// `[分:秒(.小数)]` → 秒；小数部分按十进制位权（与 lrc-file-parser 的厘秒/毫秒语义一致）。
    private static func tagSeconds(_ match: NSTextCheckingResult, in text: String) -> Double? {
        guard let minutes = Range(match.range(at: 1), in: text), let seconds = Range(match.range(at: 2), in: text),
              let m = Double(text[minutes]), let s = Double(text[seconds]) else { return nil }
        let fraction = Range(match.range(at: 3), in: text).map { Double("0.\(text[$0])") ?? 0 } ?? 0
        return m * 60 + s + fraction
    }
}
