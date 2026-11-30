import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import LXMusicIOSNative

/// T9/FR-304/FR-305/BR-302 翻译轨：官方轨时间匹配（对齐/不齐/空轨夹具）、译文状态机、
/// 离线翻译调度降级（协议注入 fake translator：成功/失败/不可用/取消）、字级自带翻译
/// （lxlyric translatedLyric / 酷狗 krc 翻译块）与逐行直连轨（网易 tlyric / QQ trans）、
/// 行「翻译」动作决策。全部离线（fixture 内联），Linux 可测。
private func song(_ site: MusicSite, _ key: String = "123", fields: [String: String] = [:]) -> CatalogItem {
    CatalogItem(site: site, kind: .song, key: key, title: "", fields: fields)
}

private func reply(_ request: URLRequest, _ body: String, status: Int = 200) throws -> (Data, URLResponse) {
    let url = try XCTUnwrap(request.url)
    XCTAssertEqual(url.scheme, "https")
    return (Data(body.utf8), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
}

private func param(_ request: URLRequest, _ name: String) -> String? {
    request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value }
}

private struct Failure: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

private func lyricFixtureText(_ name: String) throws -> String {
    try String(contentsOf: Bundle.module.bundleURL.appendingPathComponent("Fixtures/karaoke/\(name)"), encoding: .utf8)
}

private func lyricFixtureData(_ name: String) throws -> Data {
    try Data(contentsOf: Bundle.module.bundleURL.appendingPathComponent("Fixtures/karaoke/\(name)"))
}

/// 离线翻译器 fake（协议注入）：可用性、结果（成功文本/失败/取消）与调用记录全可控。
@MainActor
private final class FakeTranslator: LyricTranslator {
    let available: Bool
    var outcome: Result<String, Error>
    private(set) var calls: [String] = []

    init(available: Bool = true, outcome: Result<String, Error> = .success("译")) {
        self.available = available
        self.outcome = outcome
    }

    func isAvailable() async -> Bool { available }

    func translate(_ text: String) async throws -> String {
        calls.append(text)
        return try outcome.get()
    }
}

// MARK: - 官方轨时间匹配（FR-304：容差就近；未匹配行仅原文）

final class LyricTranslationMatcherTests: XCTestCase {
    private func line(_ time: Double?, _ text: String) -> BuiltinLyrics.LyricLine {
        BuiltinLyrics.LyricLine(time: time, text: text)
    }

    func testMatchedAlignedTrackReturnsTranslationsInOrder() {
        // 对齐夹具：官方轨时刻与原文行一一对应。
        let lines = [line(1, "一"), line(2, "二"), line(3.4, "三")]
        let track = [line(1, "t一"), line(2, "t二"), line(3.4, "t三")]
        XCTAssertEqual(LyricTranslationMatcher.matched(track, for: lines), ["t一", "t二", "t三"])
    }

    func testMatchedUsesNearestWithinToleranceAndDropsBeyond() {
        // 容差就近：0.75s 内取最近；超出容差不硬凑（未匹配行仅原文）。
        let track = [line(1.4, "近轨")]
        XCTAssertEqual(LyricTranslationMatcher.matched(track, for: [line(1, "行")]), ["近轨"])
        XCTAssertEqual(LyricTranslationMatcher.matched(track, for: [line(1.9, "行")]), ["近轨"])
        XCTAssertEqual(LyricTranslationMatcher.matched(track, for: [line(2.3, "行")]), [nil]) // 差 0.9s 超容差
    }

    func testMatchedPicksNearestEntryWithEarlierTieBreak() {
        // 行数不齐夹具：轨两条目夹一行，取时刻最近者；并列取轨内更早条目。
        let track = [line(1, "a"), line(1.6, "b")]
        XCTAssertEqual(LyricTranslationMatcher.matched(track, for: [line(1.2, "行")]), ["a"])
        XCTAssertEqual(LyricTranslationMatcher.matched(track, for: [line(1.4, "行")]), ["b"])
        XCTAssertEqual(LyricTranslationMatcher.matched(track, for: [line(1.3, "行")]), ["a"])
    }

    func testMatchedEmptyTrackStaticLinesAndBlankEntriesYieldNil() {
        // 空轨夹具：无官方轨全 nil；静态行（无时刻）不匹配；空白译文条目不参与。
        let lines = [line(1, "一"), line(nil, "作词：测试")]
        XCTAssertEqual(LyricTranslationMatcher.matched([], for: lines), [nil, nil])
        XCTAssertEqual(LyricTranslationMatcher.matched([line(1, "  ")], for: lines), [nil, nil])
    }
}

