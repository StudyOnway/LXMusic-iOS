import Foundation

// MARK: - 统一字级时间轴模型（T9/FR-033 双通道解析产物，Foundation-only，Linux 可测）

/// 一个字（含正在演唱的当前字）：绝对秒时刻。
struct KaraokeWord: Equatable, Sendable {
    let start: Double
    let end: Double
    let word: String
}

/// 一行字级歌词。`translation` 仅保存 lxlyric 的 translatedLyric 字段（本期不做翻译行
/// 渲染，Round2 裁定），模型保真以便后续任务直接消费。
struct KaraokeLine: Equatable, Sendable {
    let start: Double
    let end: Double
    let text: String
    let words: [KaraokeWord]
    /// 行自带官方译文：lxlyric `translatedLyric`（脚本通道）、酷狗 krc 翻译块
    /// （`trans,` 变体 / `[language:]` 标签，T9/FR-304）。其余格式恒 nil。
    let translation: String?

    /// 行内逐字点亮插值（FR-034，时间驱动）：播放进度 ≥ 字起始即点亮（含正在演唱的
    /// 当前字）；非法进度（NaN）不点亮任何字；无字行为空数组（UI 回退逐行样式）。
    func litFlags(at position: Double) -> [Bool] {
        guard position.isFinite else { return Array(repeating: false, count: words.count) }
        return words.map { position >= $0.start }
    }

    /// 同行换译文（解析器装配用；字级数据保持）。
    func with(translation: String) -> KaraokeLine {
        KaraokeLine(start: start, end: end, text: text, words: words, translation: translation)
    }
}

struct KaraokeLyrics: Equatable, Sendable {
    /// 按 `start` 升序。
    let lines: [KaraokeLine]

    /// 字级行自带官方译文 → 行级翻译轨（时刻 = 行起始；FR-304 统一取词入口，与逐行
    /// 直连轨同型，消费见 LyricOfficialTranslation）。空白译文视为无翻译。
    var translationTrack: [BuiltinLyrics.LyricLine] {
        lines.compactMap { line in
            guard let translation = line.translation?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !translation.isEmpty else { return nil }
            return BuiltinLyrics.LyricLine(time: line.start, text: translation)
        }
    }
}

extension KaraokeLyrics {
    // MARK: 解析（纯函数；毫秒 → 秒；空文本行丢弃，全部无效返回 nil）

    /// lx 音源脚本 lyric 回包 `data.lxlyric`（官方预留 JSON，形态
    /// `{"lines":[{"words":[{"start":..,"end":..,"word":".."}],"translatedLyric":..}]}`，
    /// 毫秒；无行时刻时取首字起始）。数字字段宽容接受数值/字符串两种形态。
    static func parse(lxlyricJSON json: String) -> KaraokeLyrics? {
        guard let data = json.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawLines = root["lines"] as? [[String: Any]] else { return nil }
        var lines: [KaraokeLine] = []
        for raw in rawLines {
            let words = (raw["words"] as? [[String: Any]] ?? []).compactMap { entry -> KaraokeWord? in
                guard let text = entry["word"] as? String, !text.isEmpty,
                      let start = number(entry["start"]), let end = number(entry["end"]), end >= start else { return nil }
                return KaraokeWord(start: start / 1_000, end: end / 1_000, word: text)
            }.sorted { $0.start < $1.start }
            guard let first = words.first else { continue }
            let start = (number(raw["time"]) ?? number(raw["startTime"])).map { $0 / 1_000 } ?? first.start
            let end = max((number(raw["endTime"]) ?? 0) / 1_000, words.map(\.end).max() ?? 0)
            lines.append(KaraokeLine(start: start, end: end, text: words.map(\.word).joined(),
                                     words: words, translation: raw["translatedLyric"] as? String))
        }
        return assembled(lines)
    }

