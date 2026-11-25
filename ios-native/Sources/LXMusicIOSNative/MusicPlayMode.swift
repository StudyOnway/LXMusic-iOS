import Foundation

enum MusicPlayMode: String, CaseIterable {
    case list, listLoop, singleLoop, random, none
    var title: String {
        switch self {
        case .list: "顺序播放"
        case .listLoop: "列表循环"
        case .singleLoop: "单曲循环"
        case .random: "随机播放"
        case .none: "播完停止"
        }
    }

    func nextIndex(from index: Int, count: Int, direction: Int = 1, finished: Bool = false) -> Int? {
        guard count > 0, (0..<count).contains(index), direction == -1 || direction == 1 else { return nil }
        if finished {
            if self == .none { return nil }
            if self == .singleLoop { return index }
        }
        if self == .random {
            guard count > 1 else { return finished ? index : nil }
            let selected = Int.random(in: 0..<(count - 1))
            return selected >= index ? selected + 1 : selected
        }
        let next = index + direction
        if (0..<count).contains(next) { return next }
        return self == .listLoop ? (next + count) % count : nil
    }

    /// 待播清单「重复播放」药丸（T4）步进：顺序→列表循环→单曲循环→顺序；
    /// 随机/播完停止不在重复循环内，点按进入列表循环（视为从「关」起步）。
    func repeatCycleNext() -> MusicPlayMode {
        switch self {
        case .list: .listLoop
        case .listLoop: .singleLoop
        case .singleLoop: .list
        case .random, .none: .listLoop
        }
    }

    /// 待播清单「随机播放」药丸关闭（T4）时恢复记忆的非随机模式；
    /// 记忆缺失/损坏（含被写成 random）回退顺序播放，绝不回环出随机。
    static func restoredNonRandom(from remembered: String?) -> MusicPlayMode {
        let mode = MusicPlayMode(rawValue: remembered ?? "") ?? .list
        return mode == .random ? .list : mode
    }
}