// MARK: - 官方轨装配（字级自带优先，直连轨时间匹配补齐）

final class LyricOfficialTranslationTests: XCTestCase {
    private func lyricLine(_ time: Double?, _ text: String) -> BuiltinLyrics.LyricLine {
        BuiltinLyrics.LyricLine(time: time, text: text)
    }

    private func karaokeLine(start: Double, text: String, translation: String?) -> KaraokeLine {
        KaraokeLine(start: start, end: start + 3, text: text, words: [], translation: translation)
    }

    func testResolvePrefersKaraokeAttachedAndFillsRemainderFromDirectTrack() {
        // 字级歌翻译对齐到对应字级行：KaraokeTimeline 行匹配文本一致优先（时刻漂移免疫），
        // 覆盖时间匹配结果；直连轨（网易 tlyric/QQ trans）只补其余行。
        let lines = [lyricLine(10, "突然的自我"), lyricLine(12, "另外一行")]
        let karaoke = KaraokeLyrics(lines: [
            karaokeLine(start: 20, text: "突然的自我", translation: "字级自带译文"), // 时刻漂移 10s，文本一致
            karaokeLine(start: 12, text: "另外一行", translation: nil),
        ])
        let direct = [lyricLine(12, "直连译文"), lyricLine(10, "直连旧译文")]
        XCTAssertEqual(
            LyricOfficialTranslation.resolve(lines: lines, karaoke: karaoke, directTrack: direct),
            ["字级自带译文", "直连译文"])
    }

    func testResolveWithNeitherSourceYieldsAllNil() {
        let lines = [lyricLine(1, "一"), lyricLine(nil, "注")]
        XCTAssertEqual(LyricOfficialTranslation.resolve(lines: lines, karaoke: nil, directTrack: []), [nil, nil])
    }
}

// MARK: - 译文状态机（交替展示输入；BR-302 仅内存）

final class LyricTranslationsTests: XCTestCase {
    func testMatchedInitStateTextAndHasOfficial() {
        let translations = LyricTranslations(matched: ["官方", nil])
        XCTAssertEqual(translations.states, [.official("官方"), .original])
        XCTAssertTrue(translations.hasOfficial)
        XCTAssertEqual(translations[0].text, "官方")
        XCTAssertNil(translations[1].text) // 无译文 → 行保持原文（无译文行）
        XCTAssertFalse(LyricTranslations(matched: [nil, nil]).hasOfficial)
    }

    func testOfflineTransitionsAndBoundsGuard() {
        var translations = LyricTranslations(matched: [nil, nil])
        translations.set(0, .loading)
        XCTAssertEqual(translations[0], .loading)
        translations.set(0, .offline("离线"))
        XCTAssertEqual(translations[0], .offline("离线"))
        translations.set(1, .loading)
        translations.set(1, .original) // 失败回原文
        XCTAssertEqual(translations[1], .original)
        translations.set(99, .offline("越界忽略"))
        XCTAssertEqual(translations.states.count, 2)
        XCTAssertEqual(translations[-1], .original)
    }
}

// MARK: - 离线翻译调度（FR-305：协议注入；失败/不可用降级播报）

@MainActor
final class LyricOfflineTranslationSchedulerTests: XCTestCase {
    private func lines() -> [BuiltinLyrics.LyricLine] {
        [BuiltinLyrics.LyricLine(time: 1, text: "天"), BuiltinLyrics.LyricLine(time: 2, text: "青")]
    }

    func testRunTranslatesEachLineAndReusesInMemoryCacheWithoutNewCalls() async {
        // 成功降级链：逐句 loading → offline；同文本复跑走内存缓存，不再调用翻译器；零播报。
        let translator = FakeTranslator()
        var updates: [(Int, LyricTranslations.State)] = []
        var announcements: [String] = []
        let scheduler = LyricOfflineTranslationScheduler(translator: translator, announce: { announcements.append($0) })

        await scheduler.run(lines: lines()) { updates.append(($0, $1)) }

        XCTAssertEqual(updates.map { $0.0 }, [0, 0, 1, 1])
        XCTAssertEqual(updates.map { $0.1 }, [.loading, .offline("译"), .loading, .offline("译")])
        XCTAssertEqual(translator.calls, ["天", "青"])
        XCTAssertTrue(announcements.isEmpty)

        await scheduler.run(lines: lines()) { updates.append(($0, $1)) }
        XCTAssertEqual(translator.calls, ["天", "青"]) // 会话内内存缓存命中，翻译器零新增调用
        XCTAssertEqual(updates.suffix(4).map { $0.1 }, [.loading, .offline("译"), .loading, .offline("译")])
    }

