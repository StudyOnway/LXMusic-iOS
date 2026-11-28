#if canImport(UIKit)
import SwiftUI

/// 目录载入只读取授权状态；系统授权由按钮明确触发。
struct MusicAppleCatalogAccess<Content: View>: View {
    @Environment(\.scenePhase) private var scenePhase
    let site: MusicSite?
    var onAuthorized: () -> Void = {}
    @ViewBuilder let content: () -> Content
    @State private var authorized = AppleMusicAccess.isAuthorized
    @State private var failure: String?
    @State private var work: Task<Void, Never>?

    var body: some View {
        Group {
            if site != .am || authorized {
                content()
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Button("授权 Apple Music") {
                        guard work == nil else { return }
                        work = Task {
                            defer { work = nil }
                            do {
                                try await AppleMusicAccess.requestAuthorization()
                                guard !Task.isCancelled else { return }
                                authorized = true; failure = nil; onAuthorized()
                            } catch {
                                guard !Task.isCancelled else { return }
                                failure = error.localizedDescription
                                SystemAccessibilityAnnouncer().announce(error.localizedDescription)
                            }
                        }
                    }.frame(minHeight: 44).disabled(work != nil)
                    if work != nil { ProgressView("正在载入") }
                    if let failure {
                        Text(failure).foregroundStyle(.secondary)
                        Link("打开系统设置", destination: URL(string: UIApplication.openSettingsURLString)!)
                            .frame(minHeight: 44)
                    }
                }
            }
        }
        .onAppear { authorized = AppleMusicAccess.isAuthorized }
        .onChange(of: scenePhase) { if $0 == .active { authorized = AppleMusicAccess.isAuthorized } }
        .onDisappear { work?.cancel() }
    }
}

/// Keep controls outside this view: a new query replaces just its results, not VoiceOver's current control.
struct MusicLoadView<Value: Sendable, Content: View>: View {
    var key: String
    let load: () async throws -> Value
    var announce: ((Value) -> String)? = nil
    @ViewBuilder let content: (Value) -> Content
    @State private var value: Value?
    @State private var failure: String?
    @State private var revision = 0
    @State private var finishedKey: String?

    var body: some View {
        Group {
            if finishedKey == key, let value { content(value) }
            else if finishedKey == key, let failure {
                VStack(alignment: .leading, spacing: 6) {
                    Text(failure).foregroundStyle(.secondary)
                    Button { finishedKey = nil; revision += 1 } label: {
                        Text("重试").frame(minWidth: 44, minHeight: 44)
                    }
                }
            } else { ProgressView("正在载入") }
        }.task(id: "\(key):\(revision)") {
            guard finishedKey != key else { return }
            do {
                let result = try await load()
                try Task.checkCancellation()
                failure = nil; value = result; finishedKey = key
                if UIAccessibility.isVoiceOverRunning, let announce {
                    UIAccessibility.post(notification: .announcement, argument: announce(result))
                }
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                value = nil; failure = error.localizedDescription; finishedKey = key
                if UIAccessibility.isVoiceOverRunning {
                    UIAccessibility.post(notification: .announcement, argument: failure)
                }
            }
        }
    }
}

struct MusicHomeScreen: View {
    @AppStorage("music.homeTab") private var tab = "board"
    @Environment(\.sizeCategory) private var size
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 28) {
                if size.isAccessibilityCategory {
                    categoryPicker.pickerStyle(.menu)
                } else {
                    categoryPicker.pickerStyle(.segmented)
                }
                ForEach(MusicSite.allCases, id: \.self) { site in
                    MusicHomeShelf(site: site, kind: tab == "board" ? .board : .playlist)
                        .id("\(site.rawValue):\(tab)")
                }
            }.padding()
        }.navigationTitle("主页")
            .toolbar { HomeToolbar() }
            .miniPlayerInset()
    }

    private var categoryPicker: some View {
        Picker("主页类别", selection: $tab) {
            Text("排行").tag("board")
            Text("歌单").tag("playlist")
        }.frame(minHeight: 44)
    }
}

