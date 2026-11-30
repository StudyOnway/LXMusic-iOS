import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 自动换源的纯函数匹配器：在候选站点搜索结果里找与原曲同名的候选。
/// 标题归一化（全角→半角、trim/折叠空白/小写）并剥除常见版本括注
/// （feat./Live/Remix/Deluxe/Explicit/伴奏等）后完全相等才算候选；
/// Live/Remix 版本类别与录音室版互不匹配；双方时长均已知时相差不超过
/// ±3 秒（同名同歌手——歌手守卫已确认同曲——按较长一方 10% 缩放，兼容儿歌
/// 等目录发行各站剪辑时长差）；多个候选时优先歌手（subtitle）按分隔符拆分后
/// 有重叠者，否则取首个标题相等的候选；全无则换下一站。
enum MusicSourceMatcher {
    /// 时长守卫容差（秒）。
    private static let durationTolerance = 3

    /// 标题括注里的版本类别：录音室版（无标记）、现场版、混音版。
    private enum VersionCategory: Equatable {
        case studio, live, remix
    }

    /// CJK 版本标记按"包含"判定；拉丁标记按词项判定（剥掉"版/版本"后缀）。
    private static let cjkLiveMarkers: Set<String> = ["现场"]
    private static let cjkRemixMarkers: Set<String> = ["混音"]
    private static let cjkAnnotatedMarkers: Set<String> = ["现场", "混音", "伴奏"]
    private static let latinLiveMarkers: Set<String> = ["live"]
    private static let latinRemixMarkers: Set<String> = ["remix"]
    private static let latinAnnotatedMarkers: Set<String> = ["feat", "ft", "featuring", "live", "remix", "deluxe", "explicit", "instrumental", "acoustic"]

    /// 歌手串分隔符：单个字符（含全角折叠后的半角形态）与独立词。
    private static let artistDelimiters: Set<Character> = ["&", ",", "/", ";", "|", "、", "·"]
    private static let artistDelimiterWords: Set<String> = ["feat", "ft", "featuring"]

