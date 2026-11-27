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
}
