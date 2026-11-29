import XCTest
@testable import LXMusicIOSNative

/// 聚合站（六站之首、默认搜索站点）离线单测（FR-021/022/023/024 → AC-021/022/023/024）：
/// 站点列表六站覆盖、五分区并行检索与失败隔离（分区模型纯逻辑）、
/// 结果行动作集与单站一致、聚合页检索定界（无榜单/歌单分类）。
@MainActor final class AggregateSearchTests: XCTestCase {
    // MARK: AC-021 站点列表六站（可见菜单与 VoiceOver 切换动作同源数据）

    func testStationListIncludesAppleMusicAndAggregate() {
        XCTAssertEqual(MusicStation.allCases.count, 7)
        // 用户 2026-11-22 指令：聚合站居六站之首并作为默认搜索站点（FR-021）。
        XCTAssertEqual(MusicStation.allCases.first, .aggregate)
        XCTAssertEqual(MusicStation.allCases.map(\.title),
                       ["聚合", "酷我", "酷狗", "QQ 音乐", "网易云音乐", "咪咕", "Apple Music"])
        XCTAssertEqual(MusicStation.aggregate.title, "聚合")
        // VoiceOver 命名切换动作朗读名与可见菜单同源、覆盖六站（MusicStationPicker 两通道共用）。
        XCTAssertEqual(MusicStation.allCases.map(\.switchActionTitle),
                       ["切换到聚合", "切换到酷我", "切换到酷狗", "切换到QQ 音乐", "切换到网易云音乐", "切换到咪咕", "切换到Apple Music"])
    }

    func testStationRawValuesKeepPersistedDefaultsCompatible() {
        // music.defaultSite 既有取值（五站 rawValue）在站点列表引入聚合后继续有效。
        for site in MusicSite.allCases {
            XCTAssertEqual(MusicStation(rawValue: site.rawValue)?.title, site.title)
        }
        XCTAssertEqual(MusicStation(rawValue: "wy"), .wy)
        XCTAssertEqual(MusicStation.aggregate.rawValue, "aggregate")
    }

    func testHomeAndSearchMenusExposeMatchingStationActionsIncludingAppleMusic() {
        let home = MusicStation.choices(includingAggregate: false)
        XCTAssertEqual(home.compactMap(\.site), MusicSite.allCases)
        XCTAssertFalse(home.contains(.aggregate))
        XCTAssertEqual(home.map(\.switchActionTitle),
                       ["切换到酷我", "切换到酷狗", "切换到QQ 音乐", "切换到网易云音乐", "切换到咪咕", "切换到Apple Music"])

        let search = MusicStation.choices(includingAggregate: true)
        XCTAssertEqual(search, [.aggregate] + home)
        XCTAssertEqual(search.last, .am)
        XCTAssertEqual(search.last?.switchActionTitle, "切换到Apple Music")
    }

    // MARK: AC-021/AC-024 聚合页定界：检索为主体，无榜单/歌单分类

    func testAggregateStationPageScopeIsSearchOnly() {
        XCTAssertTrue(MusicStation.aggregate.isAggregate)
        for station in MusicStation.allCases where station != .aggregate {
            XCTAssertFalse(station.isAggregate)
        }
        XCTAssertEqual(AggregateSearchModel.searchKinds, [.song, .album, .artist])
        // 浏览面（主页货架/榜单/歌单分类）按 MusicSite 适配且保持五站——聚合无法进入浏览面（AC-024）。
        XCTAssertEqual(MusicSite.allCases.map(\.rawValue), ["kw", "kg", "tx", "wy", "mg", "am"])
        XCTAssertNil(MusicSite(rawValue: MusicStation.aggregate.rawValue))
    }

    // MARK: AC-022 五分区并行检索

    func testAggregateFirstLoadRunsFivePartitionsInParallel() async {
        let model = AggregateSearchModel()
        // 所有分区 fetch 进入后才放行：串行实现会等到上限超时后继续，断言随即失败（不挂起）。
        let barrier = EntryBarrier(total: MusicSite.allCases.count)
        await model.loadAll { site, _ in
            await barrier.enterAndWait(site)
            return CatalogPage(items: [CatalogItem(site: site, kind: .song, key: "\(site.rawValue)-1", title: "歌")],
                               total: 1, hasMore: false)
        }
        let entered = barrier.hasAllEntered(Set(MusicSite.allCases))
        XCTAssertTrue(entered, "五分区未并行发起检索")
        for partition in model.partitions {
            XCTAssertNil(partition.pager.failure)
            XCTAssertEqual(partition.pager.items.map(\.key), ["\(partition.site.rawValue)-1"])
        }
    }