    /// krc `content` 明文：`content,行起始ms,时长ms` 行 + 随后 `相对ms,时长ms,0,字`
    /// 行（字时刻相对行首，字文本可含逗号）；`trans,` 块的 `相对ms,时长ms,0,译文` 行
    /// 并入其归属 content 行的 `translation`（T9/FR-304 翻译块消费），`roma,` 块仍跳过；
    /// `[offset:±ms]` 与 LRC 同向（有效时刻 = 原时刻 − offset，正 = 提前）；
    /// 行首可粘连多个元数据标签（`[krc:9][timedelta:0][language:/…]`）。
    /// （2026-11-22 实测：QQ 直连解密产物是 XML qrc（parse(qrc:)），非本格式。）
    static func parse(krc text: String) -> KaraokeLyrics? {
        var offset = 0.0 // 毫秒
        var lines: [KaraokeLine] = []
        var lineOrdinals: [Int] = [] // 与 lines 一一对应：各行来自第几个 content 块
        var contentOrdinal = 0
        var translationsByOrdinal: [Int: [String]] = [:] // trans 块译文按归属 content 序号收集
        var current: (start: Double, end: Double, words: [KaraokeWord])? // 秒
        var inAuxiliaryBlock = false // trans/roma 的字行不算内容字
        var auxiliaryIsTranslation = false // trans 块的字行按译文收集，roma 块仍跳过
        func flush() {
            guard let done = current, !done.words.isEmpty else { current = nil; return }
            lines.append(KaraokeLine(start: done.start, end: done.end, text: done.words.map(\.word).joined(),
                                     words: done.words, translation: nil))
            lineOrdinals.append(contentOrdinal)
            current = nil
        }
        for raw in textLines(text) {
            var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            while line.hasPrefix("["), let tagEnd = leadingTagEnd(line) {
                if let milliseconds = offsetTagMilliseconds(String(line[...tagEnd])) { offset = milliseconds }
                line = String(line[line.index(after: tagEnd)...]).trimmingCharacters(in: .whitespaces)
            }
            if line.isEmpty { continue }
            let fields = line.components(separatedBy: ",")
            if fields.first == "content", fields.count >= 3, let start = Double(fields[1]), let duration = Double(fields[2]) {
                flush()
                contentOrdinal += 1
                current = ((start - offset) / 1_000, (start + duration - offset) / 1_000, [])
                inAuxiliaryBlock = false
                auxiliaryIsTranslation = false
            } else if fields.first == "trans" {
                inAuxiliaryBlock = true
                auxiliaryIsTranslation = true
            } else if fields.first == "roma" {
                inAuxiliaryBlock = true
                auxiliaryIsTranslation = false
            } else if var building = current, !inAuxiliaryBlock, fields.count >= 4,
                      let wordOffset = Double(fields[0]), let wordDuration = Double(fields[1]), Double(fields[2]) != nil {
                let word = fields[3...].joined(separator: ",")
                guard !word.isEmpty else { continue }
                building.words.append(KaraokeWord(start: building.start + wordOffset / 1_000,
                                                  end: building.start + (wordOffset + wordDuration) / 1_000, word: word))
                current = building
            } else if inAuxiliaryBlock, auxiliaryIsTranslation, fields.count >= 4, Double(fields[2]) != nil {
                let translation = fields[3...].joined(separator: ",") // 译文可含逗号
                if !translation.isEmpty { translationsByOrdinal[contentOrdinal, default: []].append(translation) }
            }
        }
        flush()
        // 译文按归属 content 序号并入对应行（无字被丢弃的块不影响其余行对齐）。
        let translated = lines.enumerated().map { index, line -> KaraokeLine in
            let translation = (translationsByOrdinal[lineOrdinals[index]] ?? []).joined()
            guard !translation.isEmpty else { return line }
            return line.with(translation: translation)
        }
        return assembled(translated)
    }

