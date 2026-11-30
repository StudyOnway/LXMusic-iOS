import Foundation

// MARK: - 翻译轨可测纯逻辑（T9/FR-304/FR-305/BR-302，Foundation-only，Linux 可测；
//        单测见 LyricTranslationTests。系统翻译框架实现见 SystemLyricTranslator.swift，
//        只能出现在 canImport(Translation) 门控文件里——Linux 测试编译不到该框架。）

/// 系统离线翻译器抽象（协议注入）：纯逻辑与视图不触碰 Translation 框架类型；iOS 18
/// 实现经 `LyricTranslatorFactory.live` 装配，测试用内存 fake。目标语言固定简体中文。
protocol LyricTranslator: Sendable {
    /// 离线翻译是否可用（不可用 = 不调度，行保持原文 + 播报）。
    func isAvailable() async -> Bool
    /// 逐句翻译；失败（模型缺失/语言对不支持/取消）抛错，由调度器降级。
    func translate(_ text: String) async throws -> String
}

/// 官方翻译轨时间匹配（FR-304 纯函数）：官方轨条目按时刻就近对齐到歌词行。
enum LyricTranslationMatcher {
    /// 时间对齐容差（秒）：与 KaraokeTimeline.alignmentTolerance 同量级——官方轨与歌词
    /// 常跨通道取得（歌词来自脚本/本地缓存，翻译为直连轨），秒级漂移内就近、超出不硬凑
    /// （宁可该行仅原文）。
    static let tolerance = 0.75

    /// 官方翻译轨 → 逐行译文：每行取时刻差 ≤ 容差中最近者，并列取轨内更早条目；
    /// 超出容差、静态原文行（无时刻）与空轨一律 nil（未匹配行仅原文）。纯函数。
    static func matched(_ track: [BuiltinLyrics.LyricLine], for lines: [BuiltinLyrics.LyricLine]) -> [String?] {
        let timed = track.compactMap { entry -> (time: Double, text: String)? in
            guard let time = entry.time, time.isFinite else { return nil }
            let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return (time, text)
        }
        return lines.map { line in
            guard let time = line.time, time.isFinite else { return nil }
            var best: (time: Double, text: String)?
            for candidate in timed {
                let distance = abs(candidate.time - time)
                guard distance <= tolerance else { continue }
                if best == nil || distance < abs(best!.time - time) { best = candidate }
            }
            return best?.text
        }
    }
}

/// 官方轨装配（纯逻辑）：逐行直连轨（网易 tlyric / QQ trans）为基础按时间容差匹配；
/// 字级自带翻译（lxlyric translatedLyric / 酷狗 krc 翻译块）经 KaraokeTimeline 既有行
/// 匹配（文本一致优先）对齐可见行并覆盖——与播放中展示的字级文本同源，跨格式时刻漂移
/// 免疫（FR-304：字级歌的翻译对齐到对应字级行）。
enum LyricOfficialTranslation {
    static func resolve(
        lines: [BuiltinLyrics.LyricLine],
        karaoke: KaraokeLyrics?,
        directTrack: [BuiltinLyrics.LyricLine]
    ) -> [String?] {
        var result = LyricTranslationMatcher.matched(directTrack, for: lines)
        guard let karaoke else { return result }
        let timeline = KaraokeTimeline(karaoke.lines)
        for (index, line) in lines.enumerated() {
            guard let karaokeLine = timeline.line(matching: line.text, at: line.time),
                  let translation = karaokeLine.translation?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !translation.isEmpty else { continue }
            if index < result.count { result[index] = translation }
        }
        return result
    }
}

// MARK: - 逐行译文状态（原文+译文交替展示的输入；BR-302 仅内存，不回写歌词缓存/持久化）

struct LyricTranslations: Equatable, Sendable {
    enum State: Equatable, Sendable {
        /// 官方翻译轨命中。
        case official(String)
        /// 系统离线翻译完成（会话内内存缓存，不跨会话持久）。
        case offline(String)
        /// 离线翻译进行中（行保持原文，无译文行）。
        case loading
        /// 未命中/不可用/失败/尚未翻译（行保持原文）。
        case original