    // MARK: AC-022 失败隔离：单分区失败不影响其余分区

    func testPartitionFailureIsolatedToThatPartition() async {
        let model = AggregateSearchModel()
        await model.loadAll { site, _ in
            if site == .tx { throw NativeCatalogError.offline }
            return CatalogPage(items: [CatalogItem(site: site, kind: .song, key: "\(site.rawValue)-1", title: "歌")],
                               total: 1, hasMore: false)
        }
        // QQ 分区失败：无内容、有失败态，且已不待首载（重试走分区重试入口）。
        let failed = model.partition(.tx)
        XCTAssertEqual(failed?.pager.failure, NativeCatalogError.offline.localizedDescription)
        XCTAssertTrue(failed?.pager.items.isEmpty ?? false)
        XCTAssertFalse(failed?.pager.busy ?? true)
        XCTAssertEqual(model.pendingSites(), [])
        // 其余四分区完整。
        for site in MusicSite.allCases where site != .tx {
            let pager = model.partition(site)?.pager
            XCTAssertNil(pager?.failure)
            XCTAssertEqual(pager?.items.map(\.key), ["\(site.rawValue)-1"])
            XCTAssertFalse(pager?.busy ?? true)
            XCTAssertFalse(pager?.hasMore ?? true)
        }
        // 首屏汇总公告：四分区有结果 + QQ 失败（AC-022 文案风格与单站一致）。
        XCTAssertEqual(model.outcomeAnnouncement(),
                       "找到 5 个结果，QQ 音乐分区加载失败，可单独重试")
    }

    // MARK: AC-022 单分区单独重试

    func testFailedPartitionRetriesAloneWithoutReloadingOthers() async {
        let model = AggregateSearchModel()
        await model.loadAll { site, _ in
            if site == .tx { throw NativeCatalogError.offline }
            return CatalogPage(items: [CatalogItem(site: site, kind: .song, key: "once-\(site.rawValue)", title: "歌")],
                               total: 1, hasMore: false)
        }
        let calls = FetchRecorder()
        await model.load(sites: [.tx]) { site, page in
            await calls.record(site, page)
            return CatalogPage(items: [CatalogItem(site: site, kind: .song, key: "tx-retried", title: "歌")],
                               total: 1, hasMore: false)
        }
        // 只重试了 QQ 分区（首页）。
        let recorded = await calls.recorded
        XCTAssertEqual(recorded, [.tx])
        let tx = model.partition(.tx)
        XCTAssertNil(tx?.pager.failure)
        XCTAssertEqual(tx?.pager.items.map(\.key), ["tx-retried"])
        // 其他分区未被触碰。
        for site in MusicSite.allCases where site != .tx {
            XCTAssertEqual(model.partition(site)?.pager.items.map(\.key), ["once-\(site.rawValue)"])
        }
    }

    // MARK: AC-022 分区独立分页

    func testPartitionPaginationProgressesIndependently() async {
        let model = AggregateSearchModel()
        await model.loadAll { site, page in
            XCTAssertEqual(page, 1)
            let more = site == .kw
            return CatalogPage(items: [CatalogItem(site: site, kind: .song, key: "\(site.rawValue)-p\(page)", title: "歌")],
                               total: more ? 2 : 1, hasMore: more)
        }
        await model.load(sites: [.kw]) { site, page in
            XCTAssertEqual(page, 2)
            return CatalogPage(items: [CatalogItem(site: site, kind: .song, key: "\(site.rawValue)-p\(page)", title: "歌")],
                               total: 2, hasMore: false)
        }
        XCTAssertEqual(model.partition(.kw)?.pager.items.map(\.key), ["kw-p1", "kw-p2"])
        XCTAssertEqual(model.partition(.mg)?.pager.items.map(\.key), ["mg-p1"])
        XCTAssertFalse(model.partition(.mg)?.pager.hasMore ?? true)
        // 页面重现时不重复加载已就绪分区。
        XCTAssertTrue(model.pendingSites().isEmpty)
    }

    // MARK: 换词重置