    /// 网易 yrc 明文：`{"t":..,"c":[..]}` 元数据行跳过；`[行起始ms,时长ms](字ms,时长ms,0)字`
    /// ——字时刻为绝对毫秒（实测取证 2026-11-22，song 5264842 各行首字偏移 == 行起始）。
    static func parse(yrc text: String) -> KaraokeLyrics? {
        var lines: [KaraokeLine] = []
        for raw in textLines(text) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("{") { continue } // JSON 元数据行（作词/作曲等，无字数据）
            guard line.hasPrefix("["), let headerEnd = line.firstIndex(of: "]") else { continue }
            let header = line[line.index(after: line.startIndex)..<headerEnd].components(separatedBy: ",")
            guard header.count == 2, let start = Double(header[0]), let duration = Double(header[1]),
                  start.isFinite, duration.isFinite else { continue }
            let content = String(line[line.index(after: headerEnd)...])
            let words = markerWordPairs(in: content, marker: "(")
            guard !words.isEmpty else { continue }
            lines.append(KaraokeLine(start: start / 1_000, end: (start + duration) / 1_000,
                                     text: words.map(\.word).joined(), words: words, translation: nil))
        }
        return assembled(lines)
    }

    /// 酷狗 kwlrc 明文（已解密 KRC，LDDC krc2mdata 同语义）：`[tag:value]` 元数据标签 +
    /// `[行起始ms,时长ms]<相对ms,时长ms,0>字`（字时刻相对行首）；无字标记行整行回退为
    /// 单字；`[offset:±ms]` 与 LRC 同向；`[language:base64JSON]` 标签的 type 1 项（逐行
    /// 翻译）按行序并入各行 `translation`（T9/FR-304，翻译条目可短于行数，缺行/空白为 nil）。
    static func parse(kwlrc text: String) -> KaraokeLyrics? {
        var offset = 0.0 // 毫秒
        var lines: [KaraokeLine] = []
        var translations: [String?]? = nil
        for raw in textLines(text) {
            if translations == nil, let tagged = languageTagTranslations(raw) {
                translations = tagged
                continue
            }
            guard let front = bracketTimelineFront(raw, offset: &offset), !front.content.isEmpty else { continue }
            let words = markerWordPairs(in: front.content, marker: "<", relativeLineStart: front.start)
            if words.isEmpty { // 整行回退为单字（LDDC 同语义）
                lines.append(KaraokeLine(start: front.start, end: front.end, text: front.content,
                                         words: [KaraokeWord(start: front.start, end: front.end, word: front.content)], translation: nil))
            } else {
                lines.append(KaraokeLine(start: front.start, end: front.end, text: words.map(\.word).joined(), words: words, translation: nil))
            }
        }
        guard let lyrics = assembled(lines) else { return nil }
        guard let translations else { return lyrics }
        let translated = lyrics.lines.enumerated().map { index, line -> KaraokeLine in
            guard index < translations.count,
                  let translation = translations[index]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !translation.isEmpty else { return line }
            return line.with(translation: translation)
        }
        return KaraokeLyrics(lines: translated)
    }

    /// `[language:base64JSON]` 标签的逐行翻译（`{"content":[{"type":1,"lyricContent":
    /// [["译文行1"],…]}]}`；每行取首个非空文本，条目可为字符串或字符串数组，缺失为 nil；
    /// LDDC krc2mdata 同语义按行序对齐）。非该标签/解码失败/无 type 1 项返回 nil。
    private static func languageTagTranslations(_ line: String) -> [String?]? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("[language:"), trimmed.hasSuffix("]") else { return nil }
        let encoded = String(trimmed.dropFirst("[language:".count).dropLast())
        guard let data = Data(base64Encoded: encoded),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let content = root["content"] as? [[String: Any]] else { return nil }
        for language in content where language["type"] as? Int == 1 {
            let rows = (language["lyricContent"] as? [Any] ?? []).map { row -> String? in
                if let text = row as? String { return text }
                if let variants = row as? [Any] { return variants.compactMap { $0 as? String }.first { !$0.isEmpty } }
                return nil
            }
            if rows.contains(where: { $0 != nil }) { return rows }
        }
        return nil
    }

    /// QQ qrc 明文（已解密 XML，实测取证 2026-11-22）：取 `LyricType="1"` 的 LyricContent
    /// 属性（属性内含真实换行），行形如 `[行起始ms,时长ms]字(绝对ms,时长ms)`；标记外的
    /// `(`（后接非数字，如歌名括号）属字文本；纯时间戳间奏行丢弃；`[tag:value]` 标签剥离，
    /// `[offset:±ms]` 与 LRC 同向作用于行首与字时刻（绝对毫秒）。
    static func parse(qrc text: String) -> KaraokeLyrics? {
        guard let contentRange = qrcContentRange(text) else { return nil }
        var offset = 0.0 // 毫秒
        var lines: [KaraokeLine] = []
        for raw in textLines(String(text[contentRange])) {
            guard let front = bracketTimelineFront(raw, offset: &offset), !front.content.isEmpty else { continue }
            let words = qrcWordPairs(in: front.content, offset: offset)
            if !words.isEmpty {
                lines.append(KaraokeLine(start: front.start, end: front.end, text: words.map(\.word).joined(), words: words, translation: nil))
            } else if !front.content.contains("(") { // 无字标记的纯文本行整行回退为单字
                lines.append(KaraokeLine(start: front.start, end: front.end, text: front.content,
                                         words: [KaraokeWord(start: front.start, end: front.end, word: front.content)], translation: nil))
            } // 含标记但全无效（纯时间戳间奏行）丢弃
        }
        return assembled(lines)
    }

    // MARK: 共用装配与工具

    /// 收尾：丢空文本行、按 start 排序、全部无效为 nil。
    private static func assembled(_ lines: [KaraokeLine]) -> KaraokeLyrics? {
        let lines = lines.filter { !$0.text.isEmpty }.sorted { $0.start < $1.start }
        return lines.isEmpty ? nil : KaraokeLyrics(lines: lines)
    }

    private static func textLines(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
    }

    /// 数值字段宽容：数值（Double/Int/NSNumber）与纯数字字符串皆可；非法/非有限返回 nil。
    private static func number(_ value: Any?) -> Double? {
        if let number = value as? Double { return number.isFinite ? number : nil }
        if let number = value as? Int { return Double(number) }
        if let text = value as? String { return Double(text.trimmingCharacters(in: .whitespaces)).flatMap { $0.isFinite ? $0 : nil } }
        return nil
    }

    /// `[offset:±ms]` 标签的毫秒值（大小写不敏感），非该标签返回 nil。
    private static func offsetTagMilliseconds(_ tag: String) -> Double? {
        guard tag.lowercased().hasPrefix("[offset:"), tag.hasSuffix("]") else { return nil }
        return number(String(tag.dropFirst("[offset:".count).dropLast()))
    }

    /// 行前扫描（kwlrc/qrc 共用）：剥 `[tag:value]` 元数据标签（累计 `[offset:±ms]`）、
    /// 解析 `[行起始ms,时长ms]` 时间头，返回剩余内容与行时刻（秒，已减 offset）；
    /// 非时间行（无标签可剥/时间头非法）返回 nil。
    private static func bracketTimelineFront(_ raw: String, offset: inout Double) -> (content: String, start: Double, end: Double)? {
        var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while line.hasPrefix("[") {
            if let header = timelineHeaderRange(line) {
                let values = line[header].trimmingCharacters(in: CharacterSet(charactersIn: "[]")).components(separatedBy: ",")
                guard values.count == 2, let start = Double(values[0]), let duration = Double(values[1]) else { return nil }
                let startSeconds = (start - offset) / 1_000
                let endSeconds = (start + duration - offset) / 1_000
                return (String(line[header.upperBound...]).trimmingCharacters(in: .whitespaces), startSeconds, endSeconds)
            }
            guard let tagEnd = line.firstIndex(of: "]") else { return nil }
            if let milliseconds = offsetTagMilliseconds(String(line[...tagEnd])) { offset = milliseconds }
            line = String(line[line.index(after: tagEnd)...]).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// qrc 字标记扫描：`(绝对ms,时长ms)字文本`；标记外的 `(`（后接非数字）属字文本
    /// （如歌名括号，LDDC qrc2data 同语义）；空文本字丢弃；字时刻绝对毫秒同受 offset 修正。
    private static func qrcWordPairs(in content: String, offset: Double) -> [KaraokeWord] {
        var words: [KaraokeWord] = []
        var textStart = content.startIndex
        var index = content.startIndex
        while index < content.endIndex {
            guard content[index] == "(", let close = twoNumberMarkerEnd(content, from: content.index(after: index)) else {
                index = content.index(after: index)
                continue
            }
            let values = content[content.index(after: index)..<close].components(separatedBy: ",")
            if values.count == 2, let start = Double(values[0]), let duration = Double(values[1]), start.isFinite, duration.isFinite {
                let text = String(content[textStart..<index])
                if !text.isEmpty {
                    words.append(KaraokeWord(start: (start - offset) / 1_000, end: (start + duration - offset) / 1_000, word: text))
                }
                textStart = content.index(after: close)
                index = textStart
            } else {
                index = content.index(after: index)
            }
        }
        return words
    }

    /// `(数字,数字)` 标记闭括号位置；`(` 后非 `数字,数字)` 即非标记（nil）。
    private static func twoNumberMarkerEnd(_ content: String, from start: String.Index) -> String.Index? {
        var index = start
        while index < content.endIndex, content[index].isASCII, content[index].isNumber { index = content.index(after: index) }
        guard index < content.endIndex, content[index] == "," else { return nil }
        index = content.index(after: index)
        while index < content.endIndex, content[index].isASCII, content[index].isNumber { index = content.index(after: index) }
        guard index < content.endIndex, content[index] == ")" else { return nil }
        return index
    }

    /// `LyricType="1"` 逐字内容的属性范围（LDDC qrc2data 同款前缀，非贪婪到首个 `"/>`）。
    private static func qrcContentRange(_ text: String) -> Range<String.Index>? {
        guard let prefix = text.range(of: "<Lyric_1 LyricType=\"1\" LyricContent=\""),
              let suffix = text.range(of: "\"/>", range: prefix.upperBound..<text.endIndex) else { return nil }
        return prefix.upperBound..<suffix.lowerBound
    }

    /// 行首元数据标签 `[word:value]` 的结束位置（`:` 前为纯字母才算标签；kwlrc 的
    /// `[0,3000]` 时间头带逗号、LRC 时刻 `[00:12]` 带数字，均不算）。
    private static func leadingTagEnd(_ line: String) -> String.Index? {
        guard let end = line.firstIndex(of: "]") else { return nil }
        let inner = line[line.index(after: line.startIndex)..<end]
        guard let colon = inner.firstIndex(of: ":"), inner[..<colon].allSatisfy(\.isLetter) else { return nil }
        return end
    }

    /// kwlrc 时间头 `[start,duration]`（含逗号、无冒号且整体可解析为数字）的范围。
    private static func timelineHeaderRange(_ line: String) -> Range<String.Index>? {
        guard let end = line.firstIndex(of: "]") else { return nil }
        let inner = line[line.index(after: line.startIndex)..<end]
        guard !inner.contains(":"), inner.components(separatedBy: ",").count == 2,
              Double(inner.replacingOccurrences(of: ",", with: "")) != nil else { return nil }
        return line.startIndex..<line.index(after: end)
    }

    /// 字标记序列扫描：`(或)<偏移ms,时长ms,0>字文本`，文本延伸到下一个标记或行尾。
    /// yrc 用 `marker: "(")`（字时刻为绝对毫秒）；kwlrc 用 `marker: "<"`（相对行首毫秒，
    /// `relativeLineStart` 为行首秒）。非法头（非数字）的字跳过，空文本字跳过。
    private static func markerWordPairs(in content: String, marker: Character, relativeLineStart: Double = 0) -> [KaraokeWord] {
        guard content.contains(marker) else { return [] }
        var words: [KaraokeWord] = []
        var index = content.startIndex
        while let open = content[index...].firstIndex(of: marker) {
            let closeMarker: Character = marker == "(" ? ")" : ">"
            guard let close = content[open...].firstIndex(of: closeMarker) else { break }
            let header = content[content.index(after: open)..<close].components(separatedBy: ",")
            let textStart = content.index(after: close)
            let textEnd = content[textStart...].firstIndex(of: marker) ?? content.endIndex
            let text = String(content[textStart..<textEnd])
            index = textEnd
            guard header.count >= 3, let offset = Double(header[0]), let duration = Double(header[1]),
                  offset.isFinite, duration.isFinite, !text.isEmpty else { continue }
            if marker == "(" { // yrc：绝对毫秒
                words.append(KaraokeWord(start: offset / 1_000, end: (offset + duration) / 1_000, word: text))
            } else { // kwlrc：相对行首毫秒
                words.append(KaraokeWord(start: relativeLineStart + offset / 1_000,
                                         end: relativeLineStart + (offset + duration) / 1_000, word: text))
            }
        }
        return words
    }
}

// MARK: - 字级时间轴与行高亮决策（FR-033 回退 / FR-034 按字 / FR-035 VO 降级）

/// 播放页单行高亮模式：`line` = 既有逐行高亮；`words` = 行内按字渐进。
enum LyricRowHighlight: Equatable {
    case line
    case words(KaraokeLine)
}

/// 逐字歌词行查找（每曲构建一次，查询为线性文本过滤 + 最近时刻挑选）。
struct KaraokeTimeline: Sendable {
    /// 文本未命中时的时刻对齐容差（秒）：网易 lrc/yrc 行集漂移实测取证（2026-11-22，
    /// song 5264842 行差 4 行、时刻漂移秒级）后，文本一致优先、时刻仅作兜底，超容差
    /// 不硬凑——宁可该行回退逐行高亮。
    static let alignmentTolerance = 0.75

    private struct Entry: Sendable {
        let line: KaraokeLine
        let key: String
    }

    private let entries: [Entry]

    init(_ lines: [KaraokeLine]) {
        entries = lines.filter { !$0.text.isEmpty }.sorted { $0.start < $1.start }
            .map { Entry(line: $0, key: Self.normalized($0.text)) }
    }

    /// 逐行歌词行对应的字级行：文本（去空白后）一致优先——同文本多实例（副歌重复）取
    /// 起始时刻最近者，且不受时刻漂移影响；无文本命中时按 0.75s 容差取最近起始；
    /// 静态行（time == nil）仅文本命中。
    func line(matching text: String, at time: Double?) -> KaraokeLine? {
        let key = Self.normalized(text)
        let textMatches = entries.filter { $0.key == key }
        guard let time, time.isFinite else { return textMatches.first?.line }
        if textMatches.isEmpty {
            let nearest = entries.min { abs($0.line.start - time) < abs($1.line.start - time) }
            guard let nearest, abs(nearest.line.start - time) <= Self.alignmentTolerance else { return nil }
            return nearest.line
        }
        return textMatches.min { abs($0.line.start - time) < abs($1.line.start - time) }?.line
    }

    /// 单行渲染决策（纯函数）：非当前行不参与（nil，UI 走既有静态样式）；VoiceOver 一律
    /// 逐行（FR-035 降级，朗读行为与现状一致）；字级行命中按字渐进（FR-034），未命中
    /// 回退逐行（FR-033）。
    func rowHighlight(for line: BuiltinLyrics.LyricLine, isCurrent: Bool, voiceOver: Bool) -> LyricRowHighlight? {
        guard isCurrent else { return nil }
        guard !voiceOver, let karaoke = self.line(matching: line.text, at: line.time) else { return .line }
        return .words(karaoke)
    }

    private static func normalized(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines).joined()
    }
}

// MARK: - 双通道取数决策（脚本 lxlyric 优先、原生直连兜底）

/// 逐字歌词双通道决策（纯逻辑，与 LyricSource.resolve 同型）：脚本 lxlyric 命中优先
/// （官方预留字段，任意站点可用），未启用脚本（`script == nil`）或脚本未命中时原生
/// 直连兜底；两侧皆未命中返回 nil（播放页回退既有逐行高亮）。脚本侧取消立即中断，
/// 不再原生兜底。
enum KaraokeSource {
    typealias Fetch = @Sendable () async throws -> KaraokeLyrics

    static func resolve(script: Fetch?, native: Fetch) async throws -> KaraokeLyrics? {
        if let script {
            do { return try await script() }
            catch let error as CancellationError { throw error }
            catch {}
        }
        do { return try await native() } catch { return nil }
    }
}

// MARK: - 近期缓存（与 LyricLineCache 同构：保留失败结果，容量淘汰）

/// 按曲目 id 缓存字级探测结果：`success(nil)` = 已确认无字级数据（双通道皆未命中），
/// `failure` = 通道错误；两者都缓存避免打开覆盖层反复探测。
struct KaraokeLyricsCache {
    static let capacity = 32
    private var values: [String: Result<KaraokeLyrics?, Error>] = [:]
    private var order: [String] = []

    subscript(id: String) -> Result<KaraokeLyrics?, Error>? {
        get { values[id] }
        set {
            guard let newValue else {
                values.removeValue(forKey: id)
                order.removeAll { $0 == id }
                return
            }
            if values[id] == nil { order.append(id) }
            values[id] = newValue
            if order.count > Self.capacity {
                values.removeValue(forKey: order.removeFirst())
            }
        }
    }
}
