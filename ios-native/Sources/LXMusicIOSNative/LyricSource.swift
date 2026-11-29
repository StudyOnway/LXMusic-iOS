import Foundation

/// 歌词四级优先链全部未命中时的最终错误（T5）。
/// 报错文案沿用既有播放页语义：本地文件「该文件没有内嵌歌词」；在线曲目
/// 同时给出内置站点与音源脚本两个失败原因。
enum LyricSourceError: LocalizedError, Equatable {
    case noEmbeddedLyrics
    case unavailable(builtin: String, script: String)

    var errorDescription: String? {
        switch self {
        case .noEmbeddedLyrics: "该文件没有内嵌歌词。"
        case .unavailable(let builtin, let script): "站点：\(builtin)\n音源：\(script)"
        }
    }
}

/// 歌词来源优先级决策（T5，Foundation-only 纯逻辑，Linux 可单测；播放页接线见
/// MusicSession.lyrics）。优先级：持久化 .lrc（MusicLibraryStore.lyricLocation，
/// 下载过的歌离线命中）→ 本地文件内嵌歌词 → 音源脚本 → 在线 BuiltinLyrics（T11，FR-016/FR-017）。
enum LyricSource {
    /// 网络段取词（惰性：本地来源命中即不发起请求；调用方需传 Sendable 闭包，
    /// 见 MusicSession.lyrics 对 @MainActor 取词链的封装）。
    typealias Fetch = @Sendable () async throws -> String

    /// 本地两级为调用方已就地取好的结果（空串=未命中：无记录/文件缺失/读盘失败/
    /// 空文件/无本地文件/无内嵌元数据），非空白即命中返回；`localOnly`（本地导入
    /// 文件）在内嵌未命中时抛 `noEmbeddedLyrics` 短路，不发起网络取词。网络段先问
    /// 音源——非空文本即采用、不请求内置站点；多音源尝试范围由 MusicScriptStore.lyric
    /// 按「自动换源」决定，未声明/失败/超时/空白回包均抛错。音源失败后检查取消，再
    /// 回退内置站点，两者皆失败抛 `unavailable`（携带两侧失败描述）。
    static func resolve(
        localOnly: Bool,
        persisted: String,
        embedded: String,
        builtin: Fetch,
        script: Fetch
    ) async throws -> String {
        for text in [persisted, embedded]
        where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        guard !localOnly else { throw LyricSourceError.noEmbeddedLyrics }
        do { return try await script() }
        catch {
            try Task.checkCancellation()
            let scriptDescription = error.localizedDescription
            do { return try await builtin() }
            catch { throw LyricSourceError.unavailable(builtin: error.localizedDescription, script: scriptDescription) }
        }
    }

    // MARK: 歌词手动校准（T22 纯逻辑，Linux 可单测；装配接线见 MusicSession.lyricLines）

    /// 手动校准的步进上限（秒）：±0.5s 步进、±10s 封顶。
    static let lyricOffsetLimits: ClosedRange<Double> = -10.0...10.0

    /// 把手动校准值 clamp 到 ±10 秒（UI 每次步进 ±0.5s 后调用）；非有限值（NaN/∞）
    /// 归 0，避免非有限值进入时间计算。
    static func clampedLyricOffset(_ value: Double) -> Double {
        value.isFinite ? min(max(value, lyricOffsetLimits.lowerBound), lyricOffsetLimits.upperBound) : 0
    }

    /// 对装配好的歌词行应用全局校准：**有效时间 = 原时间 − offset，正 = 歌词提前**
    /// （与 LRC offset 标签/T17 同向）；静态行（time == nil）不动，行数与顺序保持；
    /// offset 为 0 时原样返回（默认无校准 = 与旧版行为完全一致）。
    static func applying(offset: Double, to lines: [BuiltinLyrics.LyricLine]) -> [BuiltinLyrics.LyricLine] {
        guard offset != 0 else { return lines }
        return lines.map { line in
            guard let time = line.time else { return line }
            return BuiltinLyrics.LyricLine(time: time - offset, text: line.text)
        }
    }
}