        /// 译文行文本（nil = 该行不渲染译文行，行保持原文）。
        var text: String? {
            switch self {
            case .official(let text), .offline(let text): text
            case .loading, .original: nil
            }
        }
    }

    private(set) var states: [State]

    /// 全部行未翻译。
    init(originals: Int) {
        states = Array(repeating: .original, count: max(0, originals))
    }

    /// 官方轨匹配结果初始化（nil = 该行仅原文）。
    init(matched: [String?]) {
        states = matched.map { $0.map(State.official) ?? .original }
    }

    /// 是否存在任何官方轨译文（决定是否调度离线兜底：仅官方轨全空时）。
    var hasOfficial: Bool {
        states.contains {
            if case .official = $0 { return true }
            return false
        }
    }

    /// 行状态（越界回 .original：行集切换瞬间的渲染安全兜底）。
    subscript(index: Int) -> State {
        states.indices.contains(index) ? states[index] : .original
    }

    /// 调度器回填（越界忽略：行集已切换）。
    mutating func set(_ index: Int, _ state: State) {
        guard states.indices.contains(index) else { return }
        states[index] = state
    }
}

// MARK: - 离线翻译调度（FR-305：官方轨全空 + iOS 18+ 可用才调度；失败/不可用降级）

/// 官方轨全未命中时的逐句离线翻译调度（协议注入，@MainActor 状态推进可单测）：
/// 可用性先探（不可用 → 播报一次、行保持原文）；逐句 loading → offline；失败回原文并
/// 播报一次（批量去重，无错误弹窗）；取消静默退出。译文仅进本内存缓存（会话内，
/// BR-302 不写回歌词缓存/持久化）。
@MainActor
final class LyricOfflineTranslationScheduler {
    /// 失败/不可用播报文案（复用 LyricLineCopier.announcement 的注入播报模式，无错误弹窗）。
    static let unavailableAnnouncement = "暂时无法翻译"

    private let translator: any LyricTranslator
    private let announce: (String) -> Void
    /// 会话内内存缓存（原文 → 译文）；同首歌重复装配/复跑零重复翻译调用。
    private var memory: [String: String] = [:]
    private var failureAnnounced = false

    init(translator: any LyricTranslator, announce: @escaping (String) -> Void) {
        self.translator = translator
        self.announce = announce
    }

    /// 批量逐句调度（官方轨全空时由歌词页装配调用；task 取消即静默退出）。
    func run(lines: [BuiltinLyrics.LyricLine], update: @escaping @MainActor (Int, LyricTranslations.State) -> Void) async {
        failureAnnounced = false
        guard await translator.isAvailable() else {
            announceOnce()
            return
        }
        for (index, line) in lines.enumerated() {
            if Task.isCancelled { return }
            await translate(index: index, text: line.text, update: update)
        }
    }

    /// 行「翻译」动作（用户显式请求）：每次失败/不可用都播报。
    func translateOnRequest(index: Int, text: String, update: @escaping @MainActor (Int, LyricTranslations.State) -> Void) async {
        failureAnnounced = false
        guard await translator.isAvailable() else {
            announceOnce()
            return
        }
        await translate(index: index, text: text, update: update)
    }

    private func translate(index: Int, text: String, update: @MainActor (Int, LyricTranslations.State) -> Void) async {
        update(index, .loading)
        if let hit = memory[text] {
            update(index, .offline(hit))
            return
        }
        do {
            let translated = try await translator.translate(text)
            try Task.checkCancellation()
            guard !translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                update(index, .original)
                announceOnce()
                return
            }
            memory[text] = translated
            update(index, .offline(translated))
        } catch is CancellationError {
            update(index, .original) // 关页取消不是失败：回原文、不播报
        } catch {
            update(index, .original)
            announceOnce()
        }
    }

    private func announceOnce() {
        guard !failureAnnounced else { return }
        failureAnnounced = true
        announce(Self.unavailableAnnouncement)
    }
}