    func testResetForNewQueryClearsAllPartitionsAndAllowsReload() async {
        let model = AggregateSearchModel()
        XCTAssertTrue(model.pendingSites().count == model.partitions.count)
        await model.loadAll { site, _ in
            CatalogPage(items: [CatalogItem(site: site, kind: .song, key: "old", title: "旧")], total: 1, hasMore: false)
        }
        model.reset(for: "aggregate:新词")
        XCTAssertEqual(model.queryKey, "aggregate:新词")
        for partition in model.partitions {
            XCTAssertTrue(partition.pager.items.isEmpty)
            XCTAssertNil(partition.pager.failure)
            XCTAssertTrue(partition.pager.hasMore)
            XCTAssertEqual(partition.pager.nextPage, 1)
        }
        await model.loadAll { site, _ in
            CatalogPage(items: [CatalogItem(site: site, kind: .song, key: "new", title: "新")], total: 1, hasMore: false)
        }
        XCTAssertEqual(model.partition(.kw)?.pager.items.map(\.key), ["new"])
    }

    // MARK: 首屏汇总公告（五分区并行，公告一次——文案风格与单站搜索一致）

    func testOutcomeAnnouncementMatchesSearchCopyStyle() {
        XCTAssertEqual(AggregateSearchModel.announcement(itemCount: 120, failedSites: []), "找到 120 个结果")
        XCTAssertEqual(AggregateSearchModel.announcement(itemCount: 0, failedSites: []), "没有找到结果")
        XCTAssertEqual(AggregateSearchModel.announcement(itemCount: 42, failedSites: [.tx]),
                       "找到 42 个结果，QQ 音乐分区加载失败，可单独重试")
        XCTAssertEqual(AggregateSearchModel.announcement(itemCount: 0, failedSites: [.tx, .mg]),
                       "搜索失败：QQ 音乐、咪咕分区加载失败，可单独重试")
        let model = AggregateSearchModel(sites: [.kw, .tx])
        XCTAssertEqual(model.outcomeAnnouncement(), "没有找到结果")
    }

    // MARK: AC-023 结果项动作与单站一致（共用 MusicResultRow；动作集单点定义）

    func testAggregateSongRowsShareSingleStationActionSet() {
        // 点按=播放（resolveAndPlay 既有链路）；以下四项同时进入长按 context menu 与 a11y 动作。
        // 「歌词」=播放该歌曲并打开播放页歌词覆盖层（T12：单站/聚合同一分发）。
        XCTAssertEqual(MusicSongRowAction.allCases, [.download, .lyrics, .addToPlaylist, .shareSong, .information])
        XCTAssertEqual(MusicSongRowAction.information.title, "歌曲信息")
        XCTAssertEqual(MusicSongRowAction.information.systemImage, "info.circle")
        XCTAssertEqual(MusicSongRowAction.download.title, DownloadCopyMap.pairs["下载歌曲"] ?? "添加到资料库")
        XCTAssertEqual(MusicSongRowAction.lyrics.title, "歌词")
        XCTAssertEqual(MusicSongRowAction.addToPlaylist.title, "添加到歌单")
        XCTAssertEqual(MusicSongRowAction.shareSong.title, "分享歌曲")
        XCTAssertEqual(MusicSongRowAction.download.systemImage, "arrow.down.circle")
        XCTAssertEqual(MusicSongRowAction.lyrics.systemImage, "quote.bubble")
        XCTAssertEqual(MusicSongRowAction.addToPlaylist.systemImage, "text.badge.plus")
        XCTAssertEqual(MusicSongRowAction.shareSong.systemImage, "square.and.arrow.up")
    }

    // MARK: T10 无障碍：聚合分区重试朗读名（同屏最多五个「重试本页」，朗读名带站点名区分）

    func testAggregatePartitionRetryAccessibilityTitlesCoverAllSites() {
        // 可见文案仍为「重试本页」；VoiceOver 朗读名 = 重试 + 站点名 + 结果。
        XCTAssertEqual(AggregatePartitionA11y.retryTitle(.tx), "重试QQ 音乐结果")
        XCTAssertEqual(MusicSite.allCases.map { AggregatePartitionA11y.retryTitle($0) },
                       ["重试酷我结果", "重试酷狗结果", "重试QQ 音乐结果", "重试网易云音乐结果", "重试咪咕结果", "重试Apple Music结果"])
    }

