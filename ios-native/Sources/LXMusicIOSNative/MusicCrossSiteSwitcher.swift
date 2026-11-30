import Foundation

/// 跨站自动换源核心算法（am-crosssite-play T4 自 MusicSession.switchSource 提取）：
/// MusicAppView 全文件为 UIKit 门控（Linux swift test 不编译），换站算法核心在此
/// Linux 可编译可测的纯逻辑组件；MusicSession 保留落地接线（行为等价）。
/// 逐行等价于原 switchSource 循环：站点序列跳过自身站、查询词剥版本括注＋艺人串归一
/// （MusicSourceMatcher.searchQuery）、同曲匹配（MusicSourceMatcher.match）、解析经
/// resolve 闭包（调用侧注入会话负缓存）、进入换站循环即消费一次恢复预算
/// （guard 之后，与原实现顺序一致）；「自动换源」开关与播放请求状态以闭包在原闸位重读。
/// 命中即返回队列替换定位与解析结果（urlCache/队列替换/落地由调用方接线——成功静默）；
/// 站点穷尽返回恰好一次终态播报载荷（唯一播报路径）；取消或播放请求已撤销静默中止
/// （中止路径不消费预算）。
@MainActor
struct MusicCrossSiteSwitcher {
    /// 解析结果：直链＋协商档＋命中源＋同源降档信息（与 MusicScriptStore.musicURLInfo 返回一致）。
    typealias Resolution = (url: URL, type: String?, source: MusicScript, downgrade: (from: String, to: String)?)

    enum Outcome {
        /// 命中：调用方按既有顺序 urlCache.store → pendingQueue[replaces] = matched → landPlayback（全程静默）。
        case landed(matched: CatalogItem, resolution: Resolution, replaces: Int?)
        /// 站点穷尽：调用方 pending = nil 后报恰一次终态错误（载荷已按原文案组装）。
        case exhausted(message: String)
        /// 取消或播放请求已撤销：调用方静默返回（恢复预算未消费）。
        case aborted
    }

    /// 输入：恢复预算状态；进入换站循环前消费一次（调用方在 run 返回后取回更新值）。
    private(set) var recovery: MusicPlaybackRecovery

    init(recovery: MusicPlaybackRecovery) { self.recovery = recovery }

    mutating func run(
        for item: CatalogItem, quality: String, originalError: Error, sites: [MusicSite],
        search: (String, MusicSite) async throws -> [CatalogItem],
        resolve: (CatalogItem, String) async throws -> Resolution,
        autoSwitchSource: () -> Bool, playbackRequested: () -> Bool, pendingQueue: () -> [CatalogItem]
    ) async -> Outcome {
        guard !Task.isCancelled, playbackRequested() else { return .aborted }
        recovery.didSwitchSource()
        for site in sites where site != item.site {
            do {
                try Task.checkCancellation()
                guard autoSwitchSource() else { break }
                let results = try await search(MusicSourceMatcher.searchQuery(for: item), site)
                try Task.checkCancellation()
                guard autoSwitchSource() else { break }
                guard let matched = MusicSourceMatcher.match(results, for: item) else { continue }
                let resolved = try await resolve(matched, quality)
                try Task.checkCancellation()
                guard playbackRequested() else { return .aborted }
                guard autoSwitchSource() else { break }
                return .landed(matched: matched, resolution: resolved,
                               replaces: pendingQueue().firstIndex { $0.id == item.id })
            } catch {
                guard !Task.isCancelled, playbackRequested() else { return .aborted }
                continue
            }
        }
        guard !Task.isCancelled, playbackRequested() else { return .aborted }
        return .exhausted(message: "无法播放「\(item.title)」：\(MusicPlaybackFailure.atSite(MusicFallbackNotice.attributed(originalError), site: item.site))（已尝试自动换源）")
    }
}