private struct HomeToolbar: ToolbarContent {
    @EnvironmentObject var session: MusicSession
    var body: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            Menu {
                Button { session.panel = .playlists } label: { Label("歌单管理", systemImage: "music.note.list") }
                Button { session.panel = .downloads } label: { Label("下载管理", systemImage: "arrow.down.circle") }
                Button { session.panel = .scripts } label: { Label("音源管理", systemImage: "waveform") }
                Button { session.panel = .settings } label: { Label("设置", systemImage: "gearshape") }
            } label: { Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44) }
                .accessibilityLabel("更多选项")
        }
    }
}

private struct MusicHomeShelf: View {
    @EnvironmentObject var session: MusicSession
    let site: MusicSite
    let kind: CatalogKind
    private var kindName: String { kind == .board ? "榜单" : "歌单" }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            AdaptiveActionStack(spacing: 8) {
                Text(site.title).font(.title2.bold())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                moreLink
            }
            MusicAppleCatalogAccess(site: site) {
                MusicLoadView(key: "\(site.rawValue):\(kind.rawValue)", load: {
                    try await session.catalog.collectionsPage(site, kind: kind).items
                }) { items in
                    if items.isEmpty { Text("暂无\(kind.title)").foregroundStyle(.secondary) }
                    MusicCatalogGrid(items: Array(items.prefix(5)))
                }
            }
        }
    }
    private var moreLink: some View {
        NavigationLink {
            if kind == .playlist {
                CatalogCategoriesScreen(site: site, kind: .playlist)
            } else if site == .am {
                // 用户 2026-11-27 指令：仅 am 榜单走分类屏（覆盖其 2026-11-24“排行不分类”指令）；其余站点保持直接网格。
                CatalogCategoriesScreen(site: site, kind: .board)
            } else {
                CatalogBoardsScreen(site: site)
            }
        } label: {
            HStack(spacing: 4) {
                Text("查看全部")
                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
            }.font(.subheadline).frame(minHeight: 44)
                .contentShape(Rectangle())
        }.accessibilityLabel("查看全部\(site.title)\(kindName)")
    }
}

struct MusicCatalogGrid: View {
    @Environment(\.sizeCategory) private var size
    let items: [CatalogItem]
    /// 惰性容器可能预取末尾视图；保留分页守卫，不能把 onAppear 当作精确可见性。
    var loadMore: (() -> Void)? = nil
    var body: some View {
        if items.first?.kind == .song {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(items) { item in
                    MusicResultRow(item: item, siblings: items).padding(.vertical, 8)
                    Divider().accessibilityHidden(true)
                }
                paginationSentinel
            }
        } else {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .top),
                                    count: size.isAccessibilityCategory ? 1 : 2), alignment: .leading, spacing: 20) {
                ForEach(items) { MusicResultRow(item: $0, siblings: items) }
                paginationSentinel
            }
        }
    }

    @ViewBuilder private var paginationSentinel: some View {
        if let loadMore {
            Color.clear.frame(height: 1)
                .accessibilityHidden(true)
                .onAppear(perform: loadMore)
        }
    }
}