    func testMergedResultsRemainStableAndDuplicatesDoNotStopPagination() async {
        let model = AggregateSearchModel(sites: [.kw, .tx])
        model.reset(for: "song:test")
        await model.loadAll { site, _ in
            let title = site == .kw ? "Song" : "Another"
            return CatalogPage(items: [CatalogItem(site: site, kind: .song, key: "1", title: title, subtitle: "Singer")],
                               total: nil, hasMore: true)
        }
        XCTAssertEqual(model.items.map(\.title), ["Song", "Another"])
        await model.loadAll { site, page in
            XCTAssertEqual(page, 2)
            let title = site == .kw ? "New" : " SONG "
            return CatalogPage(items: [CatalogItem(site: site, kind: .song, key: "2", title: title, subtitle: "singer")],
                               total: nil, hasMore: true)
        }
        XCTAssertEqual(model.items.map(\.title), ["Song", "Another", "New"])
        XCTAssertEqual(model.partition(.tx)?.pager.nextPage, 3)
        XCTAssertNil(model.partition(.tx)?.pager.failure)
        XCTAssertEqual(model.outcomeAnnouncement(), "找到 3 个结果")
        await model.load(sites: [.tx]) { site, page in
            XCTAssertEqual(page, 3)
            return CatalogPage(items: [CatalogItem(site: site, kind: .song, key: "3", title: "Song (Live)", subtitle: "Singer")],
                               total: nil, hasMore: false)
        }
        XCTAssertEqual(model.items.map(\.title), ["Song", "Another", "New", "Song (Live)"])
    }

    func testKindResetClearsDeduplicationAndCompletedEmptyPagesAreNotPending() async {
        let model = AggregateSearchModel(sites: [.kw, .tx])
        for kind in AggregateSearchModel.searchKinds {
            model.reset(for: "test", kind: kind)
            XCTAssertEqual(model.kind, kind)
            XCTAssertTrue(model.items.isEmpty)
            await model.loadAll { site, _ in
                CatalogPage(items: [CatalogItem(site: site, kind: kind, key: "1", title: "Name", subtitle: "Singer")],
                            total: 1, hasMore: false)
            }
            XCTAssertEqual(model.items.count, kind == .artist ? 2 : 1)
            XCTAssertEqual(model.items.first?.kind, kind)
        }
        model.reset(for: "empty")
        await model.loadAll { _, _ in CatalogPage(items: [], total: 0, hasMore: false) }
        XCTAssertTrue(model.pendingSites().isEmpty)
        XCTAssertTrue(model.nextSites.isEmpty)
    }

    func testOldRequestCannotMergeAfterKindResetEvenWhenQueryKeyRepeats() async {
        let model = AggregateSearchModel(sites: [.kw])
        let gate = SearchResponseGate()
        model.reset(for: "test", kind: .song)
        let old = Task { await model.loadAll { _, _ in await gate.fetch() } }
        while !(await gate.started) { await Task.yield() }
        model.reset(for: "test", kind: .album)
        await model.loadAll { site, _ in
            CatalogPage(items: [CatalogItem(site: site, kind: .album, key: "new", title: "Album")], total: 1, hasMore: false)
        }
        await gate.resolve()
        await old.value
        XCTAssertEqual(model.items.map(\.key), ["new"])
        XCTAssertEqual(model.kind, .album)
        XCTAssertFalse(model.busy)
    }
}

private actor SearchResponseGate {
    private(set) var started = false
    private var continuation: CheckedContinuation<CatalogPage, Never>?

    func fetch() async -> CatalogPage {
        started = true
        return await withCheckedContinuation { continuation = $0 }
    }

    func resolve() {
        continuation?.resume(returning: CatalogPage(items: [CatalogItem(site: .kw, kind: .song, key: "old", title: "Old")],
                                                  total: 1, hasMore: false))
        continuation = nil
    }
}

/// 并行入口探针：每个分区 fetch 进入即记录，并等到全部分区都进入才放行
/// （轮询有上限——串行实现最多等 2 秒后继续，由断言判失败而非挂起测试）。
private final class EntryBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private let total: Int
    private var entered: [MusicSite] = []

    init(total: Int) { self.total = total }

    func enterAndWait(_ site: MusicSite) async {
        lock.withLock { entered.append(site) }
        for _ in 0..<200 {
            if hasEnoughEntered() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func hasAllEntered(_ expected: Set<MusicSite>) -> Bool {
        lock.withLock { entered.count >= total && Set(entered) == expected }
    }

    private func hasEnoughEntered() -> Bool { lock.withLock { entered.count >= total } }
}

private actor FetchRecorder {
    private(set) var recorded: [MusicSite] = []

    func record(_ site: MusicSite, _ page: Int) { recorded.append(site) }
}
