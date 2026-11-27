import Foundation
#if canImport(Combine)
import Combine
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: 专辑数据模型（持久化在 library-v1.json 的 albums 字段；旧清单缺该字段也能解码）

/// 专辑内每首曲目的状态：待下载 / 已下载 / 失败。
enum MusicAlbumTrackState: String, Codable, Sendable {
    case pending, downloaded, failed
}

/// 专辑曲目：曲目的资料库身份（CatalogItem）加上每曲状态。
struct MusicAlbumTrack: Codable, Identifiable, Equatable, Sendable {
    let item: CatalogItem
    var state: MusicAlbumTrackState
    var id: String { item.id }
}

/// 专辑实体：站点、专辑标识、名称、歌手、封面缓存文件与曲目引用。
/// id 沿用专辑 CatalogItem.id（“站点:album:key”），稳定且可由目录数据重建。
struct MusicAlbumRecord: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let site: MusicSite
    let key: String
    var title: String
    var artist: String
    var artwork: URL?
    var coverFile: String?
    var tracks: [MusicAlbumTrack]
}

/// 生产环境的封面抓取：HTTP 200 且非空才接受；扩展名由 Content-Type 推断。
private func systemCoverFetch(_ url: URL) async throws -> (data: Data, fileExtension: String) {
    let (data, http) = try await MusicScriptHTTP.fetch(
        MusicScriptHTTP.defaultRequest(url, timeout: 20), session: .shared, limit: 16 * 1024 * 1024)
    guard http.statusCode == 200 else { throw MusicLibraryError.http(http.statusCode) }
    let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
    let ext = type.contains("png") ? "png" : type.contains("webp") ? "webp"
        : type.contains("gif") ? "gif" : type.contains("bmp") ? "bmp" : "jpg"
    return (data, ext)
}

/// Single songs and albums share the download queue and the library's atomic replacement path.
@available(iOS 15, *)
@MainActor
final class MusicAlbumStore {
    /// 曲目音频地址解析：入参是曲目与其应当使用的音质。
    typealias URLResolve = @Sendable (CatalogItem, String) async throws -> (url: URL, quality: String?)
    /// 专辑封面抓取：返回字节与文件扩展名。
    typealias CoverFetch = @Sendable (URL) async throws -> (data: Data, fileExtension: String)

    private let library: MusicLibraryStore
    private let covers: URL
    private let resolve: URLResolve
    private let quality: () -> String
    private let fetchCover: CoverFetch
    private let artworkResolver: MusicArtworkResolver
    /// 歌词取词（T7）：入参曲目，返回 LRC 系文本；抛错即视为该曲无词。注入依赖，
    /// 生产环境由 MusicSession 提供（内置歌词→脚本，与播放页取词链路的网络段一致）。
    typealias LyricFetch = @Sendable (CatalogItem) async throws -> String
    private let fetchLyrics: LyricFetch?

    #if canImport(Combine)
    @Published
    #endif
    private var submittingAlbums = Set<String>()
    private(set) lazy var downloads = MusicDownloadManager { [weak self] item, quality, progress in
        guard let self else { throw CancellationError() }
        try await performDownload(item: item, quality: quality, progress: progress)
    }
    #if canImport(Combine)
    private var downloadChanges: AnyCancellable?
    #endif
    var downloadingTrackID: String? { downloads.activeItemID }

    func isDownloading(_ albumID: String) -> Bool {
        submittingAlbums.contains(albumID) || downloads.isBusy(itemIDs: Set(library.albumRecord(id: albumID)?.tracks.map(\.id) ?? []))
    }

    init(library: MusicLibraryStore,
         coversDirectory: URL,
         resolve: @escaping URLResolve,
         quality: @escaping () -> String,
         fetchCover: CoverFetch? = nil,
         fetchLyrics: LyricFetch? = nil,
         artworkResolver: MusicArtworkResolver = .shared) {
        self.library = library
        self.covers = coversDirectory
        self.resolve = resolve
        self.quality = quality
        self.fetchCover = fetchCover ?? systemCoverFetch
        self.fetchLyrics = fetchLyrics
        self.artworkResolver = artworkResolver
        #if canImport(Combine)
        downloadChanges = downloads.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        #endif
    }

    // MARK: UI 可调用的 API（T11 专辑页与资料库专辑分区使用）

    /// 资料库里的专辑清单。
    var albums: [MusicAlbumRecord] { library.albumRecords }