    func testRunAnnouncesOnceWhenTranslationFailsAndKeepsOriginal() async {
        let translator = FakeTranslator(outcome: .failure(Failure(message: "模型缺失")))
        var updates: [(Int, LyricTranslations.State)] = []
        var announcements: [String] = []
        let scheduler = LyricOfflineTranslationScheduler(translator: translator, announce: { announcements.append($0) })

        await scheduler.run(lines: lines()) { updates.append(($0, $1)) }

        XCTAssertEqual(updates.map { $0.0 }, [0, 0, 1, 1]) // 失败行保持原文
        XCTAssertEqual(updates.map { $0.1 }, [.loading, .original, .loading, .original])
        XCTAssertEqual(announcements, [LyricOfflineTranslationScheduler.unavailableAnnouncement]) // 批量只播报一次
    }

    func testBlankTranslationFallsBackToOriginal() async {
        let translator = FakeTranslator(outcome: .success("  "))
        var states: [LyricTranslations.State] = []
        var announcements: [String] = []
        let scheduler = LyricOfflineTranslationScheduler(translator: translator, announce: { announcements.append($0) })
        await scheduler.translateOnRequest(index: 0, text: "hello") { _, state in states.append(state) }
        XCTAssertEqual(states, [.loading, .original])
        XCTAssertEqual(announcements, [LyricOfflineTranslationScheduler.unavailableAnnouncement])
    }

    func testRunUnavailableAnnouncesAndSkipsTranslation() async {
        // 不可用降级（iOS<18 / 语言对不支持）：不发起任何翻译调用，行保持原文 + 播报。
        let translator = FakeTranslator(available: false)
        var updates: [(Int, LyricTranslations.State)] = []
        var announcements: [String] = []
        let scheduler = LyricOfflineTranslationScheduler(translator: translator, announce: { announcements.append($0) })

        await scheduler.run(lines: lines()) { updates.append(($0, $1)) }

        XCTAssertTrue(translator.calls.isEmpty)
        XCTAssertTrue(updates.isEmpty)
        XCTAssertEqual(announcements, [LyricOfflineTranslationScheduler.unavailableAnnouncement])
    }

    func testCancellationDuringTranslateRestoresOriginalWithoutAnnouncement() async {
        // 关页取消不是失败：回原文、不播报。
        let translator = FakeTranslator(outcome: .failure(CancellationError()))
        var updates: [(Int, LyricTranslations.State)] = []
        var announcements: [String] = []
        let scheduler = LyricOfflineTranslationScheduler(translator: translator, announce: { announcements.append($0) })

        await scheduler.run(lines: lines()) { updates.append(($0, $1)) }

        XCTAssertEqual(updates.map { $0.0 }, [0, 0, 1, 1])
        XCTAssertEqual(updates.map { $0.1 }, [.loading, .original, .loading, .original])
        XCTAssertTrue(announcements.isEmpty)
    }

    func testOnRequestTranslateAnnouncesEveryExplicitFailure() async {
        // 行「翻译」动作是用户显式请求：每次失败都播报。
        let translator = FakeTranslator(outcome: .failure(Failure(message: "失败")))
        var announcements: [String] = []
        var updates: [(Int, LyricTranslations.State)] = []
        let scheduler = LyricOfflineTranslationScheduler(translator: translator, announce: { announcements.append($0) })

        await scheduler.translateOnRequest(index: 0, text: "天") { updates.append(($0, $1)) }
        await scheduler.translateOnRequest(index: 0, text: "天") { updates.append(($0, $1)) }

        XCTAssertEqual(updates.map { $0.0 }, [0, 0, 0, 0])
        XCTAssertEqual(updates.map { $0.1 }, [.loading, .original, .loading, .original])
        XCTAssertEqual(announcements, Array(repeating: LyricOfflineTranslationScheduler.unavailableAnnouncement, count: 2))
    }

