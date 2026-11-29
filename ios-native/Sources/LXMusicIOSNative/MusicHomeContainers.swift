import Foundation

/// FR-001／AC-002：首页「排行／歌单」每标签一个独立滚动容器的加载规则。
/// 「仅显示中的容器加载、已显示过的容器切回不再加载」收口在本类型——纯 Foundation，
/// 由主机测试以计数闭包证明（AC-002）；视图只消费其结论：容器首次显示后才挂载内容，
/// 之后内容常驻层级（切走隐藏、切回不重建、不重新发起加载）。
struct MusicHomeContainers: Sendable {
    private var shown: Set<MusicHomeTab> = []

    /// 容器内容是否应处于挂载状态：显示过一次后恒为 true——切走只隐藏，切回不重建。
    func hasShown(_ tab: MusicHomeTab) -> Bool {
        shown.contains(tab)
    }

    /// 标记容器进入显示；首次显示返回 true（容器据此首次挂载内容、发起唯一一次加载），
    /// 再次进入显示返回 false——切回不产生新加载。视图侧只记录状态、可以丢弃返回值。
    @discardableResult
    mutating func markShown(_ tab: MusicHomeTab) -> Bool {
        shown.insert(tab).inserted
    }
}
