import Foundation

public enum PlaybackState: String, Codable, Equatable, Sendable {
    case stopped
    case paused
    case playing
    case buffering
    case failed
}

public struct TrackPresentation: Codable, Equatable, Identifiable, Sendable {
    public let remoteID: String
    public let title: String
    public let artist: String
    public let album: String?
    public let artworkURL: URL?
    public let duration: Double?
    public let sourceID: String?
    public let quality: String?

    public var id: String {
        remoteID
    }

    public init(
        remoteID: String? = nil,
        title: String,
        artist: String,
        album: String? = nil,
        artworkURL: URL? = nil,
        duration: Double? = nil,
        sourceID: String? = nil,
        quality: String? = nil
    ) {
        self.remoteID = remoteID ?? "\(title)|\(artist)|\(album ?? "")"
        self.title = title
        self.artist = artist
        self.album = album
        self.artworkURL = artworkURL
        self.duration = duration
        self.sourceID = sourceID
        self.quality = quality
    }
}

public struct PlaybackSnapshot: Codable, Equatable, Sendable {
    public var track: TrackPresentation?
    public var state: PlaybackState
    public var position: Double
    public var duration: Double
    public var volume: Double
    public var rate: Double

    public init(
        track: TrackPresentation? = nil,
        state: PlaybackState = .stopped,
        position: Double = 0,
        duration: Double = 0,
        volume: Double = 1,
        rate: Double = 1
    ) {
        self.track = track
        self.state = state
        self.position = max(0, position)
        self.duration = max(0, duration)
        self.volume = min(max(volume, 0), 1)
        self.rate = min(max(rate, 0.5), 3)
    }

    public var accessibilityState: String {
        switch state {
        case .stopped:
            return "已停止"
        case .paused:
            return "已暂停"
        case .playing:
            return "播放中"
        case .buffering:
            return "正在缓冲"
        case .failed:
            return "播放失败"
        }
    }

    public var accessibilitySummary: String {
        guard let track else { return accessibilityState }
        let albumText = track.album.map { "，专辑：\($0)" } ?? ""
        return "\(track.title)，\(track.artist)\(albumText)，\(accessibilityState)"
    }

    public func accessibilityState(language: NativeLanguage) -> String {
        let strings = NativeStrings(language: language)
        switch state {
        case .stopped: return strings[.stateStopped]
        case .paused: return strings[.statePaused]
        case .playing: return strings[.statePlaying]
        case .buffering: return strings[.stateBuffering]
        case .failed: return strings[.stateFailed]
        }
    }

    public func accessibilitySummary(language: NativeLanguage) -> String {
        guard let track else { return accessibilityState(language: language) }
        let strings = NativeStrings(language: language)
        let separator = language == .english ? ", " : "，"
        let listSeparator = language == .english ? ": " : "："
        let albumText = track.album.map { "\(separator)\(strings[.album])\(listSeparator)\($0)" } ?? ""
        return "\(track.title)\(separator)\(track.artist)\(albumText)\(separator)\(accessibilityState(language: language))"
    }

    public var progressValue: Double {
        guard duration > 0 else { return 0 }
        return min(max(position / duration, 0), 1)
    }
}

public enum PlaybackIntent: Equatable, Sendable {
    case play
    case pause
    case stop
    case previous
    case next
    case seek(Double)
    case setVolume(Double)
    case setRate(Double)
    case setRepeatMode(RepeatMode)
}

/// 倍速应用语义（跨平台纯函数，Linux 可测）：引擎是 rate 的唯一所有者，
/// 「setRate 必达引擎且任何播放状态生效」的决策源头（T2）。
public enum PlaybackRatePolicy {
    /// 引擎可接受的倍速：clamp 到 0.5…3.0，非有限值回退 1.0
    /// （与 MusicPreferences.normalizedPlaybackRate 持久化语义一致）。
    public static func clamped(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0.5), 3.0) : 1.0
    }

    /// setRate 时是否应把新倍速直接写入 AVPlayer。入参为
    /// AVPlayer.TimeControlStatus 的原始值（NS_ENUM 固定序：paused=0、
    /// waitingToPlayAtSpecifiedRate=1、playing=2）。
    /// 播放/缓冲两态写入均被 AVPlayer 尊重（缓冲结束按新倍速起播）；暂停态
    /// 写非零 rate 会隐式恢复播放（违背暂停语义），只存值、待 play/resume 补设。
    public static func writesToPlayer(avTimeControlStatusRaw: Int) -> Bool {
        avTimeControlStatusRaw != 0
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

public enum RepeatMode: String, Codable, CaseIterable, Equatable, Sendable {
    case off
    case one
    case all
    case shuffle
}
