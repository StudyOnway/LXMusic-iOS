import Foundation
#if canImport(UIKit)
import SwiftUI
import UIKit
#endif

// MARK: 纯展示逻辑（Foundation-only，Linux 可测）

/// 专辑逐曲状态的进度摘要：资料库专辑分区、专辑页共用同一套数字与文案
/// （可见文本与 VoiceOver 读法一致；文案走「添加到资料库」新词，FR-016）。
struct MusicAlbumProgress: Equatable, Sendable {
    let total: Int
    let downloaded: Int
    let failed: Int

    init(_ tracks: [MusicAlbumTrack]) {
        total = tracks.count
        downloaded = tracks.filter { $0.state == .downloaded }.count
        failed = tracks.filter { $0.state == .failed }.count
    }

    /// 进度条用的 0...1 比例；无曲目时为 0。
    var fraction: Double { total == 0 ? 0 : Double(downloaded) / Double(total) }

    /// 全部曲目都已下载。
    var isComplete: Bool { total > 0 && downloaded == total }

    /// 还有曲目待下载或失败（需要「继续添加」入口）。
    var needsDownload: Bool { total > 0 && downloaded < total }

    /// 统计行文案；失败数非零时单独点出。
    var summary: String {
        if total == 0 { return "还没有曲目" }
        if failed > 0 { return "已添加 \(downloaded)/\(total) 首，\(failed) 首失败" }
        return "已添加 \(downloaded)/\(total) 首"
    }
}

extension MusicAlbumRecord {
    /// 由专辑记录重建目录条目：资料库专辑页「继续添加」时再次调用
    /// addAlbumToLibrary 的入参；id 恒等于记录 id，续传靠它对齐既有记录。
    var catalogItem: CatalogItem {
        CatalogItem(site: site, kind: .album, key: key, title: title, subtitle: artist, artwork: artwork,
                    fields: tracks.first?.item.fields.filter { $0.key == "storefront" } ?? [:])
    }
}

// MARK: 艺人跳转决策（FR-020/AC-023）

/// 专辑页艺人名点击的去向决策：fields 携带歌手 ID 的平台直接构造 artist CatalogItem
/// （直达艺人详情页）；只有歌手名的返回 nil（调用方按名发起艺人分类搜索进艺人详情页）。
/// 歌手 ID 字段约定：`artistId` / `singerId`（解析器按平台写入；当前五站曲目 fields
/// 均未携带，两分支对任一键名宽容，空白值视同缺失）。
enum MusicAlbumArtistRoute {
    static let idFieldKeys = ["artistId", "singerId"]

    /// 决策纯函数：输入曲目/专辑条目的 fields、站点与艺人名；输出 artist CatalogItem 或 nil。
    static func decide(fields: [String: String], site: MusicSite, artistName: String) -> CatalogItem? {
        guard !artistName.isEmpty else { return nil }
        let id = idFieldKeys.lazy.compactMap { fields[$0] }.first { !$0.isEmpty }
        guard let id else { return nil }
        return CatalogItem(site: site, kind: .artist, key: id, title: artistName,
                           fields: fields.filter { $0.key == "storefront" })
    }
}

// MARK: ••• 菜单条目映射（FR-019/AC-022）

/// 专辑页右上 ••• 菜单的动作：顺序即菜单顺序；标题全部走 DownloadCopyMap 新词。
enum MusicAlbumMenuAction: Hashable {
    case add      // 添加到资料库（未整张添加）
    case resume   // 继续添加（进行中或未完成）
    case share    // 共享专辑（FR-011 口令）
    case remove   // 移除（红色 + 确认弹窗级联删除）

    var title: String {
        switch self {
        case .add: "添加到资料库"
        case .resume: DownloadCopyMap.pairs["继续下载"] ?? "继续添加"
        case .share: "共享专辑"
        case .remove: "移除"
        }
    }

    /// 状态→条目映射：下载进行中只留共享（移除/续传沿用旧页规则，进度行接管）；
    /// 未入库=添加+共享；已入库未完成=继续添加+共享+移除；已完备=共享+移除。
    static func menuActions(hasRecord: Bool, isComplete: Bool, downloading: Bool) -> [MusicAlbumMenuAction] {
        if downloading { return [.share] }
        guard hasRecord else { return [.add, .share] }
        return isComplete ? [.share, .remove] : [.resume, .share, .remove]
    }
}