private struct MusicPagedGrid: View {
    let key: String
    var site: MusicSite? = nil
    /// 仅搜索结果页开启首载公告，避免热搜/榜单/歌单浏览时的翻页噪音。
    var announcesFirstPage = false
    let load: (Int) async throws -> CatalogPage
    @StateObject private var pager = CatalogPager()
    @State private var work: Task<Void, Never>?
    /// 滚动到底自动翻页：仅在有更多、非 busy、无失败且已成功加载过首页时放出哨兵行。
    /// busy 期间撤下哨兵，加载完成后重新插入——即使新页很短、用户仍在底部也会重新触发。
    /// `nextPage > 1` 保证首页只由 task(id:) 加载，避免哨兵与首页加载竞争导致误公告。
    private var loadMore: (() -> Void)? {
        guard !pager.busy, pager.failure == nil, pager.hasMore, pager.nextPage > 1 else { return nil }
        return { next() }
    }
    var body: some View {
        MusicAppleCatalogAccess(site: site) { results }
    }
    private var results: some View {
        VStack(alignment: .leading, spacing: 16) {
            MusicCatalogGrid(items: pager.items, loadMore: loadMore)
            if pager.busy { ProgressView("正在载入") }
            else if let failure = pager.failure {
                Text(failure).foregroundStyle(.secondary)
                Button("重试本页") { next() }.frame(minHeight: 44)
            } else if pager.items.isEmpty && !pager.hasMore {
                Text("没有找到结果").foregroundStyle(.secondary)
                Button("重试") { retry() }.frame(minHeight: 44).disabled(work != nil)
            }
            else if !pager.hasMore { Text("已加载全部可用内容").font(.footnote).foregroundStyle(.secondary) }
        }
        .task(id: key) {
            work?.cancel()
            if pager.key != key { pager.reset(for: key) }
            if pager.items.isEmpty {
                await pager.loadNext(load)
                announceFirstPage()
            }
        }
        .onDisappear { work?.cancel() }
    }
    /// 首页加载完成或失败后公告一次（新查询/切站点/切类别经 task(id:) 静默替换，VoiceOver 听不到结果数量）。
    private func announceFirstPage() {
        guard announcesFirstPage, !Task.isCancelled else { return }
        if let failure = pager.failure {
            SystemAccessibilityAnnouncer().announce("搜索失败：\(failure)")
        } else if pager.items.isEmpty {
            SystemAccessibilityAnnouncer().announce("没有找到结果")
        } else {
            SystemAccessibilityAnnouncer().announce("找到 \(pager.total ?? pager.items.count) 个结果")
        }
    }
    private func next() {
        // 在创建 Task 前占住句柄，避免重复出现/点按覆盖仍在执行的任务。
        guard work == nil, !pager.busy, pager.hasMore else { return }
        work = Task {
            defer { work = nil }
            guard !Task.isCancelled else { return }
            let count = pager.items.count
            await pager.loadNext(load)
            guard !Task.isCancelled else { return }
            SystemAccessibilityAnnouncer().announce(pager.failure ?? "新增 \(pager.items.count - count) 项，已加载 \(pager.items.count) 项")
        }
    }
    /// 空首页提供重试：重置分页器后重拉首页，空数据不静默停留。
    private func retry() {
        guard work == nil, !pager.busy else { return }
        pager.reset(for: key)
        work = Task {
            defer { work = nil }
            await pager.loadNext(load)
        }
    }
}

private struct CatalogCategoriesScreen: View {
    @EnvironmentObject var session: MusicSession
    @Environment(\.sizeCategory) private var size
    let site: MusicSite
    let kind: CatalogKind
    @State private var revision = 0
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if kind == .playlist {
                    categoryLink(CatalogCategory(id: "", name: site == .mg ? "推荐歌单" : "全部歌单"))
                }
                MusicAppleCatalogAccess(site: site) {
                    MusicLoadView(key: "categories:\(site.rawValue):\(kind.rawValue):\(revision)", load: {
                        try await session.catalog.categories(site, kind: kind)
                    }) { categories in
                        if categories.isEmpty {
                            Text("暂无分类").foregroundStyle(.secondary)
                            Button("重试") { revision += 1 }.frame(minHeight: 44)
                        }
                        ForEach(groups(in: categories), id: \.self) { group in
                            if !group.isEmpty {
                                Text(group).font(.headline).accessibilityAddTraits(.isHeader)
                            }
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: size.isAccessibilityCategory ? 1 : 2),
                                      alignment: .leading, spacing: 12) {
                                ForEach(categories.filter { $0.group == group }) { category in
                                    categoryLink(category)
                                }
                            }
                        }
                    }
                }
            }.padding()
        }.navigationTitle("\(site.title) · \(kind.title)分类").navigationBarTitleDisplayMode(.inline)
            .miniPlayerInset()
    }
    private func groups(in categories: [CatalogCategory]) -> [String] {
        var seen = Set<String>()
        return categories.map(\.group).filter { seen.insert($0).inserted }
    }
    private func categoryLink(_ category: CatalogCategory) -> some View {
        NavigationLink { CatalogCategoryResultsScreen(site: site, kind: kind, category: category) } label: {
            Text(category.name).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
    }
}

