import Foundation

/// FR-002／FR-005／AC-003／AC-007：首页每标签内部的站点层收口——每标签的选中站点 +
/// 每（标签，站点）的 shown 集。「仅显示中的站点加载、已显示过的站点切回不再加载、
/// 排行与歌单可停在不同站互不影响」由本类型收口——纯 Foundation，主机测试以计数闭包
/// 证明（AC-003／AC-007）；视图只消费其结论：站点首次显示后才挂载其滚动容器，之后
/// 容器常驻层级（切走隐藏、切回不重建、不重新发起加载）。标签维度的键天然分离，
/// 排行与歌单的选中互不覆盖；持久化读写经 `MusicHomeSelection` 在视图侧完成。
struct MusicHomeSites: Sendable {
    private var selected: [MusicHomeTab: MusicSite] = [:]
    private var shown: [MusicHomeTab: Set<MusicSite>] = [:]

    /// 标签当前选中的站点；未选中过时为酷我（与 `MusicHomeSelection` 首次回落一致）。
    func selectedSite(for tab: MusicHomeTab) -> MusicSite {
        selected[tab] ?? .kw
    }

    /// 站点容器是否应处于挂载状态：显示过一次后恒为 true——切走只隐藏，切回不重建。
    func hasShown(_ site: MusicSite, for tab: MusicHomeTab) -> Bool {
        shown[tab]?.contains(site) ?? false
    }

    /// 选中并进入显示站点：更新该标签的选中、记录 shown；首次显示返回 true（容器据此
    /// 首次挂载、发起唯一一次加载），切回已显示过的站点返回 false——不产生新加载。
    /// 视图侧只记录状态、可以丢弃返回值。
    @discardableResult
    mutating func select(_ site: MusicSite, for tab: MusicHomeTab) -> Bool {
        selected[tab] = site
        return shown[tab, default: []].insert(site).inserted
    }
}