    func testOnRequestUnavailableAnnouncesWithoutCallingTranslator() async {
        let translator = FakeTranslator(available: false)
        var announcements: [String] = []
        var updates: [(Int, LyricTranslations.State)] = []
        let scheduler = LyricOfflineTranslationScheduler(translator: translator, announce: { announcements.append($0) })

        await scheduler.translateOnRequest(index: 0, text: "天") { updates.append(($0, $1)) }

        XCTAssertTrue(translator.calls.isEmpty)
        XCTAssertTrue(updates.isEmpty)
        XCTAssertEqual(announcements.count, 1)
    }
}

// MARK: - 行「翻译」动作决策（官方轨定位 / 离线触发 / 不可用播报）

final class LyricTranslationActionPolicyTests: XCTestCase {
    func testResolveMapsStatesToActions() {
        XCTAssertEqual(LyricTranslationActionPolicy.resolve(state: .official("官方"), translatorAvailable: true), .locate)
        XCTAssertEqual(LyricTranslationActionPolicy.resolve(state: .offline("离线"), translatorAvailable: true), .locate)
        XCTAssertEqual(LyricTranslationActionPolicy.resolve(state: .original, translatorAvailable: true), .translateOffline)
        XCTAssertEqual(LyricTranslationActionPolicy.resolve(state: .original, translatorAvailable: false), .unavailable)
        XCTAssertNil(LyricTranslationActionPolicy.resolve(state: .loading, translatorAvailable: true)) // 正在翻译无需动作
    }
}

// MARK: - 字级自带翻译 → 行级翻译轨

final class KaraokeTranslationTrackTests: XCTestCase {
    func testTranslationTrackExtractsTimedLinesAndSkipsEmpty() {
        let karaoke = KaraokeLyrics(lines: [
            KaraokeLine(start: 1, end: 2, text: "天青", words: [], translation: "sky"),
            KaraokeLine(start: 3, end: 4, text: "等烟", words: [], translation: "  "),
            KaraokeLine(start: 5, end: 6, text: "雨落", words: [], translation: nil),
        ])
        XCTAssertEqual(karaoke.translationTrack, [
            BuiltinLyrics.LyricLine(time: 1, text: "sky"),
        ])
        XCTAssertEqual(KaraokeLyrics(lines: []).translationTrack, [])
    }
}

// MARK: - krc 变体 `trans,` 块消费（译文并入归属 content 行；roma 仍跳过）

final class KaraokeKrcTransBlockTests: XCTestCase {
    func testParseKrcTransBlocksBecomeLineTranslations() throws {
        let krc = """
        content,2000,3400
        \t0,230,0,窗
        \t230,240,0,前明月光
        trans,2000,3400
        \t0,3400,0,moonlight,窗外
        content,6000,2000
        \t0,2000,0,疑
        roma,6000,2000
        \t0,2000,0,yi
        content,9000,1500
        \t0,1500,0,地上霜
        trans,9000,1500
        \t0,1500,0,frost
        """
        let lyrics = try XCTUnwrap(KaraokeLyrics.parse(krc: krc))
        XCTAssertEqual(lyrics.lines.count, 3)
        XCTAssertEqual(lyrics.lines[0].translation, "moonlight,窗外") // 译文含逗号不截断
        XCTAssertNil(lyrics.lines[1].translation) // roma 块不是翻译
        XCTAssertEqual(lyrics.lines[2].translation, "frost")
    }

    func testParseKrcWithoutTransKeepsTranslationsNil() throws {
        let krc = """
        content,2000,1000
        \t0,1000,0,字
        """
        let lyrics = try XCTUnwrap(KaraokeLyrics.parse(krc: krc))
        XCTAssertNil(lyrics.lines[0].translation)
    }
}

// MARK: - 酷狗解密产物 `[language:]` 标签消费（真实 krc 为括号时间轴格式，LDDC krc2mdata 同语义）

final class KaraokeKwlrcLanguageTagTests: XCTestCase {
    private func kwlrc(languageJSON: String?) -> String {
        var text = "[kwlrc:100]\n[offset:0]\n"
        if let languageJSON {
            text += "[language:\(Data(languageJSON.utf8).base64EncodedString())]\n"
        }
        text += "[0,1000]<0,500,0>合成<500,500,0>歌词\n[1000,1000]<0,500,0>测试<500,500,0>完成"
        return text
    }