    /// 专辑内每首曲目的当前状态（待下载/已下载/失败），顺序与添加时一致；专辑不存在返回 nil。
    func albumTrackStates(_ albumID: String) -> [MusicAlbumTrack]? {
        library.albumRecord(id: albumID)?.tracks
    }

    /// 封面缓存文件位置；未缓存或文件已丢失时返回 nil。
    func albumCoverLocation(_ albumID: String) -> URL? {
        guard let file = library.albumRecord(id: albumID)?.coverFile else { return nil }
        let url = covers.appendingPathComponent(file)
        return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true ? url : nil
    }

    /// 把整张专辑加入资料库（BR-004：专辑下载仅由这个显式入口触发）。
    /// 按 preferences.downloadQuality 逐首下载；单首失败在专辑内标记「失败」并继续
    /// 其余曲目；重复添加同一专辑时跳过已在资料库中的曲目（续传幂等）。封面缓存
    /// 是尽力而为，失败不阻断曲目下载。曲目下载失败不抛错，状态即结果。
    func addAlbumToLibrary(_ album: CatalogItem, tracks: [CatalogItem]) async throws {
        guard album.kind == .album, !album.key.hasPrefix("local:") else { throw MusicLibraryError.notSong }
        let songTracks = try normalizedTracks(tracks)
        try Task.checkCancellation()
        guard !isDownloading(album.id) else { return }
        let record = try reconciledRecord(album, tracks: songTracks)
        submittingAlbums.insert(album.id)
        defer { submittingAlbums.remove(album.id) }
        let selectedQuality = quality()
        let ids = record.tracks.filter { $0.state != .downloaded }.map {
            downloads.enqueue($0.item, quality: selectedQuality)
        }
        Task { [weak self] in await self?.cacheCover(for: record) }
        await withTaskCancellationHandler {
            for id in ids {
                if Task.isCancelled { ids.forEach(downloads.cancel); return }
                do { try await downloads.wait(for: id) }
                catch { /* Per-track results remain visible in download management and the album. */ }
            }
            if Task.isCancelled { ids.forEach(downloads.cancel) }
        } onCancel: { [downloads] in
            Task { @MainActor in ids.forEach(downloads.cancel) }
        }
    }

    /// 单首重试专辑内失败的曲目；成功后置为「已下载」，失败保持「失败」并抛出错误。
    /// 整张下载进行中时静默跳过（不与整张管线并发）。
    func retryAlbumTrack(_ albumID: String, track item: CatalogItem) async throws {
        guard let record = library.albumRecord(id: albumID),
              record.tracks.contains(where: { $0.item.id == item.id }) else { throw MusicLibraryError.missingAlbum }
        guard !isDownloading(albumID) else { return }
        let id = downloads.enqueue(item, quality: quality())
        try await downloads.wait(for: id)
    }

    /// 整张移除：级联删除曲目音频与资料库条目（「已下载」列表随之同步）、删除专辑
    /// 记录与封面缓存。
    func removeAlbum(_ albumID: String) throws {
        guard !isDownloading(albumID) else { throw MusicScriptError("专辑正在添加，请完成或取消下载后再移除。") }
        let cover = albumCoverLocation(albumID)
        try library.removeAlbum(id: albumID)
        if let cover { try? FileManager.default.removeItem(at: cover) }
    }

    // MARK: 私有编排

    /// 曲目必须是可下载的歌曲并按曲目 id 去重；空列表、非歌曲或本地曲目都拒绝。
    private func normalizedTracks(_ tracks: [CatalogItem]) throws -> [CatalogItem] {
        var seen = Set<String>()
        var result: [CatalogItem] = []
        for track in tracks {
            guard track.kind == .song, !track.key.hasPrefix("local:") else { throw MusicLibraryError.notSong }
            guard seen.insert(track.id).inserted else { continue }
            result.append(track)
        }
        guard !result.isEmpty else { throw MusicLibraryError.notSong }
        return result
    }

