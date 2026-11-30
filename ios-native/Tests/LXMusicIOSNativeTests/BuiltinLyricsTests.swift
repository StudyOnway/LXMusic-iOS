import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import LXMusicIOSNative

private func song(_ site: MusicSite, _ key: String = "123", fields: [String: String] = [:]) -> CatalogItem {
    CatalogItem(site: site, kind: .song, key: key, title: "", fields: fields)
}

private func reply(_ request: URLRequest, _ body: String, status: Int = 200) throws -> (Data, URLResponse) {
    let url = try XCTUnwrap(request.url)
    XCTAssertEqual(url.scheme, "https")
    return (Data(body.utf8), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
}

private func stub(_ body: String, status: Int = 200) -> BuiltinLyrics {
    BuiltinLyrics { try reply($0, body, status: status) }
}

private func param(_ request: URLRequest, _ name: String) -> String? {
    request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value }
}

@MainActor
final class BuiltinLyricsTests: XCTestCase {
    private func expectError<E: Error & Equatable>(_ expected: E, _ lyrics: BuiltinLyrics, _ item: CatalogItem,
                                                   file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await lyrics.lyric(for: item)
            XCTFail("Expected \(expected) for \(item.site)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? E, expected, "Unexpected error: \(error)", file: file, line: line)
        }
    }

