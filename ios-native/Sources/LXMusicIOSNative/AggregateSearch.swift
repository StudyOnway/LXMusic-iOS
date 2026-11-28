import Foundation
#if canImport(Combine)
import Combine
#endif

/// 保留各站游标与失败状态，按批次稳定追加去重结果。
@MainActor final class AggregateSearchModel {
    nonisolated static let searchKinds: [CatalogKind] = [.song, .album, .artist]

    struct Partition: Identifiable {
        let site: MusicSite
        let pager: CatalogPager
        var id: MusicSite { site }
    }

    let partitions: [Partition]
    private(set) var queryKey = ""
    private(set) var kind: CatalogKind = .song
    #if canImport(Combine)
    @Published
    #endif
    private(set) var items: [CatalogItem] = []
    #if canImport(Combine)
    @Published
    #endif
    private var activeLoads = 0
    private var generation = UUID()
    private var seen = Set<CatalogSearchIdentity>()

    var busy: Bool { activeLoads > 0 }
    var failedPartitions: [Partition] { partitions.filter { $0.pager.failure != nil } }
    var nextSites: [MusicSite] {
        partitions.filter { $0.pager.hasMore && !$0.pager.busy && $0.pager.failure == nil }.map(\.site)
    }

    init(sites: [MusicSite] = MusicSite.allCases) {
        partitions = sites.map { Partition(site: $0, pager: CatalogPager()) }
    }

    func partition(_ site: MusicSite) -> Partition? { partitions.first { $0.site == site } }

    /// 新查询：整组分区重置（分区键带站点；延迟到达的旧页由 CatalogPager 世代守卫拒收）。
    func reset(for queryKey: String, kind: CatalogKind = .song) {
        generation = UUID()
        self.queryKey = queryKey
        self.kind = kind
        items = []; seen.removeAll(keepingCapacity: true); activeLoads = 0
        for partition in partitions {
            partition.pager.reset(for: "\(queryKey):\(partition.site.rawValue)")
        }
    }

    /// 待首载分区：无内容、无失败且未在载入（页面重现不重复加载已就绪分区）。
    func pendingSites() -> [MusicSite] {
        partitions.filter {
            $0.pager.nextPage == 1 && $0.pager.hasMore && $0.pager.failure == nil && !$0.pager.busy
        }.map(\.site)
    }

    /// 全部分区并行加载（聚合首屏）。
    func loadAll(_ fetch: @escaping @Sendable (MusicSite, Int) async throws -> CatalogPage) async {
        await load(sites: partitions.map(\.site), fetch)
    }

    /// 并行加载指定分区下一页（首载/翻页/单分区重试共用）；
    /// 单分区失败只写本分区 failure，不阻断其他分区（FR-022/AC-022）。
    func load(sites: [MusicSite], _ fetch: @escaping @Sendable (MusicSite, Int) async throws -> CatalogPage) async {
        guard !Task.isCancelled else { return }
        let token = generation
        activeLoads += 1
        defer { if generation == token { activeLoads -= 1 } }
        await withTaskGroup(of: Void.self) { group in
            for site in sites {
                group.addTask { await self.loadOne(site, generation: token, fetch) }
            }
        }
        guard generation == token else { return }
        // 同批完成顺序不影响优先级，后续页只追加，不挪动已有结果。
        items += partitions.flatMap { $0.pager.items }.filter { seen.insert(CatalogSearchIdentity($0)).inserted }
    }

    private func loadOne(_ site: MusicSite, generation token: UUID,
                         _ fetch: @Sendable (MusicSite, Int) async throws -> CatalogPage) async {
        guard generation == token, !Task.isCancelled, let pager = partition(site)?.pager else { return }
        await pager.loadNext { try await fetch(site, $0) }
        #if canImport(Combine)
        if generation == token { objectWillChange.send() }
        #endif
    }

    /// 首屏结果一次性 VoiceOver 公告（五分区并行，逐分区公告会互相顶掉——
    /// 公告语义与 MusicPagedGrid 首页公告一致）。
    func outcomeAnnouncement() -> String {
        let failedSites = partitions.filter { $0.pager.failure != nil }.map(\.site)
        return Self.announcement(itemCount: items.count, failedSites: failedSites)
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
    case download, lyrics, addToPlaylist, shareSong, information

    var title: String {
        switch self {
        case .download: DownloadCopyMap.pairs["下载歌曲"] ?? "添加到资料库"
        case .lyrics: "歌词"
        case .addToPlaylist: "添加到歌单"
        case .shareSong: "分享歌曲"
        case .information: "歌曲信息"
        }
    }

    var systemImage: String {
        switch self {
        case .download: "arrow.down.circle"
        case .lyrics: "quote.bubble"
        case .addToPlaylist: "text.badge.plus"
        case .shareSong: "square.and.arrow.up"
        case .information: "info.circle"
        }
    }
}

/// 聚合分区重试动作的 VoiceOver 朗读名（T10）：聚合页同屏最多五个「重试本页」按钮，
/// 朗读名带站点名区分（可见文案不变）；与 MusicSongRowAction 同处一个单点文件，离线可断言。
enum AggregatePartitionA11y {
    static func retryTitle(_ site: MusicSite) -> String { "重试\(site.title)结果" }
}
