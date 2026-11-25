import Foundation
import XCTest
@testable import LXMusicIOSNative

/// T5 歌词来源优先级决策（Foundation-only 纯逻辑）：
/// 持久化 .lrc → 本地文件内嵌 → 在线内置站点 → 音源脚本。
private struct Failure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private enum Outcome: Equatable {
    case text(String)
    case noEmbeddedLyrics
    case unavailable(builtin: String, script: String)
    case cancelled
    case failed(String)
}

private func resolve(
    localOnly: Bool = false,
    persisted: String = "",
    embedded: String = "",
    builtin: @escaping LyricSource.Fetch = { throw Failure(message: "站点无词") },
    script: @escaping LyricSource.Fetch = { throw Failure(message: "脚本无词") }
) async -> Outcome {
    do {
        return .text(try await LyricSource.resolve(
            localOnly: localOnly, persisted: persisted, embedded: embedded, builtin: builtin, script: script))
    } catch {
        switch error as? LyricSourceError {
        case .noEmbeddedLyrics: return .noEmbeddedLyrics
        case .unavailable(let builtin, let script): return .unavailable(builtin: builtin, script: script)
        case nil: return error is CancellationError ? .cancelled : .failed(String(describing: error))
        }
    }
}

final class LyricSourceTests: XCTestCase {
    // MARK: 优先级顺序

    func testPersistedLyricsWinOverAllOtherSources() async {
        let outcome = await resolve(
            persisted: "持久化词",
            embedded: "内嵌词",
            builtin: { throw Failure(message: "在线不应被请求") },
            script: { throw Failure(message: "脚本不应被请求") })
        XCTAssertEqual(outcome, .text("持久化词"))
    }

    func testBlankPersistedTextCountsAsMissAndEmbeddedWins() async {
        let outcome = await resolve(
            persisted: "  \n\t ",
            embedded: "内嵌词",
            builtin: { throw Failure(message: "在线不应被请求") },
            script: { throw Failure(message: "脚本不应被请求") })
        XCTAssertEqual(outcome, .text("内嵌词"))
    }

    // MARK: 本地文件不联网取词

    func testLocalFileWithoutLyricsStaysOffline() async {
        let outcome = await resolve(
            localOnly: true,
            builtin: { throw Failure(message: "本地文件不应联网取词") },
            script: { throw Failure(message: "本地文件不应请求脚本") })
        XCTAssertEqual(outcome, .noEmbeddedLyrics)
    }

    // MARK: 网络段回退与报错

    func testBuiltinLyricsWinOverScriptWhenBothSucceed() async {
        let outcome = await resolve(
            builtin: { "在线词" },
            script: { throw Failure(message: "脚本不应被请求") })
        XCTAssertEqual(outcome, .text("在线词"))
    }

    func testScriptFallbackAfterBuiltinFailure() async {
        let outcome = await resolve(
            builtin: { throw Failure(message: "站点炸了") },
            script: { "脚本词" })
        XCTAssertEqual(outcome, .text("脚本词"))
    }

    func testBothNetworkSourcesFailReportCombinedError() async {
        let outcome = await resolve(
            builtin: { throw Failure(message: "站点 A") },
            script: { throw Failure(message: "脚本 B") })
        XCTAssertEqual(outcome, .unavailable(builtin: "站点 A", script: "脚本 B"))
        XCTAssertEqual(
            LyricSourceError.unavailable(builtin: "站点 A", script: "脚本 B").errorDescription,
            "站点：站点 A\n音源：脚本 B")
    }

    // MARK: 手动校准（T22）：applying(offset:to:) 全局偏移应用与 clampedLyricOffset 封顶

    func testApplyingPositiveOffsetAdvancesTimedLinesAndLeavesStaticLines() {
        let lines = [
            BuiltinLyrics.LyricLine(time: 10, text: "一"),
            BuiltinLyrics.LyricLine(time: nil, text: "静态行"),
            BuiltinLyrics.LyricLine(time: 20.5, text: "二"),
        ]
        let adjusted = LyricSource.applying(offset: 0.5, to: lines)
        // 有效时间 = 原时间 − offset，正 = 提前（与 LRC offset 标签/T17 同向）。
        XCTAssertEqual(adjusted[0].time, 9.5)
        XCTAssertEqual(adjusted[0].text, "一")
        // 静态行（time == nil）不动。
        XCTAssertNil(adjusted[1].time)
        XCTAssertEqual(adjusted[1].text, "静态行")
        XCTAssertEqual(adjusted[2].time, 20.0)
        // 行数与顺序保持。
        XCTAssertEqual(adjusted.count, lines.count)
    }

    func testApplyingNegativeOffsetDelaysLineTimes() {
        let lines = [BuiltinLyrics.LyricLine(time: 10, text: "一")]
        XCTAssertEqual(LyricSource.applying(offset: -2.5, to: lines).first?.time, 12.5)
    }

    func testApplyingZeroOffsetReturnsLinesUnchanged() {
        let lines = [
            BuiltinLyrics.LyricLine(time: 1.25, text: "一"),
            BuiltinLyrics.LyricLine(time: nil, text: "静态行"),
        ]
        XCTAssertEqual(LyricSource.applying(offset: 0, to: lines), lines)
    }

    func testClampedLyricOffsetCapsAtPlusMinusTenSeconds() {
        XCTAssertEqual(LyricSource.clampedLyricOffset(10.5), 10)
        XCTAssertEqual(LyricSource.clampedLyricOffset(-99), -10)
        XCTAssertEqual(LyricSource.clampedLyricOffset(3.5), 3.5)
        XCTAssertEqual(LyricSource.clampedLyricOffset(10), 10)
        XCTAssertEqual(LyricSource.clampedLyricOffset(-10), -10)
        XCTAssertEqual(LyricSource.clampedLyricOffset(-0.5), -0.5)
    }

    func testClampedLyricOffsetMapsNonFiniteToZero() {
        XCTAssertEqual(LyricSource.clampedLyricOffset(.nan), 0)
        XCTAssertEqual(LyricSource.clampedLyricOffset(.infinity), 0)
        XCTAssertEqual(LyricSource.clampedLyricOffset(-.infinity), 0)
    }

    // MARK: 取消语义（内置站点失败后、脚本回退前检查取消）

    func testCancellationSkipsScriptFallback() async {
        await withTaskGroup(of: Outcome.self) { group in
            group.addTask {
                await resolve(
                    builtin: {
                        // 等到取消信号再失败：保证 resolve 在脚本回退前必然观察到取消。
                        while !Task.isCancelled { await Task.yield() }
                        throw Failure(message: "站点炸了")
                    },
                    script: { "脚本词" })
            }
            group.cancelAll()
            var outcomes: [Outcome] = []
            for await outcome in group { outcomes.append(outcome) }
            XCTAssertEqual(outcomes, [.cancelled])
        }
    }
}
