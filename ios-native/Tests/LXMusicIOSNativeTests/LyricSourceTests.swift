import Foundation
import XCTest
@testable import LXMusicIOSNative

/// T5 歌词来源优先级决策（Foundation-only 纯逻辑）：
/// 持久化 .lrc → 本地文件内嵌 → 音源脚本 → 在线内置站点（T11，FR-016/FR-017）。
private struct Failure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// 线程安全的取词调用记录（Fetch 闭包是 @Sendable，不能捕获可变变量）。
private final class Requests: @unchecked Sendable {
    private let lock = NSLock()
    private var names = [String]()

    func record(_ name: String) {
        lock.lock(); defer { lock.unlock() }
        names.append(name)
    }

    var all: [String] {
        lock.lock(); defer { lock.unlock() }
        return names
    }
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
    // MARK: 优先级顺序（AC-026：本地命中优先，不请求音源与内置站点）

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

    // MARK: 网络段（AC-023/AC-024，BR-006）：音源脚本 → 内置站点，皆失败报合并错误

    /// AC-023：音源与内置都命中时取音源（即使不如内置丰富，BR-006），且不请求内置站点。
    func testScriptLyricsWinOverBuiltinWhenBothSucceed() async {
        let requests = Requests()
        let outcome = await resolve(
            builtin: { requests.record("内置"); return "[00:01]在线词\n[00:02]更完整的内置歌词" },
            script: { requests.record("音源"); return "[00:01]脚本词" })
        XCTAssertEqual(outcome, .text("[00:01]脚本词"))
        XCTAssertEqual(requests.all, ["音源"])
    }

    /// AC-024：音源未命中（未声明／失败／超时／空白回包，经 scripts.lyric 抛错）→ 回退内置站点。
    func testBuiltinFallbackAfterScriptFailure() async {
        let requests = Requests()
        let outcome = await resolve(
            builtin: { requests.record("内置"); return "在线词" },
            script: { requests.record("音源"); throw Failure(message: "音源无词") })
        XCTAssertEqual(outcome, .text("在线词"))
        XCTAssertEqual(requests.all, ["音源", "内置"])
    }

    /// AC-024：两者皆失败沿用现有歌词错误，保留「站点／音源」两侧原因。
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

    // MARK: 取消语义（音源失败后、内置回退前检查取消）

    func testCancellationSkipsBuiltinFallback() async {
        await withTaskGroup(of: Outcome.self) { group in
            group.addTask {
                await resolve(
                    builtin: { "在线词" },
                    script: {
                        // 等到取消信号再失败：保证 resolve 在内置回退前必然观察到取消。
                        while !Task.isCancelled { await Task.yield() }
                        throw Failure(message: "音源无词")
                    })
            }
            group.cancelAll()
            var outcomes: [Outcome] = []
            for await outcome in group { outcomes.append(outcome) }
            XCTAssertEqual(outcomes, [.cancelled])
        }
    }
}