    /// 新建或合并专辑记录：保留已有曲目的状态，新曲目从「待下载」开始；已在资料库
    /// （本地文件存在）的曲目直接计为「已下载」，因此重复添加与单曲先行下载过的情况
    /// 都不会重复下载。专辑条目里不再出现的旧曲目随记录收缩，其音频仍留在资料库中。
    private func reconciledRecord(_ album: CatalogItem, tracks: [CatalogItem]) throws -> MusicAlbumRecord {
        let existing = library.albumRecord(id: album.id)
        let states = Dictionary((existing?.tracks ?? []).map { ($0.item.id, $0.state) },
                                uniquingKeysWith: { current, _ in current })
        var record = MusicAlbumRecord(
            id: album.id, site: album.site, key: album.key,
            title: album.title, artist: album.subtitle,
            artwork: album.artwork, coverFile: existing?.coverFile,
            tracks: tracks.map { MusicAlbumTrack(item: $0, state: states[$0.id] ?? .pending) })
        for i in record.tracks.indices {
            if library.localURL(for: record.tracks[i].item) != nil { record.tracks[i].state = .downloaded }
            else if record.tracks[i].state == .downloaded { record.tracks[i].state = .pending }
        }
        try library.upsertAlbum(record)
        return record
    }

    private func performDownload(item: CatalogItem, quality: String, progress: @escaping MusicDownloadManager.Progress) async throws {
        do {
            let resolved: (url: URL, quality: String?)
            if let shared = MusicStreamShare.playbackURL(for: item) { resolved = (shared, nil) }
            else if item.fields["sharedPlaybackURL"] != nil { throw MusicLibraryError.invalidURL }
            else { resolved = try await resolve(item, quality) }
            try Task.checkCancellation()
            if library.localURL(for: item) != nil,
               let old = library.downloadedQuality(for: item).flatMap({ MusicQuality.values.firstIndex(of: $0) }),
               let requested = MusicQuality.values.firstIndex(of: quality) {
                if requested <= old { return }
                guard let delivered = resolved.quality.flatMap({ MusicQuality.values.firstIndex(of: $0) }), delivered > old else {
                    throw MusicScriptError("音源未提供更高音质，已保留原文件。")
                }
            }
            try await library.download(item, from: resolved.url, quality: resolved.quality, progress: progress)
            SystemAccessibilityAnnouncer().announce("已添加：\(item.title)")
            await persistDownloadedMedia(item)
        } catch {
            let cancelled = Task.isCancelled || error is CancellationError
            let state: MusicAlbumTrackState = library.localURL(for: item) != nil ? .downloaded : cancelled ? .pending : .failed
            try? library.setAlbumTrackStates(itemID: item.id, state: state)
            if cancelled { throw CancellationError() }
            SystemAccessibilityAnnouncer().announce("添加失败：\(item.title)，\(MusicFallbackNotice.attributed(error))")
            throw error
        }
    }

    /// 封面缓存：只抓一次，写盘成功才记录文件名；任何失败都静默跳过。
    private func cacheCover(for record: MusicAlbumRecord) async {
        guard let artwork = record.artwork.flatMap({ catalogArtwork($0.absoluteString) }),
              albumCoverLocation(record.id) == nil else { return }
        do {
            let (data, ext) = try await fetchCover(artwork)
            guard !data.isEmpty, library.albumRecord(id: record.id) != nil else { return }
            try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
            let name = "\(coverCacheName(record.id)).\(ext)"
            try data.write(to: covers.appendingPathComponent(name), options: .atomic)
            try library.setAlbumCover(albumID: record.id, file: name)
        } catch { /* 封面缓存失败不影响专辑 */ }
    }

    private func coverCacheName(_ albumID: String) -> String {
        MusicLibraryMedia.baseName(for: albumID)
    }

    // MARK: 下载附加媒体（T7：单曲与专辑两条链路共用）

    /// 下载成功后的封面/歌词持久化（BR-005 式降级）：封面经统一补查后抓取落盘
    /// Covers/，歌词走注入取词链落盘 Lyrics/，并记入条目字段。已持久化（文件仍在）则不重复
    /// 抓取；任何失败只静默跳过对应部分，绝不阻塞或报错已完成的音频下载。
    func persistDownloadedMedia(_ item: CatalogItem) async {
        if library.artworkLocation(for: item) == nil {
            var attempted: URL?
            for fallback in [false, true] {
                guard !Task.isCancelled,
                      let artwork = await artworkResolver.url(for: item, ignoringExisting: fallback),
                      artwork != attempted else { continue }
                attempted = artwork
                if let (data, ext) = try? await fetchCover(artwork), !data.isEmpty {
                    library.persistArtwork(for: item, data: data, fileExtension: ext)
                    break
                }
            }
        }
        if let fetchLyrics, library.lyricLocation(for: item) == nil, let text = try? await fetchLyrics(item) {
            library.persistLyrics(for: item, text: text)
        }
    }
}

#if canImport(Combine)
@available(iOS 15, *)
extension MusicAlbumStore: ObservableObject {}
#endif