private struct CatalogCategoryResultsScreen: View {
    @EnvironmentObject var session: MusicSession
    let site: MusicSite
    let kind: CatalogKind
    let category: CatalogCategory
    @State private var sort = "hot"
    private var key: String { "browse:\(site.rawValue):\(kind.rawValue):\(category.id):\(sort)" }
    // 排序仅限部分站点的歌单分类；榜单分类一律无排序入口（BR-002）。
    private var supportsSorting: Bool {
        guard kind == .playlist else { return false }
        switch site {
        case .kw, .tx: return category.id.isEmpty
        case .kg, .wy: return true
        case .mg, .am: return false
        }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if supportsSorting {
                    Picker("排序", selection: $sort) {
                        if site == .tx { Text("推荐").tag("recommend") }
                        Text("热门").tag("hot")
                        Text("最新").tag("new")
                        if site == .kg {
                            Text("热藏").tag("hot_collect")
                            Text("飙升").tag("rise")
                        }
                    }.pickerStyle(.menu).frame(minHeight: 44)
                }
                MusicPagedGrid(key: key, site: site) { page in
                    try await session.catalog.collectionsPage(site, kind: kind,
                        query: CatalogQuery(page: page, category: category.id, sort: sort, genreName: category.name))
                }.id(key)
            }.padding()
        }.navigationTitle("\(site.title) · \(category.name)").navigationBarTitleDisplayMode(.inline)
            .miniPlayerInset()
    }
}

private struct CatalogBoardsScreen: View {
    @EnvironmentObject var session: MusicSession
    let site: MusicSite
    // 用户 2026-11-24 指令：排行不分类，直接展示该站全部榜单（category 恒为空 = 全部）；am 已按 2026-11-27 指令改走分类屏。
    private var key: String { "browse:\(site.rawValue):board" }
    var body: some View {
        ScrollView {
            MusicPagedGrid(key: key, site: site) { page in
                try await session.catalog.collectionsPage(site, kind: .board,
                    query: CatalogQuery(page: page))
            }.id(key).padding()
        }.navigationTitle("\(site.title) · 榜单").navigationBarTitleDisplayMode(.inline)
            .miniPlayerInset()
    }
}

struct MusicSearchScreen: View {
    @EnvironmentObject var session: MusicSession
    @EnvironmentObject var preferences: MusicPreferences
    @Environment(\.sizeCategory) private var size
    @AppStorage("music.defaultSite") private var defaultSite = MusicStation.aggregate.rawValue
    @State private var station: MusicStation?
    @State private var kind = CatalogKind.song
    @State private var draft = ""
    @State private var query = ""
    private var selected: MusicStation { station ?? MusicStation(rawValue: defaultSite) ?? .aggregate }
    private var key: String { "search:\(selected.rawValue):\(kind.rawValue):\(query)" }
    private func submit(_ text: String) {
        draft = text; query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty { preferences.recordSearch(query) }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                MusicStationPicker(name: "音乐站点", station: Binding(get: { selected }, set: { station = $0 }))
                if size.isAccessibilityCategory {
                    resultKindPicker.pickerStyle(.menu)
                } else {
                    resultKindPicker.pickerStyle(.segmented)
                }
                if query.isEmpty {
                    if preferences.showSearchHistory && !preferences.searchHistory.isEmpty {
                        AdaptiveActionStack(spacing: 8) {
                            Text("最近搜索").font(.headline).accessibilityAddTraits(.isHeader)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button("清除历史") { preferences.clearSearchHistory() }.frame(minHeight: 44)
                        }
                        wordGrid(preferences.searchHistory)
                    }
                    // 聚合站无单站热搜：热搜按站取数，聚合页不做五站热搜聚合（FR-021 页面定界）。
                    if let site = selected.site, site != .am, preferences.showHotSearch {
                        Text("\(site.title)热搜").font(.headline).accessibilityAddTraits(.isHeader)
                        MusicLoadView(key: site.rawValue, load: { try await session.catalog.hot(site) }) { words in
                            if words.isEmpty { Text("暂无热搜") }
                            wordGrid(words)
                        }.id(site)
                    }
                } else {
                    Text("\(selected.title) · \(query) · \(kind.title)").font(.headline).accessibilityAddTraits(.isHeader)
                    if let site = selected.site {
                        MusicPagedGrid(key: key, site: site, announcesFirstPage: true) { page in
                            try await session.catalog.searchPage(query, site: site, kind: kind, query: CatalogQuery(page: page))
                        }.id(key)
                    } else {
                        AggregateResultsArea(query: query, kind: kind).id(key)
                    }
                }
            }.padding()
        }.navigationTitle("搜索")
            .searchable(text: $draft, prompt: "歌曲、专辑或艺人")
            .onSubmit(of: .search) { submit(draft) }
            .onChange(of: draft) { if $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { query = "" } }
            .miniPlayerInset()
    }
    private var resultKindPicker: some View {
        Picker("结果类别", selection: $kind) {
            ForEach(AggregateSearchModel.searchKinds, id: \.self) { Text($0.title).tag($0) }
        }.frame(minHeight: 44)
    }
    private func wordGrid(_ words: [String]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: size.isAccessibilityCategory ? 1 : 2)) {
            ForEach(Array(words.enumerated()), id: \.offset) { _, word in
                Button { submit(word) } label: { Text(word).frame(minHeight: 44).frame(maxWidth: .infinity, alignment: .leading) }
            }
        }
    }
}