    static func normalized(_ text: String) -> String {
        let folded = String(String.UnicodeScalarView(text.unicodeScalars.map { scalar -> Unicode.Scalar in
            guard (0xFF01...0xFF5E).contains(scalar.value), let half = Unicode.Scalar(scalar.value - 0xFEE0) else { return scalar }
            return half
        }))
        return String(folded.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ").lowercased())
    }

    /// 跨站搜索查询词（T2/FR-003）：标题剥版本括注、艺人串按分隔符拆词归一化，
    /// 与 match 同一归一化口径；括注查询词会让目标站检索不到录音室版。
    static func searchQuery(for item: CatalogItem) -> String {
        ([strippedTitle(item.title)] + artistTokenList(item.subtitle))
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func match(_ candidates: [CatalogItem], for item: CatalogItem) -> CatalogItem? {
        let subtitle = normalized(item.subtitle)
        let titleMatches = candidates.filter { candidate in
            guard versionCategory(candidate.title) == versionCategory(item.title) else { return false }
            guard durationsCompatible(durationSeconds(item), durationSeconds(candidate),
                                      sameArtist: artistsOverlap(candidate.subtitle, subtitle)) else { return false }
            return strippedTitle(candidate.title) == strippedTitle(item.title)
        }
        guard !subtitle.isEmpty else { return titleMatches.first }
        return titleMatches.first { artistsOverlap($0.subtitle, subtitle) } ?? titleMatches.first
    }

    static func lyricMatch(_ candidates: [CatalogItem], for item: CatalogItem) -> CatalogItem? {
        let title = normalized(item.title), artist = normalized(item.subtitle)
        let isrc = item.fields["isrc"]?.uppercased()
        return candidates.first { candidate in
            guard candidate.kind == .song, candidate.site != .am else { return false }
            if let original = durationSeconds(item), let other = durationSeconds(candidate), abs(original - other) > durationTolerance { return false }
            if let isrc, !isrc.isEmpty, let other = candidate.fields["isrc"], !other.isEmpty { return isrc == other.uppercased() }
            return !artist.isEmpty && normalized(candidate.title) == title && normalized(candidate.subtitle) == artist
        }
    }

    // MARK: - 标题：版本括注剥离与类别

    /// 剥除含版本标记的括注段后的归一化标题，用于跨站点标题比对。
    private static func strippedTitle(_ text: String) -> String {
        let title = normalized(text)
        var result = ""
        var index = title.startIndex
        while index < title.endIndex {
            if let range = bracketRange(in: title, at: index) {
                let content = String(title[title.index(after: index)..<range.lowerBound])
                if !isVersionAnnotated(content) { result += String(title[index..<range.upperBound]) }
                index = range.upperBound
            } else {
                result += String(title[index])
                index = title.index(after: index)
            }
        }
        return normalized(result)
    }

    /// index 处为括号时返回含闭合括号的区间；非括号或未闭合返回 nil。
    private static func bracketRange(in title: String, at index: String.Index) -> Range<String.Index>? {
        let close: Character
        switch title[index] {
        case "(": close = ")"
        case "[": close = "]"
        case "{": close = "}"
        default: return nil
        }
        return title.range(of: String(close), range: title.index(after: index)..<title.endIndex)
    }

    private static func versionCategory(_ rawTitle: String) -> VersionCategory {
        for content in bracketContents(normalized(rawTitle)) {
            if latinLiveMarkers.contains(where: { markerTokens(content).contains($0) }) || cjkLiveMarkers.contains(where: content.contains) { return .live }
            if latinRemixMarkers.contains(where: { markerTokens(content).contains($0) }) || cjkRemixMarkers.contains(where: content.contains) { return .remix }
        }
        return .studio
    }

    /// 归一化标题里各括注段的内容。
    private static func bracketContents(_ title: String) -> [String] {
        var contents: [String] = []
        var index = title.startIndex
        while index < title.endIndex {
            if let range = bracketRange(in: title, at: index) {
                contents.append(String(title[title.index(after: index)..<range.lowerBound]))
                index = range.upperBound
            } else {
                index = title.index(after: index)
            }
        }
        return contents
    }

    private static func isVersionAnnotated(_ content: String) -> Bool {
        let content = normalized(content)
        guard !content.isEmpty else { return false }
        if cjkAnnotatedMarkers.contains(where: content.contains) { return true }
        let tokens = markerTokens(content)
        return latinAnnotatedMarkers.contains { tokens.contains($0) }
    }

    /// 词项拆分并剥掉"版本/版"后缀，使 "Live版" 归一为 "live"。
    private static func markerTokens(_ content: String) -> [String] {
        content.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { token in
            var token = String(token)
            if token.hasSuffix("版本") { token.removeLast(2) }
            if token.hasSuffix("版") { token.removeLast(1) }
            return token
        }
    }

    // MARK: - 时长守卫

    /// 以秒为单位的时长；duration/interval 均缺失或无法解析时视为缺失。
    private static func durationSeconds(_ item: CatalogItem) -> Int? {
        for key in ["duration", "interval"] {
            guard let raw = item.fields[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { continue }
            if let seconds = Int(raw), seconds >= 0 { return seconds }
            let parts = raw.split(separator: ":")
            if parts.count >= 2, let seconds = clockSeconds(parts) { return seconds }
        }
        return nil
    }

    private static func clockSeconds(_ parts: [Substring]) -> Int? {
        var seconds = 0
        for part in parts {
            guard let value = Int(part), value >= 0 else { return nil }
            seconds = seconds * 60 + value
        }
        return seconds
    }

    /// 任一方时长缺失则跳过守卫。±3 秒绝对口径防同名不同曲；歌手重叠（同名同歌手，歌手
    /// 守卫已确认同曲）时按较长一方 10% 缩放——儿歌等目录发行各站剪辑时长实测可差 9–22 秒
    /// （am cn 贝乐虎儿歌《鲨鱼一家》122s vs QQ 同名同歌手 100/103/113s），±3s 会否决全部
    /// 正确候选；缩放仍否决大差距（同名不同曲/串烧/伴奏剪辑），不同名他人保持原口径。
    private static func durationsCompatible(_ lhs: Int?, _ rhs: Int?, sameArtist: Bool) -> Bool {
        guard let lhs, let rhs else { return true }
        let tolerance = sameArtist ? max(durationTolerance, max(lhs, rhs) / 10) : durationTolerance
        return abs(lhs - rhs) <= tolerance
    }

    // MARK: - 歌手：分隔符拆分重叠

    private static func artistsOverlap(_ lhs: String, _ rhs: String) -> Bool {
        let left = Set(artistTokenList(lhs)), right = Set(artistTokenList(rhs))
        guard !left.isEmpty, !right.isEmpty else { return false }
        return !left.intersection(right).isEmpty
    }

    /// 歌手词序保留拆分：剔除 feat/ft/featuring 分隔词，按分隔符字符切分并滤掉
    /// 非字母数字残留；匹配取集合重叠、查询词按原顺序拼接。
    private static func artistTokenList(_ subtitle: String) -> [String] {
        normalized(subtitle).split(whereSeparator: { $0.isWhitespace || $0.isNewline }).reduce(into: [String]()) { tokens, word in
            let word = String(word)
            if artistDelimiterWords.contains(String(word.filter { $0.isLetter || $0.isNumber })) { return }
            for piece in word.split(whereSeparator: { artistDelimiters.contains($0) }) {
                let token = String(piece.filter { $0.isLetter || $0.isNumber })
                if !token.isEmpty { tokens.append(token) }
            }
        }
    }
}