    func testParseKwlrcLanguageTagTypeOneBecomesLineTranslations() throws {
        let json = #"{"content":[{"type":0,"lyricContent":[["he"],["cheng"]]},{"type":1,"lyricContent":[["合成歌词译文"],["测试完成译文"]]}]}"#
        let lyrics = try XCTUnwrap(KaraokeLyrics.parse(kwlrc: kwlrc(languageJSON: json)))
        XCTAssertEqual(lyrics.lines.count, 2)
        XCTAssertEqual(lyrics.lines[0].translation, "合成歌词译文") // type 1 = 逐行翻译
        XCTAssertEqual(lyrics.lines[1].translation, "测试完成译文")
        XCTAssertEqual(lyrics.lines[0].text, "合成歌词") // 字级数据不受影响
    }

    func testParseKwlrcShortTranslationListAndBlankRowsStayNil() throws {
        // lyricContent 短于行数：缺行保持 nil；空文本译文不算命中。
        let json = #"{"content":[{"type":1,"lyricContent":[["只有第一行"],["  "]]}]}"#
        let lyrics = try XCTUnwrap(KaraokeLyrics.parse(kwlrc: kwlrc(languageJSON: json)))
        XCTAssertEqual(lyrics.lines[0].translation, "只有第一行")
        XCTAssertNil(lyrics.lines[1].translation)
    }

    func testParseKwlrcWithoutLanguageTagKeepsTranslationsNil() throws {
        let lyrics = try XCTUnwrap(KaraokeLyrics.parse(kwlrc: kwlrc(languageJSON: nil)))
        XCTAssertNil(lyrics.lines[0].translation)
        XCTAssertNil(lyrics.lines[1].translation)
    }

    func testParseKwlrcRejectsMalformedLanguageTag() throws {
        let text = "[kwlrc:1]\n[language:不是base64!!]\n[0,1000]<0,1000,0>字"
        let lyrics = try XCTUnwrap(KaraokeLyrics.parse(kwlrc: text))
        XCTAssertNil(lyrics.lines[0].translation)
    }
}

// MARK: - 官方翻译轨取词（网易 tlyric / QQ trans / 酷狗 krc 翻译块）