/// 聚合与单站共用结果行；失败和重试仍按站点保留。
private struct AggregateResultsArea: View {
    @EnvironmentObject var session: MusicSession
    let query: String
    let kind: CatalogKind
    @StateObject private var model = AggregateSearchModel()
    @State private var work: Task<Void, Never>?

    private var key: String { "aggregate:\(kind.rawValue):\(query)" }
    /// 分区取数：与单站搜索同一 searchPage/CatalogQuery 路径（缓存与分页语义一致）。
    private var partitionFetch: @Sendable (MusicSite, Int) async throws -> CatalogPage {
        let catalog = session.catalog
        return { site, page in
            try await catalog.searchPage(query, site: site, kind: kind,
                                         query: CatalogQuery(page: page))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            MusicCatalogGrid(items: model.items, loadMore: loadMore)
            if model.busy { ProgressView("正在载入") }
            ForEach(model.failedPartitions) { partition in
                VStack(alignment: .leading, spacing: 8) {
                    Text(partition.site.title).font(.headline).accessibilityAddTraits(.isHeader)
                    MusicAppleCatalogAccess(site: partition.site, onAuthorized: { next([partition.site]) }) {
                        if let failure = partition.pager.failure { Text(failure).foregroundStyle(.secondary) }
                        Button("重试本页") { next([partition.site]) }
                            .frame(minHeight: 44)
                            .disabled(model.busy)
                            .accessibilityLabel(AggregatePartitionA11y.retryTitle(partition.site))
                    }
                }
            }
            if !model.busy && model.failedPartitions.isEmpty && model.nextSites.isEmpty {
                if model.items.isEmpty { Text("没有找到结果").foregroundStyle(.secondary) }
                else { Text("已加载全部可用内容").font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .task(id: key) {
            if model.queryKey != key { model.reset(for: key, kind: kind) }
            let pending = model.pendingSites()
            guard !pending.isEmpty else { return }
            let fetch = partitionFetch
            await model.load(sites: pending, fetch)
            guard !Task.isCancelled else { return }
            SystemAccessibilityAnnouncer().announce(model.outcomeAnnouncement())
        }
        .onDisappear { work?.cancel() }
    }
    private var loadMore: (() -> Void)? {
        guard work == nil, !model.busy, model.queryKey == key, !model.nextSites.isEmpty,
              model.pendingSites().isEmpty else { return nil }
        return { next(model.nextSites) }
    }
    private func next(_ sites: [MusicSite]) {
        guard work == nil, !model.busy else { return }
        let fetch = partitionFetch
        work = Task {
            defer { work = nil }
            await model.load(sites: sites, fetch)
            guard !Task.isCancelled else { return }
            SystemAccessibilityAnnouncer().announce(model.outcomeAnnouncement())
        }
    }
}

/// internal（T8）：专辑页艺人名跳转复用本页 artist 分支路由（只读复用，不建新艺人页）。
struct CatalogDetailScreen: View {
    @EnvironmentObject var session: MusicSession
    let item: CatalogItem
    var body: some View {
        MusicAppleCatalogAccess(site: item.site) {
            if item.site == .am, item.kind != .board {
                MusicLoadView(key: "detail:\(item.id):\(item.fields["storefront"] ?? "")", load: {
                    try await session.catalog.detail(item)
                }) { detail in
                    detailContent(detail)
                }
            } else {
                detailContent(item)
            }
        }
    }

    @ViewBuilder private func detailContent(_ item: CatalogItem) -> some View {
        if item.kind == .album {
            MusicAlbumDetailScreen(albums: session.albums, library: session.library, album: item)
        } else {
            catalogDetail(item)
        }
    }

    private func catalogDetail(_ item: CatalogItem) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    MusicArtwork(item: item, size: 72)
                    VStack(alignment: .leading) {
                        Text(item.title).font(.headline)
                        Text(item.site.title + " · " + item.kind.title).foregroundStyle(.secondary)
                    }
                }.accessibilityElement(children: .combine)
                .modifier(MusicPlaylistCloneAction(item: item, catalog: session.catalog, store: session.library))
                Text("歌曲").font(.headline).accessibilityAddTraits(.isHeader)
                MusicPagedGrid(key: item.id) { page in
                    try await session.catalog.tracksPage(item, query: CatalogQuery(page: page))
                }
            }.padding()
        }.navigationTitle(item.title).navigationBarTitleDisplayMode(.inline)
            .miniPlayerInset()
    }
}

