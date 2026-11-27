import Foundation

public enum PlaybackState: String, Codable, Equatable, Sendable {
    case stopped
    case paused
    case playing
    case buffering
    case failed

    public var accessibilityState: String {
        switch self {
        case .stopped: return "已停止"
        case .paused: return "已暂停"
        case .playing: return "播放中"
        case .buffering: return "正在缓冲"
        case .failed: return "播放失败"
        }
    }
}

/// 播放页品质徽标状态映射（T4，跨平台纯函数，Linux 可测）：
/// 本地/下载文件显示真实格式（嗅探后缀，本地播放不走解析，优先判定，不参与档名映射）；
/// 解析中显示目标档位（播放音质设置）；在线解析完成显示实际档位（musicUrl 回包 type）；
/// 档位统一经 MusicQuality.displayName 映射为用户可读名（T5 FR-020：
/// 母带/全景声+/全景声/Hi-Res/无损/24bit，VoiceOver 同名朗读）；
/// 载入失败（resolvedQuality 为 nil 且无本地文件）或无曲目时不显示（返回 nil）。
public enum PlaybackQualityBadge {
    public static func label(isResolving: Bool, targetQuality: String?, localFormat: String?, resolvedQuality: String?) -> String? {
        if let localFormat { return localFormat }
        if isResolving { return targetQuality.map(MusicQuality.displayName) }
        return resolvedQuality.map(MusicQuality.displayName)
    }
}