    func testKuwoConvertsSecondsAndPreservesSimultaneousLines() async throws {
        let lyrics = BuiltinLyrics { request in
            XCTAssertEqual(request.url?.host, "www.kuwo.cn")
            XCTAssertEqual(param(request, "musicId"), "1564837")
            return try reply(request, #"{"code":200,"data":{"lrclist":[{"time":"59.9996","lineLyric":"First"},{"time":60,"lineLyric":"第二行"}]}}"#)
        }
        let text = try await lyrics.lyric(for: song(.kw, "1564837"))
        XCTAssertEqual(text, "[01:00.000]First\n[01:00.000]第二行")
    }

    func testKugouSearchesOnlyByHashAndDownloadsPlainLRC() async throws {
        let hash = "B3A52A7A958BF0AED0EBFBA2E9A818B7", lrc = "[01:02.03]一行"
        let lyrics = BuiltinLyrics { request in
            XCTAssertEqual(request.url?.host, "lyrics.kugou.com")
            if request.url?.path == "/search" {
                XCTAssertEqual(param(request, "hash"), hash)
                XCTAssertNil(param(request, "keyword"))
                return try reply(request, #"{"status":200,"candidates":[{"id":42,"accesskey":"a+b&c","krctype":1}]}"#)
            }
            XCTAssertEqual(request.url?.path, "/download")
            XCTAssertEqual(param(request, "id"), "42")
            XCTAssertEqual(param(request, "accesskey"), "a+b&c")
            XCTAssertEqual(param(request, "fmt"), "lrc")
            return try reply(request, "{\"status\":200,\"error_code\":0,\"fmt\":\"lrc\",\"content\":\"\(Data(lrc.utf8).base64EncodedString())\"}")
        }
        let text = try await lyrics.lyric(for: song(.kg, "20505418", fields: ["hash": hash]))
        XCTAssertEqual(text, lrc)
    }

    func testQQUsesMIDAndRequestsPlainText() async throws {
        let lyrics = BuiltinLyrics { request in
            XCTAssertEqual(request.url?.host, "c.y.qq.com")
            XCTAssertEqual(param(request, "songmid"), "0039MnYb0qxYhV")
            XCTAssertEqual(param(request, "nobase64"), "1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://y.qq.com/portal/player.html")
            return try reply(request, #"{"code":0,"retcode":0,"subcode":0,"lyric":"[00:02]A\r\n[00:03]B"}"#)
        }
        let text = try await lyrics.lyric(for: song(.tx, "0039MnYb0qxYhV"))
        XCTAssertEqual(text, "[00:02]A\n[00:03]B")
    }

    func testNetEaseReturnsPrimaryLyricsAndRepairsLegacyTimestamps() async throws {
        let lyrics = BuiltinLyrics { request in
            XCTAssertEqual(request.url?.host, "music.163.com")
            XCTAssertEqual(param(request, "id"), "186016")
            return try reply(request, #"{"code":200,"lrc":{"lyric":"[01:23:45]Line"},"tlyric":{"lyric":"Translation"}}"#)
        }
        let text = try await lyrics.lyric(for: song(.wy, "186016"))
        // 2-digit colon fractions are centiseconds, so the repaired tag carries the
        // millisecond-exact 3-digit form (lrc-file-parser 2.5.0 fraction semantics).
        XCTAssertEqual(text, "[01:23.450]Line")
    }

    func testNetEaseLegacyTimestampsMatchLrcFileParser25Semantics() async throws {
        let lyrics = stub(#"{"code":200,"lrc":{"lyric":"[01:23:45]A\n[00:00:00]B\n[00:12:05]C\n[00:12:345]D\n[00:01:05][00:05:10]E\n[0:12:34]F\n[00:02]G\n[00:01:02:03]H\n[00:12.345]I\n[123:45:67]J"}}"#)
        let text = try await lyrics.lyric(for: song(.wy))
        // Per lyswhut/lrc-file-parser v2.5.0 (commit 103e29a7): 2-digit fractions are
        // centiseconds (x10 ms, e.g. :05 -> 50ms — the value 2.4.2 mis-scaled to 500ms),
        // 3-digit fractions are milliseconds, multi-tag lines repair per tag, and forms the
        // upstream parser drops anyway (no fraction, four components) stay untouched.
        XCTAssertEqual(text, "[01:23.450]A\n[00:00.000]B\n[00:12.050]C\n[00:12.345]D\n[00:01.050][00:05.100]E\n[0:12.340]F\n[00:02]G\n[00:01:02:03]H\n[00:12.345]I\n[123:45.670]J")
    }

    func testMiguUsesCopyrightOrSongIDAndPrefersPlainResource() async throws {
        for fields in [["copyrightId": "60054701923"], [:]] {
            let lyrics = BuiltinLyrics { request in
                if request.url?.host == "c.musicapp.migu.cn" {
                    XCTAssertEqual(param(request, "copyrightId"), fields["copyrightId"])
                    XCTAssertEqual(param(request, "resourceId"), fields.isEmpty ? "3790007" : nil)
                    return try reply(request, #"{"code":"000000","resource":[{"lrcUrl":"http://d.musicapp.migu.cn/words","mrcUrl":"https://d.musicapp.migu.cn/encrypted"}]}"#)
                }
                XCTAssertEqual(request.url?.absoluteString, "https://d.musicapp.migu.cn/words")
                return try reply(request, "\u{FEFF}[00:02]歌词\r\n")
            }
            let text = try await lyrics.lyric(for: song(.mg, "3790007", fields: fields))
            XCTAssertEqual(text, "[00:02]歌词")
        }
    }

    func testExplicitAbsenceIsDistinctFromFailureOnEverySite() async {
        let cases: [(CatalogItem, String)] = [
            (song(.kw), #"{"code":200,"data":{"lrclist":[]}}"#),
            (song(.kg, "B3A52A7A958BF0AED0EBFBA2E9A818B7"), #"{"status":200,"candidates":[]}"#),
            (song(.tx), #"{"code":0,"lyric":" "}"#),
            (song(.wy), #"{"code":200,"uncollected":true,"lrc":{"lyric":"[00:00.00]暂无歌词"}}"#),
            (song(.wy), #"{"code":200,"nolyric":true}"#),
            (song(.wy), #"{"code":200,"lrc":{"lyric":"[ti:title]\n[00:00.00]纯音乐，请欣赏"}}"#),
            (song(.mg), #"{"code":"000000","resource":[]}"#),
        ]
        for (item, body) in cases { await expectError(BuiltinLyricsError.noLyrics, stub(body), item) }
    }

    func testProviderErrorsAndMalformedDataAreNotNoLyrics() async {
        await expectError(NativeCatalogError.unavailable, stub("", status: 503), song(.wy))
        await expectError(NativeCatalogError.unavailable, stub(#"{"code":-1,"uncollected":true}"#), song(.wy))
        await expectError(NativeCatalogError.unavailable, stub(#"{"code":0,"subcode":1101,"lyric":""}"#), song(.tx))
        await expectError(NativeCatalogError.offline, BuiltinLyrics { _ in throw URLError(.notConnectedToInternet) }, song(.wy))
        await expectError(NativeCatalogError.malformed, stub(#"{"code":200,"data":{}}"#), song(.kw))
        await expectError(NativeCatalogError.malformed, stub(#"{"code":200,"data":{"lrclist":[{"time":"1e100","lineLyric":"X"}]}}"#), song(.kw))
        let badDownload = BuiltinLyrics { request in
            try reply(request, request.url?.path == "/search" ? #"{"status":200,"candidates":[{"id":"42","accesskey":"ok"}]}"# : #"{"status":200,"fmt":"lrc","content":"!"}"#)
        }
        await expectError(NativeCatalogError.malformed, badDownload, song(.kg, "B3A52A7A958BF0AED0EBFBA2E9A818B7"))
        await expectError(BuiltinLyricsError.unsupportedFormat, stub(#"{"code":"000000","resource":[{"mrcUrl":"encrypted"}]}"#), song(.mg))
    }

    func testMiguDirectResourceRejectsErrorPagesAndUntrustedHosts() async {
        let item = song(.mg, fields: ["lrcUrl": "https://d.musicapp.migu.cn/words"])
        for body in ["<!DOCTYPE html><title>Unavailable</title>", #"{"code":403,"info":"Forbidden"}"#] {
            let lyrics = BuiltinLyrics { request in
                XCTAssertEqual(request.url?.host, "d.musicapp.migu.cn")
                return try reply(request, body)
            }
            await expectError(NativeCatalogError.malformed, lyrics, item)
        }
        let noRequest = BuiltinLyrics { _ in XCTFail("Unexpected network request"); throw URLError(.badURL) }
        await expectError(NativeCatalogError.malformed, noRequest, song(.mg, fields: ["lrcUrl": "https://d.musicapp.migu.cn.invalid/x"]))
        await expectError(NativeCatalogError.unsupported, noRequest, song(.kw, "local:abc"))
        await expectError(NativeCatalogError.unsupported, noRequest, CatalogItem(site: .wy, kind: .album, key: "123", title: ""))
    }

    func testAppleMusicLyricsOnlyUseTheMatchingRecording() async throws {
        let recording = CatalogItem(site: .am, kind: .song, key: "apple-id", title: "Sample", subtitle: "Artist", fields: ["duration": "60"])
        let source = BuiltinLyrics { request in
            if request.url?.path.contains("search") == true {
                return try reply(request, #"{"code":200,"result":{"songs":[{"name":"Sample","ar":[{"name":"Cover"}],"id":1,"dt":60000},{"name":"Sample","ar":[{"name":"Artist"}],"id":2,"dt":92000},{"name":"Sample","ar":[{"name":"Artist"}],"id":3,"dt":61000}]}}"#)
            }
            XCTAssertEqual(param(request, "id"), "3")
            return try reply(request, #"{"code":200,"lrc":{"lyric":"[00:01]First\n[00:02]Second"}}"#)
        }
        let raw = try await source.lyric(for: recording)
        XCTAssertEqual(BuiltinLyrics.timedLines(from: raw).map(\.text), ["First", "Second"])
    }

    func testLiveAppleMusicLyricMatch() async throws {
        guard ProcessInfo.processInfo.environment["LX_LIVE_LYRICS"] == "1" else { throw XCTSkip("Enable the online lyrics probe") }
        let item = CatalogItem(site: .am, kind: .song, key: "am-probe", title: "海阔天空", subtitle: "Beyond", fields: ["duration": "326"])
        let raw = try await BuiltinLyrics().lyric(for: item)
        XCTAssertGreaterThan(BuiltinLyrics.timedLines(from: raw).filter { $0.time != nil }.count, 5)
    }

    func testLiveProviderLyrics() async throws {
        guard ProcessInfo.processInfo.environment["LX_LIVE_LYRICS"] == "1" else { throw XCTSkip("Set LX_LIVE_LYRICS=1 for the five-site network probe.") }
        let items = [song(.kw, "1564837"), song(.kg, "B3A52A7A958BF0AED0EBFBA2E9A818B7"), song(.tx, "0039MnYb0qxYhV"),
                     song(.wy, "186016"), song(.mg, "3790007")]
        for item in items {
            do {
                let text = try await BuiltinLyrics().lyric(for: item)
                XCTAssertNotNil(text.range(of: #"\[\d+:\d{2}"#, options: .regularExpression), "\(item.site): no timestamps")
                XCTAssertGreaterThan(text.components(separatedBy: "\n").count, 3, "\(item.site): incomplete lyrics")
            } catch { XCTFail("\(item.site) live probe: \(error)") }
        }
    }
}

/// 同步歌词解析纯函数（timedLines / currentLineIndex），Linux 同样跑。
final class BuiltinLyricsTimedLinesTests: XCTestCase {
    func testLongTagPrefixKeepsFirstTimestampAndUnicodeContent() {
        let prefix = String(repeating: "[00:01.00][ti:歌曲]", count: 5_000)
        let lines = BuiltinLyrics.timedLines(from: prefix + "最终歌词 🎵")
        XCTAssertEqual(lines, [.init(time: 1, text: "最终歌词 🎵")])
    }

    /// 毫秒取整后比较，避开浮点噪声。
    private func ms(_ line: BuiltinLyrics.LyricLine) -> Int {
        Int(((line.time ?? -999) * 1000).rounded())
    }

    func testTimedLinesPeelsTagsSortsAndExpandsMultiTagLine() {
        let lines = BuiltinLyrics.timedLines(from: "[00:05.100]晚\r\n[01:02.03]早\n[00:01.000][00:09.500]双标签\n[00:03]中")
        // 时间戳剥掉只留文本；乱序行按时间升序；多标签行展开为多行同文本（各标签时间生效，
        // 上游 lrc-file-parser 2.5.0 语义）；无小数标签保留为时间行（上游会丢弃，我们不跟随）。
        XCTAssertEqual(lines.map(\.text), ["双标签", "中", "晚", "双标签", "早"])
        XCTAssertEqual(lines.map(ms), [1_000, 3_000, 5_100, 9_500, 62_030])
    }

    /// 重复副歌多标签：每个标签展开一行同文本，歌词文件无需重复正文（上游 2.1.0 起语义）。
    func testTimedLinesExpandsRepeatedChorusMultiTags() {
        let lines = BuiltinLyrics.timedLines(from: "[00:10][01:10][02:10]副歌\n[00:11][01:11]副歌二")
        XCTAssertEqual(lines.map(\.text), ["副歌", "副歌二", "副歌", "副歌二", "副歌"])
        XCTAssertEqual(lines.map(ms), [10_000, 11_000, 70_000, 71_000, 130_000])
    }

    /// 同刻合并只保留该时刻首个文本：上游按时刻并入 extendedLyrics，本模型无扩展行概念 → 后续文本不保留。
    func testTimedLinesMergesSameInstantLinesKeepingFirstText() {
        XCTAssertEqual(BuiltinLyrics.timedLines(from: "[00:01]后\n[00:01]前").map(\.text), ["后"])
        XCTAssertEqual(BuiltinLyrics.timedLines(from: "[00:05][00:05]重复").map(\.text), ["重复"])
        XCTAssertEqual(BuiltinLyrics.timedLines(from: "[00:02.00]厘\n[00:02.000]毫").map(\.text), ["厘"])
    }

    func testTimedLinesSortsTimedFirstAndAppendsPlainLines() {
        let lines = BuiltinLyrics.timedLines(from: "[00:02]B\n纯文本\n[00:01]A\n[ti:标题]")
        // 混排：时间行排序在前，无时间戳行保持原顺序附尾；纯元数据行不保留。
        XCTAssertEqual(lines.map(\.text), ["A", "B", "纯文本"])
        XCTAssertEqual(lines.map(\.time), [1, 2, nil])
    }

    func testTimedLinesReusesLegacyColonTimestampRepair() {
        // 冒号毫秒按 lrc-file-parser 语义修复（2 位=厘秒、3 位=毫秒）；4 段标签上游丢弃 → 静态原样。
        // 时间行按时间升序（B=0s、F=12.34s、毫=12.345s、A=83.45s），4 段标签行无时间附尾。
        let lines = BuiltinLyrics.timedLines(from: "[01:23:45]A\n[00:00:00]B\n[0:12:34]F\n[00:12:345]毫\n[00:01:02:03]H")
        XCTAssertEqual(lines.map(\.text), ["B", "F", "毫", "A", "[00:01:02:03]H"])
        XCTAssertEqual(lines.map(ms), [0, 12_340, 12_345, 83_450, -999_000])
    }

    /// 厘秒（2 位 ×10）与毫秒（3 位原值）文件按十进制位权解释，同一时刻值（lrc-file-parser 2.5.0 分数语义）。
    func testTimedLinesParsesCentisecondAndMillisecondFiles() {
        XCTAssertEqual(BuiltinLyrics.timedLines(from: "[00:01.00]甲\n[00:02.50]乙\n[00:03.06]丙").map(ms), [1_000, 2_500, 3_060])
        XCTAssertEqual(BuiltinLyrics.timedLines(from: "[00:01.000]甲\n[00:02.500]乙\n[00:03.060]丙").map(ms), [1_000, 2_500, 3_060])
    }

    func testTimedLinesTreatsTimestamplessTextAsStaticAndDropsBlankLines() {
        let lines = BuiltinLyrics.timedLines(from: "第一行\n\n[ti:标题]\n[ar:歌手] 第二行 \n")
        XCTAssertEqual(lines, [BuiltinLyrics.LyricLine(time: nil, text: "第一行"), BuiltinLyrics.LyricLine(time: nil, text: "第二行")])
    }

    func testTimedLinesDropsInterludeAndBlankLines() {
        let lines = BuiltinLyrics.timedLines(from: "[00:01]A\n[00:02]\n   \n[00:03]B")
        XCTAssertEqual(lines.map(\.text), ["A", "B"])
        XCTAssertEqual(lines.map(ms), [1_000, 3_000])
    }

    /// LRC 全局偏移标签：有效时间 = 原时间 − offset/1000（正=提前），只取首个，作用于全部时间标签。
    func testTimedLinesAppliesPositiveOffsetToEveryTimeLine() {
        let lines = BuiltinLyrics.timedLines(from: "[offset:+500]\n[00:10]A\n[00:05.000][00:09]B\n[00:20.500]C")
        // 正偏移提前显示：多标签行展开后的每个时间都减 0.5s，排序随修正后的时间。
        XCTAssertEqual(lines.map(\.text), ["B", "B", "A", "C"])
        XCTAssertEqual(lines.map(ms), [4_500, 8_500, 9_500, 20_000])
    }

    func testTimedLinesAppliesNegativeAndUnsignedOffset() {
        XCTAssertEqual(BuiltinLyrics.timedLines(from: "[offset:-250]\n[00:01]A").map(ms), [1_250])
        XCTAssertEqual(BuiltinLyrics.timedLines(from: "[offset:1000]\n[00:01]A").map(ms), [0])
        XCTAssertEqual(BuiltinLyrics.timedLines(from: "[Offset:200]\n[00:01]A").map(ms), [800]) // 大小写不敏感
    }

    func testTimedLinesFirstOffsetTagWins() {
        let lines = BuiltinLyrics.timedLines(from: "[offset:100]\n[00:10]A\n[offset:9000]\n[00:20]B")
        XCTAssertEqual(lines.map(ms), [9_900, 19_900])
    }

    func testTimedLinesIgnoresInvalidOffsetValues() {
        // 非法值（非 ±纯数字毫秒）不应用偏移；标签行仍按元数据剥离，其余行为不变。
        for value in ["abc", "", "+1.5", "12x3", "-"] {
            let lines = BuiltinLyrics.timedLines(from: "[offset:\(value)]\n[00:01]A\n纯文本")
            XCTAssertEqual(lines.map(\.text), ["A", "纯文本"], "offset value: \(value)")
            XCTAssertEqual(lines.map(ms), [1_000, -999_000], "offset value: \(value)")
        }
    }

    func testCurrentLineIndexLeadTimeAndBoundaries() {
        let lines = [0, 10, 20, 30].map { BuiltinLyrics.LyricLine(time: Double($0), text: "\($0)") }
        XCTAssertEqual(BuiltinLyrics.currentLineIndex(in: lines, at: -5), 0) // 早于首行 → 首行
        XCTAssertEqual(BuiltinLyrics.currentLineIndex(in: lines, at: 9.5), 0) // 9.5+0.3 < 10
        XCTAssertEqual(BuiltinLyrics.currentLineIndex(in: lines, at: 9.8), 1) // 0.3 秒提前量
        XCTAssertEqual(BuiltinLyrics.currentLineIndex(in: lines, at: 10), 1)
        XCTAssertEqual(BuiltinLyrics.currentLineIndex(in: lines, at: 29.75), 3) // 29.75+0.3 ≥ 30
        XCTAssertEqual(BuiltinLyrics.currentLineIndex(in: lines, at: 999), 3) // 超尾 → 末行
        // 混排（timedLines 输出里时间行在前）：position 早于首行也返回首个时间行。
        XCTAssertEqual(BuiltinLyrics.currentLineIndex(in: [BuiltinLyrics.LyricLine(time: nil, text: "静态"), lines[0]], at: 5), 1)
        // 全部无时间戳（静态文本）或空 → nil。
        XCTAssertNil(BuiltinLyrics.currentLineIndex(in: [BuiltinLyrics.LyricLine(time: nil, text: "静态")], at: 5))
        XCTAssertNil(BuiltinLyrics.currentLineIndex(in: [], at: 5))
    }
}