// MARK: 信息行占位渲染（FR-018；数据供给是 T9）

/// 专辑页信息行「出版年份 • 最高音质徽标」：本任务只定占位渲染，年份与音质由 T9
/// 供给（可空字段渲染，无数据显示为空）。
enum MusicAlbumInfoLine {
    static func text(year: String?, quality: String?) -> String {
        [year, quality].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " • ")
    }
}

// MARK: 逐曲状态文案（两个专辑页共用；文案走 DownloadCopyMap 新词）

/// 单曲状态徽标文案；整张添加进行中的当前曲目优先显示「正在添加」。
func albumTrackStateText(_ track: MusicAlbumTrack,
                         downloadingAlbumID: String?,
                         downloadingTrackID: String?,
                         albumID: String) -> String? {
    if downloadingAlbumID == albumID, downloadingTrackID == track.id { return "正在添加" }
    switch track.state {
    case .downloaded: return DownloadCopyMap.pairs["已下载"]
    case .pending: return DownloadCopyMap.pairs["待下载"]
    case .failed: return DownloadCopyMap.pairs["下载失败"]
    }
}

#if canImport(UIKit)

// MARK: 封面视图（缓存封面离线可见，AC-012）

/// 专辑封面：优先读本地缓存文件（离线可见），否则在线加载，无图时占位。
/// 与 MusicArtwork 同一份「显示封面」偏好；对 VoiceOver 隐藏（信息由文字承担）。
struct MusicAlbumCoverView: View {
    var artwork: URL?
    var cachedFile: URL? = nil
    var size: CGFloat? = nil
    @AppStorage("music.showArtwork") private var showArtwork = true

    var body: some View {
        Color(uiColor: .secondarySystemFill).aspectRatio(1, contentMode: .fit).overlay {
            ZStack {
                Image(systemName: "music.note").foregroundStyle(.secondary)
                if showArtwork {
                    if let cachedFile {
                        MusicCachedArtwork(localURL: cachedFile, fallbackURL: artwork,
                                           maxPixelSize: size.map { Int($0 * 3) } ?? 1024)
                    } else {
                        MusicRemoteArtwork(artwork: artwork)
                    }
                }
            }
        }.frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: 6)).accessibilityHidden(true)
    }
}

// MARK: 添加进度（两个专辑页共用）

/// 整张添加/续传的进度行：分数进度条 + 当前曲目名；合并为单个 VoiceOver 元素，
/// 下载中每次曲目切换只重读这一行。
@available(iOS 15, *)
@MainActor
struct MusicAlbumDownloadProgress: View {
    let progress: MusicAlbumProgress
    let currentTitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: progress.fraction)
            Text(DownloadCopyMap.progress(added: progress.downloaded, total: progress.total)).font(.footnote)
            if let currentTitle {
                Text("正在添加：\(currentTitle)").font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("正在添加专辑：已添加 \(progress.downloaded) 首，共 \(progress.total) 首")
    }
}

// MARK: 专辑页头部（FR-018/AC-021：大封面居中→专辑名→可点艺人→信息行→站点）