struct MusicResultRow: View {
    @EnvironmentObject private var preferences: MusicPreferences
    @EnvironmentObject var session: MusicSession
    @Environment(\.sizeCategory) private var size
    let item: CatalogItem
    let siblings: [CatalogItem]
    var body: some View {
        if item.kind == .song {
            HStack(alignment: .center, spacing: 8) {
                Button { session.play(item, in: siblings) } label: {
                    HStack(spacing: 12) {
                        if !size.isAccessibilityCategory {
                            MusicArtwork(item: item, cachedFile: session.library.artworkLocation(for: item), size: 52)
                        }
                        metadata
                    }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                    .buttonStyle(.plain)
                    .accessibilityLabel([item.title, item.subtitle, preferences.showAlbum ? item.album : "",
                                         preferences.showDuration ? item.fields["interval"] ?? "" : ""].filter { !$0.isEmpty }.joined(separator: "，"))
                    .accessibilityHint("播放歌曲")
                    .musicSongActions(item, library: session.library) { session.play(item, in: siblings) }
            }
            .accessibilityElement(children: .contain)
        } else {
            NavigationLink { CatalogDetailScreen(item: item) } label: { details }
                .modifier(MusicPlaylistCloneAction(item: item, catalog: session.catalog, store: session.library))
        }
    }
    @ViewBuilder
    private var details: some View {
        if size.isAccessibilityCategory {
            HStack(alignment: .top, spacing: 12) {
                MusicArtwork(item: item, size: 64)
                metadata
            }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        } else {
            VStack(alignment: .leading, spacing: 8) {
                MusicArtwork(item: item, size: nil)
                metadata
            }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
    }
    private var metadata: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.title).font(.body).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
            if !item.subtitle.isEmpty {
                Text(item.subtitle).font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if item.kind == .song && preferences.showAlbum && !item.album.isEmpty {
                Text(item.album).font(.caption).foregroundStyle(.secondary)
            }
            if item.kind == .song && preferences.showDuration, let duration = item.fields["interval"], !duration.isEmpty {
                Text(duration).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif
