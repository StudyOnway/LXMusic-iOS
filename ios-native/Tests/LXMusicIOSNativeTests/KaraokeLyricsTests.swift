import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import LXUserApiEngine
@testable import LXMusicIOSNative

/// T9/FR-033/034/035 逐字歌词：统一字级时间轴模型（四格式解析纯函数）、时间轴对齐与
/// 行内按字点亮插值、双通道决策（脚本 lxlyric 优先、原生直连兜底）、缓存与原生 wy
/// yrc 拉取、脚本回包 lxlyric 字段提取。全部离线（fixture 内联），Linux 可测。
private func song(_ site: MusicSite, _ key: String = "123", fields: [String: String] = [:]) -> CatalogItem {
    CatalogItem(site: site, kind: .song, key: key, title: "", fields: fields)
}

private func reply(_ request: URLRequest, _ body: String, status: Int = 200) throws -> (Data, URLResponse) {
    let url = try XCTUnwrap(request.url)
    XCTAssertEqual(url.scheme, "https")
    return (Data(body.utf8), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
}

private struct Failure: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

/// 离线 fixture（2026-11-22 端点实测取证：QQ 晴天 0039MnYb0qxYhV、酷狗 突然的自我 Live）。
private func karaokeFixtureData(_ name: String) throws -> Data {
    try Data(contentsOf: Bundle.module.bundleURL.appendingPathComponent("Fixtures/karaoke/\(name)"))
}

private func karaokeFixtureText(_ name: String) throws -> String {
    try String(contentsOf: Bundle.module.bundleURL.appendingPathComponent("Fixtures/karaoke/\(name)"), encoding: .utf8)
}

final class KaraokeLyricsParsingTests: XCTestCase {
    // MARK: lxlyric（脚本通道官方预留 JSON）

    func testParseLxlyricLinesWordsAndTranslation() throws {
        // 本工具链（Swift 6.4.1 Linux）解析不了多行原始字符串，fixture 用单行拼接。
        let json = #"{"lines":[{"time":1200,"words":[{"start":1200,"end":1500,"word":"天"},{"start":1500,"end":1800,"word":"青"}],"translatedLyric":"sky"},"#
            + #"{"words":[{"start":3000,"end":3300,"word":"等"},{"start":3300,"end":3600,"word":"烟"}],"translatedLyric":"wait"},"#
            + #"{"time":100,"words":[]},{"time":50,"words":[{"start":50,"end":80,"word":""}]}]}"#
        let lyrics = try XCTUnwrap(KaraokeLyrics.parse(lxlyricJSON: json))
        XCTAssertEqual(lyrics.lines.count, 2) // 空字行、无字行丢弃
        let first = lyrics.lines[0]
        XCTAssertEqual(first.start, 1.2, accuracy: 1e-9) // 毫秒 → 秒
        XCTAssertEqual(first.end, 1.8, accuracy: 1e-9)
        XCTAssertEqual(first.text, "天青") // 行文本 = 字拼接
        XCTAssertEqual(first.translation, "sky")
        XCTAssertEqual(first.words.map(\.word), ["天", "青"])
        XCTAssertEqual(first.words.map(\.start), [1.2, 1.5])
        XCTAssertEqual(first.words.map(\.end), [1.5, 1.8])
        XCTAssertEqual(lyrics.lines[1].start, 3.0) // 无行时刻 → 首字起始
        XCTAssertEqual(lyrics.lines[1].translation, "wait")
    }

    func testParseLxlyricSortsLinesAndCoercesStringNumbers() throws {
        let json = #"{"lines":[{"time":"3000","words":[{"start":"3500","end":"4000","word":"B"}]},"#
            + #"{"time":1000,"words":[{"start":1000,"end":1200,"word":"A"}]}]}"#
        let lyrics = try XCTUnwrap(KaraokeLyrics.parse(lxlyricJSON: json))
        XCTAssertEqual(lyrics.lines.map(\.start), [1.0, 3.0]) // 按起始排序；字符串数字同样按毫秒
        XCTAssertEqual(lyrics.lines[0].text, "A")
        XCTAssertEqual(lyrics.lines[1].words[0].start, 3.5) // 字符串数字宽容
    }

    /// 字级时间换算守卫夹具（T2 排查）：行级 `startTime`/`endTime` 别名字段同样按
    /// 毫秒换算——无 `time` 时行首取 `startTime`；行尾取 `endTime` 与字尾较大者；
    /// `time` 存在时优先于 `startTime`。
    func testParseLxlyricLineLevelStartEndTimeFieldsConvertMilliseconds() throws {
        let json = #"{"lines":[{"startTime":2000,"endTime":5000,"words":[{"start":2000,"end":2600,"word":"天"}]},"#
            + #"{"time":8000,"startTime":8500,"endTime":12000,"words":[{"start":8000,"end":9000,"word":"青"}]}]}"#
        let lyrics = try XCTUnwrap(KaraokeLyrics.parse(lxlyricJSON: json))
        XCTAssertEqual(lyrics.lines[0].start, 2.0, accuracy: 1e-9) // 无 time → startTime 别名，毫秒 → 秒
        XCTAssertEqual(lyrics.lines[0].end, 5.0, accuracy: 1e-9) // endTime 覆盖字尾最大值
        XCTAssertEqual(lyrics.lines[1].start, 8.0, accuracy: 1e-9) // time 优先于 startTime
        XCTAssertEqual(lyrics.lines[1].end, 12.0, accuracy: 1e-9) // endTime 与字尾取大者
    }

    func testParseLxlyricRejectsMalformedAndEmpty() {
        XCTAssertNil(KaraokeLyrics.parse(lxlyricJSON: "not json"))
        XCTAssertNil(KaraokeLyrics.parse(lxlyricJSON: #"{"lines":[]}"#))
        XCTAssertNil(KaraokeLyrics.parse(lxlyricJSON: #"{"other":1}"#))
    }

    // MARK: krc 明文（content 行 + 随行字行，字时刻相对行首；trans/roma 块跳过）

    func testParseKrcContentLinesWithRelativeWordRowsAndOffsetTag() throws {
        let krc = """
        [krc:9][timedelta:0][language:/ccc]
        [offset:500]
        content,2000,3400
        \t0,230,0,窗
        \t230,240,0,前
        \t470,2930,0,明月光
        trans,2000,3400
        \t0,3400,0,moonlight
        content,6000,2000
        \t0,2000,0,疑
        roma,6000,2000
        \t0,2000,0,yi
        content,9000,1500
        """
        let lyrics = try XCTUnwrap(KaraokeLyrics.parse(krc: krc))
        XCTAssertEqual(lyrics.lines.count, 2) // 尾部无字行丢弃；trans/roma 不算字
        let first = lyrics.lines[0]
        XCTAssertEqual(first.start, 1.5, accuracy: 1e-9) // 2000ms − offset 500ms，正偏移=提前
        XCTAssertEqual(first.end, 4.9, accuracy: 1e-9)
        XCTAssertEqual(first.text, "窗前明月光")
        XCTAssertEqual(first.words.map(\.start), [1.5, 1.73, 1.97]) // 字相对行首 → 绝对秒
        XCTAssertEqual(first.words.map(\.end), [1.73, 1.97, 4.9])
        XCTAssertEqual(lyrics.lines[1].start, 5.5, accuracy: 1e-9)
        XCTAssertEqual(lyrics.lines[1].words.map(\.word), ["疑"])
    }

    func testParseKrcRejectsPlainLrcText() {
        XCTAssertNil(KaraokeLyrics.parse(krc: "[00:01.00]普通 LRC 行\n[00:02.00]第二行"))
    }

    // MARK: yrc 明文（网易：JSON 元数据行跳过；字时刻为绝对毫秒，实测取证 2026-11-22）

    func testParseYrcSkipsMetadataLinesAndUsesAbsoluteWordTimes() throws {
        let yrc = """
        {"t":-1000,"c":[{"tx":"作词: "},{"tx":"席慕容"}]}
        [0,21960](0,4390,0)演(4390,4390,0)唱(8780,4390,0)：(13170,4400,0)蔡
        [21960,7590](21960,470,0)让(22430,2610,0)我(25400,280,0)与(25680,640,0)你
        """
        let lyrics = try XCTUnwrap(KaraokeLyrics.parse(yrc: yrc))
        XCTAssertEqual(lyrics.lines.count, 2)
        let first = lyrics.lines[0]
        XCTAssertEqual(first.start, 0, accuracy: 1e-9)
        XCTAssertEqual(first.end, 21.96, accuracy: 1e-9)
        XCTAssertEqual(first.text, "演唱：蔡")
        XCTAssertEqual(first.words.map(\.start), [0, 4.39, 8.78, 13.17]) // 绝对秒
        XCTAssertEqual(first.words.map(\.end), [4.39, 8.78, 13.17, 17.57])
        XCTAssertEqual(lyrics.lines[1].start, 21.96, accuracy: 1e-9)
        XCTAssertEqual(lyrics.lines[1].words.map(\.word), ["让", "我", "与", "你"])
    }

    func testParseYrcRejectsPlainLrcText() {
        XCTAssertNil(KaraokeLyrics.parse(yrc: "[00:28.950]故事的小黄花"))
    }

    // MARK: qrc XML（QQ 已解密：LyricContent 内 [行首,时长] + (绝对ms,时长)字，实测取证 2026-11-22）

    func testParseQrcTagsOffsetAbsoluteWordsAndPseudoMarkers() throws {
        let qrc = """
        <?xml version="1.0" encoding="utf-8"?>
        <QrcInfos><LyricInfo LyricCount="1">
        <Lyric_1 LyricType="1" LyricContent="[ti:测试]
        [offset:500]
        [1000,2000]你(1000,500)好(1500,500)
        [3000,1000](3000,1000)
        [4000,1000]假标记(不是标记)字(4000,1000)
        "/>
        </LyricInfo></QrcInfos>
        """
        let lyrics = try XCTUnwrap(KaraokeLyrics.parse(qrc: qrc))
        XCTAssertEqual(lyrics.lines.count, 2) // 纯时间戳间奏行丢弃
        XCTAssertEqual(lyrics.lines[0].start, 0.5, accuracy: 1e-9) // 1000ms − offset 500ms
        XCTAssertEqual(lyrics.lines[0].end, 2.5, accuracy: 1e-9)
        XCTAssertEqual(lyrics.lines[0].text, "你好")
        XCTAssertEqual(lyrics.lines[0].words.map(\.start), [0.5, 1.0]) // 绝对毫秒同受 offset 修正
        XCTAssertEqual(lyrics.lines[0].words.map(\.end), [1.0, 1.5])
        XCTAssertEqual(lyrics.lines[1].text, "假标记(不是标记)字") // 非数字标记的 `(` 是字文本
        XCTAssertEqual(lyrics.lines[1].words.count, 1)
        XCTAssertEqual(lyrics.lines[1].words[0].start, 3.5, accuracy: 1e-9)
    }

    func testParseQrcRejectsPlainLrcTextAndOtherLyricTypes() {
        XCTAssertNil(KaraokeLyrics.parse(qrc: "[00:01.00]普通 LRC 行"))
        XCTAssertNil(KaraokeLyrics.parse(qrc: "<Lyric_1 LyricType=\"2\" LyricContent=\"[0,1]x(0,1)\"/>"))
        XCTAssertNil(KaraokeLyrics.parse(qrc: "<Lyric_1 LyricType=\"1\" LyricContent=\"\"/>")) // 空内容
    }

    func testParseQrcSyntheticFixtureEndToEnd() throws {
        // AC-033：合成夹具解密产物 → 字级时间轴（首行含括号字文本、绝对毫秒时刻）
        let lyrics = try XCTUnwrap(KaraokeLyrics.parse(qrc: try karaokeFixtureText("qq-qrc-decrypted.txt")))
        let first = try XCTUnwrap(lyrics.lines.first)
        XCTAssertEqual(lyrics.lines.count, 3)
        XCTAssertEqual(first.text, "合成歌词 (Test)样本行")
        XCTAssertEqual(first.start, 0, accuracy: 1e-9)
        XCTAssertEqual(first.words.count, 14) // 句号括号 ")" 也是字；末尾空文本字丢弃
        XCTAssertEqual(first.words.map(\.start), [0, 0.16, 0.32, 0.48, 0.64, 0.8, 0.96, 1.12, 1.28, 1.44, 1.6, 1.76, 1.92, 2.08])
    }

    // MARK: kwlrc 明文（酷狗已解密 KRC：[行首,时长]<相对,时长,0>字）

    func testParseKwlrcTagLinesRelativeWordsAndWholeLineFallback() throws {
        let kwlrc = """
        [kwlrc:100]
        [offset:0]
        [totaltime:212.8]
        [0,3000]<0,500,0>突<500,500,0>然<1000,2000,0>的自我
        [3000,2000]没有字标记的行
        """
        let lyrics = try XCTUnwrap(KaraokeLyrics.parse(kwlrc: kwlrc))
        XCTAssertEqual(lyrics.lines.count, 2)
        let first = lyrics.lines[0]
        XCTAssertEqual(first.start, 0, accuracy: 1e-9)
        XCTAssertEqual(first.end, 3.0, accuracy: 1e-9)
        XCTAssertEqual(first.text, "突然的自我")
        XCTAssertEqual(first.words.map(\.start), [0, 0.5, 1.0]) // 字相对行首 → 绝对秒
        XCTAssertEqual(first.words.map(\.end), [0.5, 1.0, 3.0])
        let second = lyrics.lines[1]
        XCTAssertEqual(second.start, 3.0, accuracy: 1e-9)
        XCTAssertEqual(second.text, "没有字标记的行") // 无字标记 → 整行回退为单字（LDDC 同语义）
        XCTAssertEqual(second.words.count, 1)
        XCTAssertEqual(second.words[0].start, 3.0, accuracy: 1e-9)
        XCTAssertEqual(second.words[0].end, 5.0, accuracy: 1e-9)
    }

    func testParseKwlrcAppliesOffsetTag() throws {
        let kwlrc = "[kwlrc:1]\n[offset:250]\n[1000,1000]<0,1000,0>字"
        let lyrics = try XCTUnwrap(KaraokeLyrics.parse(kwlrc: kwlrc))
        XCTAssertEqual(lyrics.lines[0].start, 0.75, accuracy: 1e-9) // 1000ms − 250ms
    }

    // MARK: 行内按字点亮（时间驱动插值）

    func testLitFlagsFollowWordStartTimes() {
        let words = [KaraokeWord(start: 1.0, end: 1.5, word: "天"), KaraokeWord(start: 1.5, end: 2.0, word: "青")]
        let line = KaraokeLine(start: 1.0, end: 2.0, text: "天青", words: words, translation: nil)
        XCTAssertEqual(line.litFlags(at: 0.9), [false, false]) // 行未开始
        XCTAssertEqual(line.litFlags(at: 1.2), [true, false]) // 首字演唱中
        XCTAssertEqual(line.litFlags(at: 1.7), [true, true]) // 次字演唱中
        XCTAssertEqual(line.litFlags(at: 9), [true, true]) // 行已结束
        XCTAssertEqual(line.litFlags(at: .nan), [false, false]) // 非法进度不点亮
        XCTAssertEqual(KaraokeLine(start: 0, end: 1, text: "空", words: [], translation: nil).litFlags(at: 1), [])
    }
}

final class KaraokeTimelineTests: XCTestCase {
    private func line(start: Double, end: Double, text: String) -> KaraokeLine {
        let words = [KaraokeWord(start: start, end: end, word: text)]
        return KaraokeLine(start: start, end: end, text: text, words: words, translation: nil)
    }

    private func timeline() -> KaraokeTimeline {
        KaraokeTimeline([
            line(start: 10, end: 13, text: "突然的自我"),
            line(start: 30, end: 33, text: "突然的自我"), // 副歌重复文本
            line(start: 50, end: 53, text: "另外一行"),
        ])
    }

    // MARK: 逐行 → 字级行对齐（文本一致优先，时刻取最近；无文本命中按 0.75s 容差）

    func testTextMatchWinsAcrossTimelineDriftAndPicksNearestInstance() {
        // 网易 lrc 与 yrc 行集漂移实测取证（2026-11-22，5264842 行差 4 行、时刻漂移秒级）：
        // 文本一致即命中，忽略时刻差。
        XCTAssertEqual(timeline().line(matching: "突然的自我", at: 31)?.start, 30)
        XCTAssertEqual(timeline().line(matching: "突然的自我", at: 11)?.start, 10)
        // 同文本歧义（副歌重复）取起始时刻最近者。
        XCTAssertEqual(timeline().line(matching: "突然的自我", at: 29.8)?.start, 30)
        // 歌词行带空白变体仍按去空白后命中（krc 字间空格 vs lrc 无空格）。
        XCTAssertEqual(timeline().line(matching: "突然 的自我", at: 10.2)?.start, 10)
    }

    func testTimeFallbackOnlyWithinToleranceAndStaticLinesTextOnly() {
        XCTAssertEqual(timeline().line(matching: "别的词", at: 50.4)?.start, 50) // 无文本命中 + 容差内
        XCTAssertNil(timeline().line(matching: "别的词", at: 52)) // 超出容差不硬凑
        XCTAssertEqual(timeline().line(matching: "突然的自我", at: nil)?.start, 10) // 静态行（无时刻）文本命中
        XCTAssertNil(timeline().line(matching: "没有的", at: nil))
        XCTAssertNil(KaraokeTimeline([]).line(matching: "突然的自我", at: 10))
    }

    // MARK: 行高亮决策（FR-034 按字 / FR-033 字级缺失回退 / FR-035 VO 降级）

    func testRowHighlightDegradesForVoiceOverAndMissingWordData() {
        let lyricLine = BuiltinLyrics.LyricLine(time: 29.9, text: "突然的自我")
        XCTAssertEqual(timeline().rowHighlight(for: lyricLine, isCurrent: true, voiceOver: true), .line) // VO 一律逐行
        XCTAssertEqual(timeline().rowHighlight(for: lyricLine, isCurrent: true, voiceOver: false),
                       .words(line(start: 30, end: 33, text: "突然的自我"))) // 命中即按字
        XCTAssertEqual(timeline().rowHighlight(for: BuiltinLyrics.LyricLine(time: 45, text: "没有的行"),
                                               isCurrent: true, voiceOver: false), .line) // 字级缺失回退逐行
        XCTAssertNil(timeline().rowHighlight(for: lyricLine, isCurrent: false, voiceOver: false)) // 非当前行不做决策
    }

    func testEmptyTimelineDegradesEveryRowToLine() {
        let timeline = KaraokeTimeline([])
        XCTAssertEqual(timeline.rowHighlight(for: BuiltinLyrics.LyricLine(time: 1, text: "任意"), isCurrent: true, voiceOver: false), .line)
        XCTAssertEqual(timeline.rowHighlight(for: BuiltinLyrics.LyricLine(time: 1, text: "任意"), isCurrent: true, voiceOver: true), .line)
    }
}

final class KaraokeSourceTests: XCTestCase {
    private static let scripted = KaraokeLyrics(lines: [.init(start: 0, end: 1, text: "脚本", words: [], translation: nil)])
    private static let native = KaraokeLyrics(lines: [.init(start: 0, end: 1, text: "原生", words: [], translation: nil)])

    func testScriptChannelWinsAndNativeIsSkipped() async {
        // 脚本 lxlyric 命中优先；原生未被请求（以抛错代替状态记录，闭包不捕获 self）。
        let lyrics = (try? await KaraokeSource.resolve(
            script: { Self.scripted },
            native: { throw Failure(message: "原生不应被请求") })) ?? nil
        XCTAssertEqual(lyrics, Self.scripted)
    }

    func testNilScriptGoesStraightToNative() async {
        let lyrics = (try? await KaraokeSource.resolve(script: nil, native: { Self.native })) ?? nil
        XCTAssertEqual(lyrics, Self.native) // 无启用音源直连原生
    }

    func testScriptFailureFallsBackToNative() async {
        let lyrics = (try? await KaraokeSource.resolve(
            script: { throw Failure(message: "脚本未回传 lxlyric") },
            native: { Self.native })) ?? nil
        XCTAssertEqual(lyrics, Self.native) // 脚本未命中 → 原生兜底
    }

    func testBothChannelsMissingYieldNilForLineFallback() async {
        let lyrics = (try? await KaraokeSource.resolve(
            script: { throw Failure(message: "脚本无") },
            native: { throw Failure(message: "原生无") })) ?? nil
        XCTAssertNil(lyrics) // 双通道皆未命中 → 回退逐行
    }

    func testCancellationAbortsBeforeNativeFallback() async {
        do {
            _ = try await KaraokeSource.resolve(script: { throw CancellationError() },
                                                native: { throw Failure(message: "原生不应被请求") })
            XCTFail("取消必须向上传播")
        } catch is CancellationError {
        } catch { XCTFail("意外错误：\(error)") }
    }
}

final class KaraokeLyricsCacheTests: XCTestCase {
    func testRetainsFailuresEvictsOldestBeyondCapacityAndSupportsRemoval() {
        var cache = KaraokeLyricsCache()
        let lyrics = KaraokeLyrics(lines: [])
        cache["a"] = .success(lyrics)
        cache["b"] = .failure(Failure(message: "探测失败也缓存"))
        guard case .success(let hit)? = cache["a"], hit == lyrics else { return XCTFail("命中应原样返回") }
        guard case .failure(let miss)? = cache["b"], (miss as? Failure) == Failure(message: "探测失败也缓存") else {
            return XCTFail("失败结果应原样保留")
        }
        for index in 0..<(KaraokeLyricsCache.capacity - 1) { cache["c\(index)"] = .success(lyrics) } // 33 条触发淘汰
        XCTAssertNil(cache["a"]) // 超容量淘汰最旧
        guard case .success(let kept)? = cache["c0"] else { return XCTFail("新条目应保留") }
        XCTAssertEqual(kept, lyrics)
        cache["c0"] = nil
        XCTAssertNil(cache["c0"]) // 显式移除
    }
}

final class BuiltinWordLyricsTests: XCTestCase {
    // FR-033 原生直连：网易 yrc 明文（POST /api/song/lyric/v1，yv=1；实测取证 2026-11-22：
    // Content-Type 必须 x-www-form-urlencoded，application/json 会被 400 拒绝）；QQ qrc
    // 密文（musicu.fcg GetPlayLyricInfo，songMID 直取，hex 密文）；酷狗 krc 密文
    // （download fmt=krc，"krc1" 魔数）。解密链见 KaraokeDecryptorTests。

    func testWordLyricFetchesNetEaseYrcViaFormPost() async throws {
        let lyrics = BuiltinLyrics { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.host, "music.163.com")
            XCTAssertEqual(request.url?.path, "/api/song/lyric/v1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://music.163.com/")
            XCTAssertEqual(String(data: request.httpBody ?? Data(), encoding: .utf8), "id=5264842&yv=1")
            return try reply(request, #"{"code":200,"yrc":{"version":7,"lyric":"[0,100](0,50,0)你(50,50,0)好"}}"#)
        }
        let text = try await lyrics.wordLyric(for: song(.wy, "5264842"))
        XCTAssertEqual(text, "[0,100](0,50,0)你(50,50,0)好")
        XCTAssertEqual(KaraokeLyrics.parse(yrc: text)?.lines.first?.text, "你好") // 拉取产物可直接解析
    }

    func testWordLyricReportsMissWhenYrcAbsentOrUnavailable() async {
        let absent = BuiltinLyrics { request in try reply(request, #"{"code":200,"lrc":{"version":6,"lyric":"[00:01]a"}}"#) }
        do { _ = try await absent.wordLyric(for: song(.wy, "186016")); XCTFail("无 yrc 应报未命中") }
        catch { XCTAssertEqual(error as? BuiltinLyricsError, .noLyrics) }

        let down = BuiltinLyrics { request in try reply(request, #"{"code":301}"#, status: 301) }
        do { _ = try await down.wordLyric(for: song(.wy, "186016")); XCTFail("非 2xx 应报不可用") }
        catch { XCTAssertEqual(error as? NativeCatalogError, .unavailable) }
    }

    func testWordLyricOnlySupportsNetEaseOnlineSongs() async {
        let lyrics = BuiltinLyrics { _ in XCTFail("不支持站点不应发请求"); throw Failure(message: "不应请求") }
        do { _ = try await lyrics.wordLyric(for: song(.kw, "1564837")); XCTFail("酷我无字级直连接口") }
        catch { XCTAssertEqual(error as? NativeCatalogError, .unsupported) }
        do { _ = try await lyrics.wordLyric(for: song(.mg, "6005691C9EAB")); XCTFail("咪咕无字级直连接口") }
        catch { XCTAssertEqual(error as? NativeCatalogError, .unsupported) }
        do { _ = try await lyrics.wordLyric(for: song(.wy, "local:abc")); XCTFail("本地曲目无字级直连") }
        catch { XCTAssertEqual(error as? NativeCatalogError, .unsupported) }
        do { _ = try await lyrics.wordLyric(for: CatalogItem(site: .wy, kind: .album, key: "123", title: "")); XCTFail("仅歌曲有字级直连") }
        catch { XCTAssertEqual(error as? NativeCatalogError, .unsupported) }
    }

    // MARK: QQ qrc 原生直连（musicu.fcg GetPlayLyricInfo；实测取证 2026-11-22：songMID
    // 直取 + 空 names/interval 即可用，回包 data.lyric 为大写 hex 密文，qrc_t≠0 才是逐字）

    func testWordLyricFetchesQQQrcHexAndDecryptsToXml() async throws {
        let encrypted = try karaokeFixtureData("qq-qrc-encrypted.bin")
        let hex = encrypted.map { String(format: "%02X", $0) }.joined()
        let lyrics = BuiltinLyrics { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.host, "u.y.qq.com")
            XCTAssertEqual(request.url?.path, "/cgi-bin/musicu.fcg")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://y.qq.com/")
            XCTAssertEqual(param(request, "g_tk"), "5381")
            let data = try XCTUnwrap(param(request, "data"))
            XCTAssertTrue(data.contains(#""songMID":"0039MnYb0qxYhV""#), "songMID 直取（slim 条目可用）")
            XCTAssertTrue(data.contains(#""qrc":1"#))
            XCTAssertTrue(data.contains(#""method":"GetPlayLyricInfo""#))
            let body = "{\"code\":0,\"music.musichallSong.PlayLyricInfo\":{\"code\":0,\"data\":"
                + "{\"qrc\":1,\"qrc_t\":1761231326,\"lyric\":\"\(hex)\"}}}"
            return try reply(request, body)
        }
        let text = try await lyrics.wordLyric(for: song(.tx, "0039MnYb0qxYhV"))
        XCTAssertEqual(text, try karaokeFixtureText("qq-qrc-decrypted.txt"))
        XCTAssertEqual(KaraokeLyrics.parse(qrc: text)?.lines.first?.text, "合成歌词 (Test)样本行") // 拉取产物可直接解析
    }

    func testWordLyricReportsMissWhenQQLyricIsNotQrc() async {
        // qrc_t = 0：回包只有逐行 lrc（无加密逐字）→ 通道未命中
        let plain = BuiltinLyrics { request in
            try reply(request, #"{"code":0,"music.musichallSong.PlayLyricInfo":{"code":0,"data":{"qrc":1,"qrc_t":0,"lyric":"ABCD"}}}"#)
        }
        do { _ = try await plain.wordLyric(for: song(.tx, "0039MnYb0qxYhV")); XCTFail("非 qrc 应报未命中") }
        catch { XCTAssertEqual(error as? BuiltinLyricsError, .unsupportedFormat) }

        let empty = BuiltinLyrics { request in
            try reply(request, #"{"code":0,"music.musichallSong.PlayLyricInfo":{"code":0,"data":{"qrc":1,"qrc_t":1761231326,"lyric":""}}}"#)
        }
        do { _ = try await empty.wordLyric(for: song(.tx, "0039MnYb0qxYhV")); XCTFail("无歌词应报未命中") }
        catch { XCTAssertEqual(error as? BuiltinLyricsError, .noLyrics) }
    }

    // MARK: 酷狗 krc 原生直连（search → download fmt=krc；实测取证 2026-11-22）

    func testWordLyricFetchesKugouKrcAndDecryptsToKwlrc() async throws {
        let hash = "30b7cfdf98882a0fe70bcf67954c148e"
        let encrypted = try karaokeFixtureData("kugou-krc-encrypted.bin")
        let lyrics = BuiltinLyrics { request in
            XCTAssertEqual(request.url?.host, "lyrics.kugou.com")
            if request.url?.path == "/search" {
                XCTAssertEqual(param(request, "hash"), hash)
                return try reply(request, #"{"status":200,"candidates":[{"id":170667502,"accesskey":"fixture-access-key","krctype":1}]}"#)
            }
            XCTAssertEqual(request.url?.path, "/download")
            XCTAssertEqual(param(request, "id"), "170667502")
            XCTAssertEqual(param(request, "accesskey"), "fixture-access-key")
            XCTAssertEqual(param(request, "fmt"), "krc")
            XCTAssertEqual(param(request, "client"), "mobi")
            XCTAssertEqual(param(request, "charset"), "utf8")
            let body = "{\"status\":200,\"error_code\":0,\"fmt\":\"krc\",\"contenttype\":0,\"content\":\"\(encrypted.base64EncodedString())\"}"
            return try reply(request, body)
        }
        let text = try await lyrics.wordLyric(for: song(.kg, hash, fields: ["hash": hash]))
        XCTAssertEqual(text, try karaokeFixtureText("kugou-krc-decrypted.txt"))
        let parsed = try XCTUnwrap(KaraokeLyrics.parse(kwlrc: text))
        XCTAssertEqual(parsed.lines.count, 2) // 拉取产物可直接解析
        XCTAssertEqual(parsed.lines.first?.text, "合成歌词")
    }

    func testWordLyricReportsMissWhenKugouHasOnlyPlainText() async {
        // contenttype=2：站点只回逐行明文（无 krc）→ 通道未命中
        let lyrics = BuiltinLyrics { request in
            if request.url?.path == "/search" {
                return try reply(request, #"{"status":200,"candidates":[{"id":42,"accesskey":"k"}]}"#)
            }
            let content = Data("[00:01]逐行".utf8).base64EncodedString()
            return try reply(request, "{\"status\":200,\"error_code\":0,\"fmt\":\"lrc\",\"contenttype\":2,\"content\":\"\(content)\"}")
        }
        do { _ = try await lyrics.wordLyric(for: song(.kg, "30b7cfdf98882a0fe70bcf67954c148e")); XCTFail("纯文本应报未命中") }
        catch { XCTAssertEqual(error as? BuiltinLyricsError, .unsupportedFormat) }
    }
}

// MARK: 解密链（FR-033 QQ qrc 变体 DES / 酷狗 krc 异或；合成离线 fixture，QQ 密文由 MIT 原始 C# 实现生成）

final class KaraokeDecryptorTests: XCTestCase {
    func testQqQrcDecryptsSyntheticFixture() throws {
        let hex = try karaokeFixtureData("qq-qrc-encrypted.bin").map { String(format: "%02X", $0) }.joined()
        let xml = try XCTUnwrap(KaraokeDecryptor.qqQrc(hex))
        XCTAssertEqual(xml, try karaokeFixtureText("qq-qrc-decrypted.txt"))
    }

    func testQqQrcBlockCipherMatchesPinnedReference() throws {
        // Expected ciphertext was generated by the original MIT C# implementation.
        let hex = "CE92CAC4EA3C8406CEF33D598DB37D30"
        XCTAssertEqual(try XCTUnwrap(KaraokeDecryptor.tripleDesDecrypt(hex)), Data(0..<16))
    }

    func testNativeDecoderRejectsInvalidBuffersAndSupportsInPlace() {
        XCTAssertFalse(LXQQMusicDecrypt(nil, 8, nil))
        var bytes = [UInt8](repeating: 0, count: 8)
        bytes.withUnsafeMutableBufferPointer { buffer in
            XCTAssertFalse(LXQQMusicDecrypt(buffer.baseAddress, 0, buffer.baseAddress))
            XCTAssertFalse(LXQQMusicDecrypt(buffer.baseAddress, 7, buffer.baseAddress))
            XCTAssertFalse(LXQQMusicDecrypt(buffer.baseAddress, 8, nil))
        }
        let hex = "CE92CAC4EA3C8406CEF33D598DB37D30"
        bytes = stride(from: 0, to: hex.count, by: 2).map { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        }
        bytes.withUnsafeMutableBufferPointer { buffer in
            XCTAssertTrue(LXQQMusicDecrypt(buffer.baseAddress, buffer.count, buffer.baseAddress))
        }
        XCTAssertEqual(bytes, Array(0..<16))
    }

    func testQqQrcRejectsMalformedInput() {
        XCTAssertNil(KaraokeDecryptor.qqQrc("zz")) // 非 hex
        XCTAssertNil(KaraokeDecryptor.qqQrc("abc")) // 半字节
        XCTAssertNil(KaraokeDecryptor.qqQrc(String(repeating: "41", count: 5))) // 非 8 字节对齐
        XCTAssertNil(KaraokeDecryptor.qqQrc(String(repeating: "00", count: 8))) // 非法 zlib 流
    }

    func testKugouKrcDecryptsSyntheticFixture() throws {
        let decrypted = try XCTUnwrap(KaraokeDecryptor.kugouKrc(try karaokeFixtureData("kugou-krc-encrypted.bin")))
        XCTAssertEqual(decrypted, try karaokeFixtureText("kugou-krc-decrypted.txt"))
        XCTAssertNotNil(KaraokeLyrics.parse(kwlrc: decrypted)) // 拉取产物可直接解析
    }

    func testKugouKrcRejectsMissingMagicAndCorruptStreams() {
        XCTAssertNil(KaraokeDecryptor.kugouKrc(Data("krc2只有魔数不对".utf8))) // 魔数必须 krc1
        XCTAssertNil(KaraokeDecryptor.kugouKrc(Data("krc1".utf8))) // 只有魔数
        XCTAssertNil(KaraokeDecryptor.kugouKrc(Data("krc1乱码".utf8))) // 非法 zlib 流
    }
}

private func param(_ request: URLRequest, _ name: String) -> String? {
    request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value }
}

// MARK: 脚本回包 lxlyric 字段提取（FR-033 脚本通道）

@MainActor private final class LyricProbeHost: MusicScriptHosting {
    typealias Object = MusicScriptWire.Object
    var onScriptAction: ((Object) -> Void)?
    var includeLxlyric = true
    func loadScript(scriptInfo: Object) {
        onScriptAction?(["action": "init", "data": try! MusicScriptWire.encode([
            "status": true, "info": ["sources": ["kg": ["actions": ["lyric"], "qualitys": ["128k"], "type": "music"] as Object]],
        ] as Object)])
    }
    func sendAction(action: String, info: String) {
        let envelope = try! MusicScriptWire.decode(info)
        var data: Object = ["lyric": "[00:01]逐行词"]
        if includeLxlyric { data["lxlyric"] = #"{"lines":[{"words":[{"start":0,"end":1,"word":"字"}]}]}"# }
        onScriptAction?(["action": "response", "data": try! MusicScriptWire.encode([
            "requestKey": envelope["requestKey"]!, "status": true,
            "result": ["source": "kg", "action": "lyric", "data": data] as Object,
        ] as Object)])
    }
    func destroy() {}
}

@MainActor final class ScriptLxlyricExtractionTests: XCTestCase {
    private let item = CatalogItem(site: .kg, kind: .song, key: "42", title: "T")

    private func makeSession(includeLxlyric: Bool) -> MusicScriptSession {
        let host = LyricProbeHost()
        host.includeLxlyric = includeLxlyric
        return MusicScriptSession(id: UUID(), host: host, http: MusicScriptHTTP.makeSession(), timeout: 5_000_000_000)
    }

    func testResolveSurfacesLxlyricAlongsideLyric() async throws {
        let session = makeSession(includeLxlyric: true)
        try await session.start(try MusicScript.preview(Data("/* @name 逐字源 */\nlx.on()".utf8), origin: "test.js"))
        let result = try await session.resolve("lyric", item: item)
        XCTAssertEqual(result.value, "[00:01]逐行词") // 逐行文本通道不变
        XCTAssertEqual(result.lxlyric, #"{"lines":[{"words":[{"start":0,"end":1,"word":"字"}]}]}"#) // 字级字段透出
    }

    func testResolveReturnsNilLxlyricWhenFieldAbsent() async throws {
        let session = makeSession(includeLxlyric: false)
        try await session.start(try MusicScript.preview(Data("/* @name 逐字源 */\nlx.on()".utf8), origin: "test.js"))
        let result = try await session.resolve("lyric", item: item)
        XCTAssertEqual(result.value, "[00:01]逐行词")
        XCTAssertNil(result.lxlyric) // 老音源无该字段 → 脚本通道未命中
    }
}