final class BuiltinTranslationTrackTests: XCTestCase {
    func testTranslationTrackFetchesNetEaseTlyric() async throws {
        let lyrics = BuiltinLyrics { request in
            XCTAssertEqual(request.url?.host, "music.163.com")
            XCTAssertEqual(request.url?.path, "/api/song/lyric")
            XCTAssertEqual(param(request, "id"), "5264842")
            XCTAssertEqual(param(request, "tv"), "-1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://music.163.com/")
            return try reply(request, #"{"code":200,"tlyric":{"version":1,"lyric":"[00:01.00]月亮爬上来\n[00:02.500]照着窗台"}}"#)
        }
        let track = try await lyrics.translationTrack(for: song(.wy, "5264842"))
        XCTAssertEqual(track, [
            BuiltinLyrics.LyricLine(time: 1, text: "月亮爬上来"),
            BuiltinLyrics.LyricLine(time: 2.5, text: "照着窗台"),
        ])
    }

    func testTranslationTrackReportsMissWhenNetEaseHasNoTlyric() async {
        let absent = BuiltinLyrics { request in try reply(request, #"{"code":200,"lrc":{"lyric":"[00:01]原文"}}"#) }
        do { _ = try await absent.translationTrack(for: song(.wy, "186016")); XCTFail("无 tlyric 应报官方轨未命中") }
        catch { XCTAssertEqual(error as? BuiltinLyricsError, .noLyrics) }
    }

    func testTranslationTrackFetchesQQTransField() async throws {
        let lyrics = BuiltinLyrics { request in
            XCTAssertEqual(request.url?.host, "c.y.qq.com")
            XCTAssertEqual(request.url?.path, "/lyric/fcgi-bin/fcg_query_lyric_new.fcg")
            XCTAssertEqual(param(request, "songmid"), "0039MnYb0qxYhV")
            XCTAssertEqual(param(request, "nobase64"), "1")
            return try reply(request, #"{"code":0,"lyric":"[00:01]原文","trans":"[00:01]月亮爬上来"}"#)
        }
        let track = try await lyrics.translationTrack(for: song(.tx, "0039MnYb0qxYhV"))
        XCTAssertEqual(track, [BuiltinLyrics.LyricLine(time: 1, text: "月亮爬上来")])
    }

    func testTranslationTrackReportsMissWhenQQTransEmpty() async {
        let empty = BuiltinLyrics { request in try reply(request, #"{"code":0,"lyric":"[00:01]原文","trans":""}"#) }
        do { _ = try await empty.translationTrack(for: song(.tx, "0039MnYb0qxYhV")); XCTFail("空 trans 应报官方轨未命中") }
        catch { XCTAssertEqual(error as? BuiltinLyricsError, .noLyrics) }
    }

    func testTranslationTrackKugouDecryptsKrcWithLanguageTranslations() async throws {
        // download fmt=krc → 解密产物（kwlrc，[language:] 标签带逐行翻译）→ 译文轨。
        let hash = "30b7cfdf98882a0fe70bcf67954c148e"
        let encrypted = try lyricFixtureData("kugou-krc-translated-encrypted.bin")
        let lyrics = BuiltinLyrics { request in
            if request.url?.path == "/search" {
                return try reply(request, #"{"status":200,"candidates":[{"id":170667502,"accesskey":"fixture-access-key"}]}"#)
            }
            XCTAssertEqual(request.url?.path, "/download")
            XCTAssertEqual(param(request, "fmt"), "krc")
            let body = "{\"status\":200,\"error_code\":0,\"fmt\":\"krc\",\"contenttype\":0,\"content\":\"\(encrypted.base64EncodedString())\"}"
            return try reply(request, body)
        }
        let track = try await lyrics.translationTrack(for: song(.kg, hash, fields: ["hash": hash]))
        XCTAssertEqual(track, [
            BuiltinLyrics.LyricLine(time: 0, text: "合成歌词的译文"),
            BuiltinLyrics.LyricLine(time: 1, text: "测试完成的译文"),
        ])
    }

    func testTranslationTrackReportsMissWhenKugouHasNoTranslations() async throws {
        // 复用现有解密夹具（无 [language:] 标签）→ 解析成功但无译文 → 官方轨未命中。
        let hash = "30b7cfdf98882a0fe70bcf67954c148e"
        let encrypted = try lyricFixtureData("kugou-krc-encrypted.bin")
        let lyrics = BuiltinLyrics { request in
            if request.url?.path == "/search" {
                return try reply(request, #"{"status":200,"candidates":[{"id":170667502,"accesskey":"fixture-access-key"}]}"#)
            }
            let body = "{\"status\":200,\"error_code\":0,\"fmt\":\"krc\",\"contenttype\":0,\"content\":\"\(encrypted.base64EncodedString())\"}"
            return try reply(request, body)
        }
        do { _ = try await lyrics.translationTrack(for: song(.kg, hash, fields: ["hash": hash])); XCTFail("无译文应报未命中") }
        catch { XCTAssertEqual(error as? BuiltinLyricsError, .noLyrics) }
    }

    func testTranslationTrackSiteAndKindGuards() async {
        let lyrics = BuiltinLyrics { _ in XCTFail("不支持站点不应发请求"); throw Failure(message: "不应请求") }
        do { _ = try await lyrics.translationTrack(for: song(.kw, "1564837")); XCTFail("酷我无官方翻译轨") }
        catch { XCTAssertEqual(error as? BuiltinLyricsError, .noLyrics) }
        do { _ = try await lyrics.translationTrack(for: song(.mg, "6005691C9EAB")); XCTFail("咪咕无官方翻译轨") }
        catch { XCTAssertEqual(error as? BuiltinLyricsError, .noLyrics) }
        do { _ = try await lyrics.translationTrack(for: song(.am, "1")); XCTFail("Apple Music 无官方翻译轨") }
        catch { XCTAssertEqual(error as? BuiltinLyricsError, .noLyrics) }
        do { _ = try await lyrics.translationTrack(for: song(.wy, "local:abc")); XCTFail("本地曲目无官方翻译轨") }
        catch { XCTAssertEqual(error as? NativeCatalogError, .unsupported) }
        do { _ = try await lyrics.translationTrack(for: CatalogItem(site: .wy, kind: .album, key: "123", title: "")); XCTFail("仅歌曲有翻译轨") }
        catch { XCTAssertEqual(error as? NativeCatalogError, .unsupported) }
    }
}
