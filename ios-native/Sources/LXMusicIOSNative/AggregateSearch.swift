import Foundation

/// 聚合站（第六站）检索编排（FR-022/AC-022）：跨五站并行检索、按站点分区展示。
/// - 每分区持有独立 CatalogPager——分页/去重/失败语义与单站搜索同一套实现；
/// - loadAll/load 用 TaskGroup 并行发起，单分区失败只落本分区 pager.failure；
/// - 分区重试 = 对该分区再次 load（CatalogPager 失败页重试语义与单站一致）。
/// Foundation-only：Linux 离线单测直接覆盖分区模型与失败隔离；UIKit 视图
/// （MusicDiscoveryScreens.swift）消费本模型，不做第二套状态。
@MainActor final class AggregateSearchModel {
    /// 聚合分区固定检索类别（AC-023 歌曲动作集；聚合站无榜单/歌单分类入口，AC-024）。
    nonisolated static let searchKind: CatalogKind = .song

    struct Partition: Identifiable {
        let site: MusicSite
        let pager: CatalogPager
        var id: MusicSite { site }
    }

    /// 分区固定顺序 = MusicSite.allCases（酷我/酷狗/QQ/网易/咪咕，FR-022 五站）。
    let partitions: [Partition]
    private(set) var queryKey = ""

    init(sites: [MusicSite] = MusicSite.allCases) {
        partitions = sites.map { Partition(site: $0, pager: CatalogPager()) }
    }

    func partition(_ site: MusicSite) -> Partition? { partitions.first { $0.site == site } }

    /// 新查询：整组分区重置（分区键带站点；延迟到达的旧页由 CatalogPager 世代守卫拒收）。
    func reset(for queryKey: String) {
        self.queryKey = queryKey
        for partition in partitions {
            partition.pager.reset(for: "\(queryKey):\(partition.site.rawValue)")
        }
    }

    /// 待首载分区：无内容、无失败且未在载入（页面重现不重复加载已就绪分区）。
    func pendingSites() -> [MusicSite] {
        partitions.filter {
            $0.pager.items.isEmpty && $0.pager.failure == nil && !$0.pager.busy
        }.map(\.site)
    }

    /// 全部分区并行加载（聚合首屏）。
    func loadAll(_ fetch: @escaping @Sendable (MusicSite, Int) async throws -> CatalogPage) async {
        await load(sites: partitions.map(\.site), fetch)
    }

    /// 并行加载指定分区下一页（首载/翻页/单分区重试共用）；
    /// 单分区失败只写本分区 failure，不阻断其他分区（FR-022/AC-022）。
    func load(sites: [MusicSite], _ fetch: @escaping @Sendable (MusicSite, Int) async throws -> CatalogPage) async {
        await withTaskGroup(of: Void.self) { group in
            for site in sites {
                group.addTask { await self.loadOne(site, fetch) }
            }
        }
    }

    private func loadOne(_ site: MusicSite, _ fetch: @Sendable (MusicSite, Int) async throws -> CatalogPage) async {
        guard let pager = partition(site)?.pager else { return }
        await pager.loadNext { try await fetch(site, $0) }
    }

    /// 首屏结果一次性 VoiceOver 公告（五分区并行，逐分区公告会互相顶掉——
    /// 公告语义与 MusicPagedGrid 首页公告一致）。
    func outcomeAnnouncement() -> String {
        let itemCount = partitions.reduce(0) { $0 + $1.pager.items.count }
        let failedSites = partitions.filter { $0.pager.failure != nil }.map(\.site)
        return Self.announcement(itemCount: itemCount, failedSites: failedSites)
    }

    nonisolated static func announcement(itemCount: Int, failedSites: [MusicSite]) -> String {
        let names = failedSites.map(\.title).joined(separator: "、")
        if itemCount > 0 {
            return failedSites.isEmpty ? "找到 \(itemCount) 个结果"
                : "找到 \(itemCount) 个结果，\(names)分区加载失败，可单独重试"
        }
        return failedSites.isEmpty ? "没有找到结果"
            : "搜索失败：\(names)分区加载失败，可单独重试"
    }
}

#if canImport(Combine)
extension AggregateSearchModel: ObservableObject {}
#endif

/// 聚合分区与单站搜索共用的歌曲行动作集（AC-023）：聚合结果行复用 MusicResultRow 组件
/// （点按=播放，走 resolveAndPlay 既有链路），下列动作同时进入长按 context menu 与
/// VoiceOver a11y 动作——动作清单在此单点定义，离线可断言与单站一致。
/// 「歌词」=播放该歌曲（已在播则不重播）并打开播放页歌词覆盖层（T12）。
enum MusicSongRowAction: String, CaseIterable, Sendable {
    case download, lyrics, addToPlaylist, shareSong

    var title: String {
        switch self {
        case .download: DownloadCopyMap.pairs["下载歌曲"] ?? "添加到资料库"
        case .lyrics: "歌词"
        case .addToPlaylist: "添加到歌单"
        case .shareSong: "分享歌曲"
        }
    }

    var systemImage: String {
        switch self {
        case .download: "arrow.down.circle"
        case .lyrics: "quote.bubble"
        case .addToPlaylist: "text.badge.plus"
        case .shareSong: "square.and.arrow.up"
        }
    }
}

/// 聚合分区重试动作的 VoiceOver 朗读名（T10）：聚合页同屏最多五个「重试本页」按钮，
/// 朗读名带站点名区分（可见文案不变）；与 MusicSongRowAction 同处一个单点文件，离线可断言。
enum AggregatePartitionA11y {
    static func retryTitle(_ site: MusicSite) -> String { "重试\(site.title)结果" }
}