/// Apple Music 版式头部：封面约屏宽 60% 居中，专辑名大标题居中，艺人名居中可点
/// （点击去向由父视图的艺人路由处理），信息行按数据有无降级。
@available(iOS 15, *)
@MainActor
struct MusicAlbumHeader: View {
    let title: String
    let artist: String
    let siteTitle: String
    let coverWidth: CGFloat
    let artwork: URL?
    let cachedFile: URL?
    /// T9 供给：出版年份与最高音质徽标；本任务占位渲染（传 nil 即不显示）。
    var year: String? = nil
    var quality: String? = nil
    /// 艺人名点击；artist 为空时调用方传 nil（名字缺失不可点）。
    let openArtist: (() -> Void)?
    var removeAlbum: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 6) {
            MusicAlbumCoverView(artwork: artwork, cachedFile: cachedFile, size: coverWidth)
            let heading = Text(title).font(.title2.bold()).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let removeAlbum {
                heading.accessibilityAction(named: "移除专辑", removeAlbum)
                    .contextMenu { Button("移除专辑", role: .destructive, action: removeAlbum) }
            } else { heading }
            if !artist.isEmpty {
                if let openArtist {
                    Button(action: openArtist) {
                        Text(artist).font(.subheadline).foregroundStyle(.tint)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }.frame(minHeight: 44)
                        .accessibilityLabel("艺人：\(artist)")
                        .accessibilityHint("查看艺人歌曲")
                } else {
                    Text(artist).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            let info = MusicAlbumInfoLine.text(year: year, quality: quality)
            if !info.isEmpty {
                Text(info).font(.caption).foregroundStyle(.secondary)
            }
            Text("\(siteTitle) · 专辑").font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: 实心播放药丸组（FR-023/AC-025，在线页专用）

/// 「播放」=整张曲目为队列从第 1 首连播；「随机播放」=切随机模式后从随机起点连播。
/// 复用 session.play(_:in:) 与既有播放模式，不重写推进。
@available(iOS 15, *)
@MainActor
struct MusicAlbumPlayPills: View {
    @EnvironmentObject private var session: MusicSession
    let title: String
    let tracks: [CatalogItem]

    var body: some View {
        AdaptiveActionStack(spacing: 12) {
            Button { play(from: 0) } label: {
                Label("播放", systemImage: "play.fill").frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(tracks.isEmpty)
            .accessibilityLabel("播放专辑《\(title)》")
            .accessibilityHint("以整张专辑曲目为队列播放")

            Button { playRandom() } label: {
                Label("随机播放", systemImage: "shuffle").frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(tracks.isEmpty)
            .accessibilityLabel("随机播放专辑《\(title)》")
            .accessibilityHint("随机顺序播放整张专辑")
        }
    }

    private func play(from index: Int) {
        guard tracks.indices.contains(index) else { return }
        session.play(tracks[index], in: tracks)
    }

    /// 随机起点取最简：先切随机模式（记忆非随机模式），再从随机索引起播。
    private func playRandom() {
        guard !tracks.isEmpty else { return }
        session.setShuffle(true)
        play(from: Int.random(in: tracks.indices))
    }
}

// MARK: 编号曲目行（FR-018：序号/封面/歌名/艺人/时长/状态徽标；两页共用）

/// 曲目行：封面本地文件优先（T7 artworkLocation，离线可见），失败行附可见重试键
/// 与同名具名动作（仓库惯例）；点按只播放绝不触发下载（BR-004）。
@available(iOS 15, *)
@MainActor
struct MusicAlbumTrackRow: View {
    @EnvironmentObject private var session: MusicSession
    @Environment(\.sizeCategory) private var size
    let item: CatalogItem
    let index: Int
    let state: String?
    let artworkFile: URL?
    let showDuration: Bool
    let play: () -> Void
    let retry: () -> Void

    private var failed: Bool { state == DownloadCopyMap.pairs["下载失败"] }
    private var retryTitle: String { DownloadCopyMap.pairs["重试下载"] ?? "重试添加" }

    var body: some View {
        let label = [item.title, item.subtitle,
                     showDuration ? item.fields["interval"] ?? "" : ""]
            .filter { !$0.isEmpty }.joined(separator: "，")
        let content = HStack(spacing: 4) {
            Button(action: play) {
                HStack(spacing: 12) {
                    Text("\(index + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(minWidth: 20, alignment: .trailing).accessibilityHidden(true)
                    if !size.isAccessibilityCategory {
                        MusicArtwork(item: item, cachedFile: artworkFile, size: 40)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).font(.body).foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        if !item.subtitle.isEmpty { Text(item.subtitle).font(.subheadline).foregroundStyle(.secondary) }
                        if showDuration, let duration = item.fields["interval"], !duration.isEmpty {
                            Text(duration).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        }
                        if let state { Text(state).font(.caption).foregroundStyle(failed ? Color.primary : Color.secondary) }
                    }
                    Spacer(minLength: 0)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel(label)
                .accessibilityValue(state ?? "")
                .accessibilityHint("播放歌曲")
                .musicSongActions(item, library: session.library, play: play)
            if failed {
                Button(action: retry) {
                    Image(systemName: "arrow.clockwise").frame(minWidth: 44, minHeight: 44)
                }.accessibilityLabel("\(retryTitle)：\(item.title)")
            }
        }
        // VoiceOver 具名动作与可见重试键同名（仓库惯例）。
        Group {
            if failed { content.accessibilityAction(named: retryTitle) { retry() } }
            else { content }
        }
    }
}

// MARK: 在线专辑详情页（FR-018/019/020/023，AC-011/BR-004）

/// 在线专辑详情页（Apple Music 版式）：打开页面、浏览曲目、点按播放都绝不触发下载；
/// 整张添加/续传/共享/移除收进右上 ••• 菜单。已入库时展示逐曲状态与添加进度。
@available(iOS 15, *)
@MainActor
struct MusicAlbumDetailScreen: View {
    @EnvironmentObject private var session: MusicSession
    @EnvironmentObject private var preferences: MusicPreferences
    @ObservedObject var albums: MusicAlbumStore
    @ObservedObject var library: MusicLibraryStore
    let album: CatalogItem

    @State private var tracks: [CatalogItem] = []
    @State private var tracksLoaded = false
    @State private var loadFailure: String?
    @State private var confirmRemoval = false
    @State private var actionError: String?
    /// 艺人详情页路由（FR-020）：后台隐藏 NavigationLink，决策见 MusicAlbumArtistRoute。
    @State private var artistRoute: CatalogItem?
    /// 出版年份（T9，BR-005 尽力而为）：打开页面后台取一次，失败静默不显示该片段。
    @State private var publishYear: String?

    private var record: MusicAlbumRecord? { library.albumRecord(id: album.id) }
    private var downloading: Bool { albums.isDownloading(album.id) }
    private var progress: MusicAlbumProgress { MusicAlbumProgress(record?.tracks ?? []) }
    /// 专辑最高音质徽标（T9）：整张曲目 LX types 取最高档；曲目未载入/全无档不显示。
    private var albumQuality: String? { MusicAlbumQuality.highest(across: tracks) }
    private var menuActions: [MusicAlbumMenuAction] {
        MusicAlbumMenuAction.menuActions(hasRecord: record != nil, isComplete: progress.isComplete,
                                         downloading: downloading)
    }
    private var currentTrackTitle: String? {
        guard let id = albums.downloadingTrackID else { return nil }
        if let item = tracks.first(where: { $0.id == id }) { return item.title }
        return record?.tracks.first(where: { $0.item.id == id })?.item.title
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                LazyVStack(spacing: 16) {
                    MusicAlbumHeader(title: album.title, artist: album.subtitle,
                                     siteTitle: album.site.title,
                                     coverWidth: proxy.size.width * 0.6,
                                     artwork: album.artwork,
                                     cachedFile: albums.albumCoverLocation(album.id),
                                     year: publishYear,
                                     quality: albumQuality,
                                     openArtist: album.subtitle.isEmpty ? nil : {
                                         openArtist(fields: album.fields, site: album.site, name: album.subtitle)
                                     })
                    if downloading {
                        MusicAlbumDownloadProgress(progress: progress, currentTitle: currentTrackTitle)
                    }
                    if let actionError {
                        Text(actionError).font(.footnote).foregroundStyle(.secondary)
                    }
                    if !downloading, progress.failed > 0 {
                        Text(DownloadCopyMap.failureSummary(progress.failed))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    MusicAlbumPlayPills(title: album.title, tracks: tracks)
                    Text("歌曲").font(.headline).accessibilityAddTraits(.isHeader)
                    trackList
                }.padding()
            }
        }
        .navigationTitle(album.title).navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .navigationBarTrailing) { overflowMenu } }
        .background(artistLink)
        .task(id: album.id) { await loadTracks() }
        .task(id: album.id) { await loadPublishYear() }
        .confirmationDialog("移除专辑《\(album.title)》？", isPresented: $confirmRemoval, titleVisibility: .visible) {
            Button("移除专辑", role: .destructive) { removeAlbum() }
            Button("取消", role: .cancel) {}
        } message: { Text("将从资料库移除这张专辑及其已添加的全部音频文件。") }
        .miniPlayerInset()
    }

    // MARK: ••• 菜单（FR-019/AC-022）

    @ViewBuilder private var overflowMenu: some View {
        Menu {
            if album.site == .am && preferences.officialAppleMusic {
                Button { session.openAppleMusicForDownload(album) } label: { Label("前往 Apple Music 下载", systemImage: "arrow.down.circle") }
            }
            ForEach(menuActions, id: \.self) { action in
                switch action {
                case .add:
                    if album.site != .am || !preferences.officialAppleMusic {
                        Button { addTracks() } label: { Label(action.title, systemImage: "plus.circle") }
                            .disabled(tracks.isEmpty)
                    }
                case .resume:
                    Button { addTracks() } label: { Label(album.site == .am ? "通过音源继续添加" : action.title, systemImage: "arrow.down.circle") }
                case .share:
                    Button { session.shareAlbum(album) } label: { Label(action.title, systemImage: "square.and.arrow.up") }
                case .remove:
                    Button(role: .destructive) { confirmRemoval = true } label: { Label(action.title, systemImage: "trash") }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44)
        }.accessibilityLabel("更多选项")
    }

    // MARK: 艺人跳转（FR-020/AC-023）

    /// 后台隐藏 NavigationLink（惯例同 MusicScriptManagerView）：路由态由 openArtist 写入。
    private var artistLink: some View {
        NavigationLink(isActive: Binding(get: { artistRoute != nil }, set: { if !$0 { artistRoute = nil } })) {
            if let artistRoute { CatalogDetailScreen(item: artistRoute) }
        } label: { EmptyView() }.accessibilityHidden(true)
    }

    /// 决策纯函数命中歌手 ID → 直达；否则按名发起艺人分类搜索，取首个艺人结果进详情页。
    private func openArtist(fields: [String: String], site: MusicSite, name: String) {
        if let direct = MusicAlbumArtistRoute.decide(fields: fields, site: site, artistName: name) {
            artistRoute = direct
            return
        }
        Task {
            do {
                let results = try await session.catalog.search(name, site: site, kind: .artist)
                if let hit = results.first(where: { $0.kind == .artist && !$0.key.isEmpty }) {
                    artistRoute = hit
                } else {
                    SystemAccessibilityAnnouncer().announce("未找到艺人：\(name)")
                }
            } catch {
                SystemAccessibilityAnnouncer().announce("搜索艺人失败：\(error.localizedDescription)")
            }
        }
    }

    /// 专辑发行年份（T9）：打开页面后台取一次（AlbumInfoClient，咪咕不接）；
    /// 失败/无数据静默降级为 nil，信息行相应片段缺席，绝不阻塞页面（BR-005）。
    private func loadPublishYear() async {
        if let year = MusicAlbumYear.parse(album.fields["publishTime"] ?? "") {
            publishYear = year
            return
        }
        publishYear = await AlbumInfoClient().publishYear(site: album.site, key: album.key)
    }

    // MARK: 曲目列表

    @ViewBuilder private var trackList: some View {
        let locations = library.fileLocations
        let states = Dictionary((record?.tracks ?? []).map { ($0.item.id, $0) },
                                uniquingKeysWith: { current, _ in current })
        ForEach(Array(tracks.enumerated()), id: \.element.id) { index, item in
            MusicAlbumTrackRow(item: item, index: index, state: states[item.id].flatMap {
                albumTrackStateText($0, downloadingAlbumID: downloading ? album.id : nil,
                                   downloadingTrackID: albums.downloadingTrackID, albumID: album.id)
            },
                               artworkFile: locations[item.id]?.artwork,
                               showDuration: preferences.showDuration,
                               play: { session.play(item, in: tracks) },
                               retry: { retryTrack(item) })
        }
        if let failure = loadFailure {
            VStack(alignment: .leading, spacing: 8) {
                Text("载入失败：\(failure)").foregroundStyle(.secondary)
                Button("重试") { Task { await loadTracks() } }.frame(minHeight: 44)
            }
        } else if !tracksLoaded {
            ProgressView("正在载入")
        } else if tracks.isEmpty {
            Text("没有找到曲目").foregroundStyle(.secondary)
        }
    }

    // MARK: 动作

    /// 显式添加/续传（BR-004/FR-024）：已入库曲目由 store 跳过，只补待添加与失败的。
    /// 完成后按结果播报（VoiceOver）。
    private func addTracks() {
        let items = record?.tracks.map(\.item) ?? tracks
        guard !items.isEmpty else { return }
        Task {
            do {
                try await albums.addAlbumToLibrary(album, tracks: items)
                let result = MusicAlbumProgress(library.albumRecord(id: album.id)?.tracks ?? [])
                if result.failed > 0 {
                    SystemAccessibilityAnnouncer().announce("专辑添加完成：\(result.downloaded)/\(result.total) 首成功，\(result.failed) 首失败，可单独重试")
                } else if result.isComplete {
                    SystemAccessibilityAnnouncer().announce("已添加专辑：\(album.title)")
                }
            } catch {
                actionError = error.localizedDescription
                SystemAccessibilityAnnouncer().announce("添加专辑失败：\(error.localizedDescription)")
            }
        }
    }

    /// 单首重试（FR-023）：store 在整张下载进行中会静默跳过，按落地状态播报。
    private func retryTrack(_ item: CatalogItem) {
        Task {
            do { try await albums.retryAlbumTrack(album.id, track: item) } catch {
                SystemAccessibilityAnnouncer().announce("\(DownloadCopyMap.pairs["重试下载"] ?? "重试添加")失败：\(item.title)，\(error.localizedDescription)")
                return
            }
            if library.albumRecord(id: album.id)?.tracks.first(where: { $0.item.id == item.id })?.state == .downloaded {
                SystemAccessibilityAnnouncer().announce("已添加：\(item.title)")
            }
        }
    }

    /// 整张移除（AC-016）：级联删除曲目文件、资料库条目与封面由 store 完成。
    private func removeAlbum() {
        do {
            try albums.removeAlbum(album.id)
            SystemAccessibilityAnnouncer().announce("已移除专辑：\(album.title)")
        } catch {
            actionError = error.localizedDescription
            SystemAccessibilityAnnouncer().announce("移除专辑失败：\(error.localizedDescription)")
        }
    }

    /// 加载全部曲目（分页拉完为止；页面去重、有上限防环）。加载中逐页上屏，
    /// 失败保留已载入部分并给出重试入口。加载本身不触发任何下载。
    private func loadTracks() async {
        loadFailure = nil
        tracksLoaded = false
        var collected: [CatalogItem] = []
        var seen = Set<String>()
        var page = 1
        while page <= 40 {
            do {
                let result = try await session.catalog.tracksPage(album, query: CatalogQuery(page: page))
                try Task.checkCancellation()
                var added = 0
                for item in result.items where seen.insert(item.id).inserted {
                    collected.append(item); added += 1
                }
                tracks = collected
                if added == 0 || !result.hasMore { break }
                page += 1
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                loadFailure = error.localizedDescription
                SystemAccessibilityAnnouncer().announce("载入专辑曲目失败：\(loadFailure!)")
                return
            }
        }
        tracksLoaded = true
    }
}

// MARK: 资料库专辑页（AC-012/AC-016，Apple Music 版式）

/// 资料库专辑页：与在线页同版式（大封面/居中标题/可点艺人/信息行/编号曲目行封面）；
/// 标题提供移除动作，未完成专辑提供继续添加按钮；移除保留确认弹窗。
@available(iOS 15, *)
@MainActor
struct MusicLibraryAlbumScreen: View {
    @EnvironmentObject private var session: MusicSession
    @EnvironmentObject private var preferences: MusicPreferences
    @ObservedObject var library: MusicLibraryStore
    @ObservedObject var albums: MusicAlbumStore
    let albumID: String
    let play: (CatalogItem, [CatalogItem]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirmRemoval = false
    @State private var actionError: String?
    @State private var artistRoute: CatalogItem?
    /// 出版年份（T9，BR-005 尽力而为）：打开页面后台取一次，失败静默不显示该片段。
    @State private var publishYear: String?

    private var record: MusicAlbumRecord? { library.albumRecord(id: albumID) }
    private var downloading: Bool { albums.isDownloading(albumID) }
    private var progress: MusicAlbumProgress { MusicAlbumProgress(record?.tracks ?? []) }
    /// 专辑最高音质徽标（T9）：整张已入库曲目 LX types 取最高档；全无档不显示。
    private var albumQuality: String? { MusicAlbumQuality.highest(across: record?.tracks.map(\.item) ?? []) }
    private var currentTrackTitle: String? {
        guard let id = albums.downloadingTrackID else { return nil }
        return record?.tracks.first(where: { $0.item.id == id })?.item.title
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                if let record {
                    let locations = library.fileLocations
                    LazyVStack(spacing: 16) {
                        MusicAlbumHeader(title: record.title, artist: record.artist,
                                         siteTitle: record.site.title,
                                         coverWidth: proxy.size.width * 0.6,
                                         artwork: record.artwork,
                                         cachedFile: albums.albumCoverLocation(record.id),
                                         year: publishYear,
                                         quality: albumQuality,
                                         openArtist: record.artist.isEmpty ? nil : {
                                             openArtist(record)
                                         }, removeAlbum: { confirmRemoval = true })
                        if !downloading, progress.needsDownload {
                            Button("继续添加") { resumeDownload() }
                        }
                        if downloading {
                            MusicAlbumDownloadProgress(progress: progress, currentTitle: currentTrackTitle)
                        }
                        if let actionError {
                            Text(actionError).font(.footnote).foregroundStyle(.secondary)
                        }
                        if !downloading, progress.failed > 0 {
                            Text(DownloadCopyMap.failureSummary(progress.failed))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Text("歌曲").font(.headline).accessibilityAddTraits(.isHeader)
                        ForEach(Array(record.tracks.enumerated()), id: \.element.id) { index, track in
                            MusicAlbumTrackRow(item: track.item, index: index,
                                               state: albumTrackStateText(track, downloadingAlbumID: downloading ? albumID : nil,
                                                                          downloadingTrackID: albums.downloadingTrackID, albumID: albumID),
                                               artworkFile: locations[track.item.id]?.artwork,
                                               showDuration: preferences.showDuration,
                                               play: {
                                                   // 播放只读本地/在线流播，绝不触发下载（BR-004）。
                                                   play(track.item, record.tracks.map(\.item))
                                               },
                                               retry: { retryTrack(track.item) })
                        }
                    }.padding()
                }
            }
        }
        .navigationTitle(record?.title ?? "专辑").navigationBarTitleDisplayMode(.inline)
        .background(artistLink)
        .task(id: albumID) { await loadPublishYear() }
        .confirmationDialog("移除专辑《\(record?.title ?? "")》？", isPresented: $confirmRemoval, titleVisibility: .visible) {
            Button("移除专辑", role: .destructive) { removeAlbum() }
            Button("取消", role: .cancel) {}
        } message: { Text("将从资料库移除这张专辑及其已添加的全部音频文件。") }
        .miniPlayerInset()
    }

    // MARK: 艺人跳转（FR-020）：决策输入取首条曲目 fields（记录不存 fields）

    private var artistLink: some View {
        NavigationLink(isActive: Binding(get: { artistRoute != nil }, set: { if !$0 { artistRoute = nil } })) {
            if let artistRoute { CatalogDetailScreen(item: artistRoute) }
        } label: { EmptyView() }.accessibilityHidden(true)
    }

    private func openArtist(_ record: MusicAlbumRecord) {
        openArtist(fields: record.tracks.first?.item.fields ?? [:],
                   site: record.site, name: record.artist)
    }

    private func openArtist(fields: [String: String], site: MusicSite, name: String) {
        if let direct = MusicAlbumArtistRoute.decide(fields: fields, site: site, artistName: name) {
            artistRoute = direct
            return
        }
        Task {
            do {
                let results = try await session.catalog.search(name, site: site, kind: .artist)
                if let hit = results.first(where: { $0.kind == .artist && !$0.key.isEmpty }) {
                    artistRoute = hit
                } else {
                    SystemAccessibilityAnnouncer().announce("未找到艺人：\(name)")
                }
            } catch {
                SystemAccessibilityAnnouncer().announce("搜索艺人失败：\(error.localizedDescription)")
            }
        }
    }

    // MARK: 动作

    /// 专辑发行年份（T9）：打开页面后台取一次（AlbumInfoClient，咪咕不接）；
    /// 失败/无数据静默降级为 nil，信息行相应片段缺席，绝不阻塞页面（BR-005）。
    private func loadPublishYear() async {
        guard let record else { return }
        publishYear = await AlbumInfoClient().publishYear(site: record.site, key: record.key)
    }

    /// 断点续传（FR-024）：由记录重建专辑条目再次入队；已下载曲目由 store 跳过。
    private func resumeDownload() {
        guard let record else { return }
        Task {
            do {
                try await albums.addAlbumToLibrary(record.catalogItem, tracks: record.tracks.map(\.item))
                let result = MusicAlbumProgress(library.albumRecord(id: albumID)?.tracks ?? [])
                if result.failed > 0 {
                    SystemAccessibilityAnnouncer().announce("专辑添加完成：\(result.downloaded)/\(result.total) 首成功，\(result.failed) 首失败，可单独重试")
                } else if result.isComplete {
                    SystemAccessibilityAnnouncer().announce("已添加专辑：\(record.title)")
                }
            } catch {
                actionError = error.localizedDescription
                SystemAccessibilityAnnouncer().announce("添加专辑失败：\(error.localizedDescription)")
            }
        }
    }

    private func retryTrack(_ item: CatalogItem) {
        Task {
            do { try await albums.retryAlbumTrack(albumID, track: item) } catch {
                SystemAccessibilityAnnouncer().announce("\(DownloadCopyMap.pairs["重试下载"] ?? "重试添加")失败：\(item.title)，\(error.localizedDescription)")
                return
            }
            if library.albumRecord(id: albumID)?.tracks.first(where: { $0.item.id == item.id })?.state == .downloaded {
                SystemAccessibilityAnnouncer().announce("已添加：\(item.title)")
            }
        }
    }

    private func removeAlbum() {
        let title = record?.title ?? ""
        do {
            try albums.removeAlbum(albumID)
            dismiss()
            SystemAccessibilityAnnouncer().announce("已移除专辑：\(title)")
        } catch {
            actionError = error.localizedDescription
            SystemAccessibilityAnnouncer().announce("移除专辑失败：\(error.localizedDescription)")
        }
    }
}

// MARK: 资料库「专辑」分区（AC-012）

/// 资料库最上层的「专辑」分区：封面网格（缓存封面离线可见），点进专辑页。
@available(iOS 15, *)
@MainActor
struct MusicLibraryAlbumsSection: View {
    @ObservedObject var store: MusicLibraryStore
    @ObservedObject var albums: MusicAlbumStore
    let play: (CatalogItem, [CatalogItem]) -> Void
    @Environment(\.sizeCategory) private var size
    @State private var removing: MusicAlbumRecord?
    @State private var confirmRemoval = false
    @State private var failure: String?
    @AccessibilityFocusState private var focusedAlbum: String?

    var body: some View {
        Section("专辑") {
            let records = store.albumRecords
            if records.isEmpty {
                Text("还没有专辑").foregroundColor(.secondary)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .top),
                                        count: size.isAccessibilityCategory ? 1 : 2),
                          alignment: .leading, spacing: 20) {
                    ForEach(records) { record in cell(record) }
                }
                .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
            }
        }
        .confirmationDialog("移除专辑《\(removing?.title ?? "")》？", isPresented: $confirmRemoval, titleVisibility: .visible) {
            Button("移除专辑", role: .destructive) {
                guard let record = removing else { return }
                do {
                    try albums.removeAlbum(record.id)
                    focusedAlbum = store.albumRecords.first?.id
                    SystemAccessibilityAnnouncer().announce("已移除专辑：\(record.title)")
                } catch { failure = error.localizedDescription }
                removing = nil
            }
            Button("取消", role: .cancel) { focusedAlbum = removing?.id; removing = nil }
        } message: { Text("将从资料库移除这张专辑及其已添加的全部音频文件。") }
        .musicPlaylistError($failure)
    }

    private func cell(_ record: MusicAlbumRecord) -> some View {
        let progress = MusicAlbumProgress(record.tracks)
        return NavigationLink {
            MusicLibraryAlbumScreen(library: store, albums: albums, albumID: record.id, play: play)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                MusicAlbumCoverView(artwork: record.artwork, cachedFile: albums.albumCoverLocation(record.id))
                Text(record.title).font(.body).foregroundStyle(.primary).lineLimit(size.isAccessibilityCategory ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(progress.summary).font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .accessibilityLabel("专辑《\(record.title)》，\(record.artist)")
        .accessibilityValue(progress.summary)
        .accessibilityHint("查看专辑")
        .accessibilityFocused($focusedAlbum, equals: record.id)
        .accessibilityAction(named: "移除专辑") { removing = record; confirmRemoval = true }
        .contextMenu { Button("移除专辑", role: .destructive) { removing = record; confirmRemoval = true } }
    }
}

#endif
