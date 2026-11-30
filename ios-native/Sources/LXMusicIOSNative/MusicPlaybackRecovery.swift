import Foundation

/// 每次用户播放请求最多重取一次直链、换站一次；换站后的失败不能重新获得预算。
struct MusicPlaybackRecovery {
    enum Action { case reload, switchSource }
    private var reloaded = false
    private var switched = false

    mutating func next(isLocal: Bool, isShared: Bool, allowSwitch: Bool) -> Action? {
        guard !isLocal, !isShared, !switched else { return nil }
        if !reloaded { reloaded = true; return .reload }
        guard allowSwitch else { return nil }
        switched = true
        return .switchSource
    }

    mutating func didSwitchSource() { switched = true }

    /// 失败恢复落点（am-streaming T5，FR-007/BR-006）：预算机发放自动恢复动作
    /// （重取/换源）即从头播放——断点清空，落点经 landPlayback 按 0 起；恢复穷尽
    /// （action 为 nil，含本地/分享项不进预算机——BR-004）保留断点，供报错后手动
    /// 重试续播。跨启动续播断点由调用方 saveResume 另行存档，不受此清空影响。
    static func landingResume(breakpoint: Double, action: Action?) -> Double? {
        action == nil ? breakpoint : nil
    }
}
