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

/// 专辑下载编排：把整张专辑按 preferences.downloadQuality 逐首下载进资料库
/// （复用 MusicLibraryStore.download → MusicLibraryAudio.stage 现有管线），只维护
/// 专辑记录与逐曲状态；单曲下载路径（MusicSession.download → store.download）从不
/// 触碰专辑记录，两条路径互不影响。URL 解析、音质与封面抓取均为注入依赖，便于 mock。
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
    private(set) var downloadingAlbumID: String?
    #if canImport(Combine)
    @Published
    #endif
    private(set) var downloadingTrackID: String?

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
        guard downloadingAlbumID != album.id else { return }
        let record = try reconciledRecord(album, tracks: songTracks)
        downloadingAlbumID = album.id
        defer { downloadingAlbumID = nil; downloadingTrackID = nil }
        await cacheCover(for: record)
        // 续传幂等：只跳过已完成曲目；待下载与上次失败的曲目都重新下载。
        for track in record.tracks where track.state != .downloaded {
            await performDownload(albumID: record.id, item: track.item)
        }
    }

    /// 单首重试专辑内失败的曲目；成功后置为「已下载」，失败保持「失败」并抛出错误。
    /// 整张下载进行中时静默跳过（不与整张管线并发）。
    func retryAlbumTrack(_ albumID: String, track item: CatalogItem) async throws {
        guard let record = library.albumRecord(id: albumID),
              record.tracks.contains(where: { $0.item.id == item.id }) else { throw MusicLibraryError.missingAlbum }
        guard downloadingAlbumID != albumID else { return }
        downloadingAlbumID = albumID
        defer { downloadingAlbumID = nil; downloadingTrackID = nil }
        if let error = await performDownload(albumID: albumID, item: item) { throw error }
    }

    /// 整张移除：级联删除曲目音频与资料库条目（「已下载」列表随之同步）、删除专辑
    /// 记录与封面缓存。
    func removeAlbum(_ albumID: String) throws {
        guard downloadingAlbumID != albumID else { throw MusicScriptError("专辑正在添加，请完成后再移除。") }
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
        for i in record.tracks.indices where library.localURL(for: record.tracks[i].item) != nil {
            record.tracks[i].state = .downloaded
        }
        try library.upsertAlbum(record)
        return record
    }

    /// 下载一首并落状态；任何失败都标记「失败」并原样返回错误（由调用方决定是否抛出）。
    @discardableResult
    private func performDownload(albumID: String, item: CatalogItem) async -> Error? {
        downloadingTrackID = item.id
        defer { if downloadingTrackID == item.id { downloadingTrackID = nil } }
        do {
            let resolved = try await resolve(item, quality())
            try await library.download(item, from: resolved.url, quality: resolved.quality)
            try library.setAlbumTrackState(albumID: albumID, itemID: item.id, state: .downloaded)
            await persistDownloadedMedia(item)
            return nil
        } catch {
            try? library.setAlbumTrackState(albumID: albumID, itemID: item.id, state: .failed)
            return error
        }
    }

    /// 封面缓存：只抓一次，写盘成功才记录文件名；任何失败都静默跳过。
    private func cacheCover(for record: MusicAlbumRecord) async {
        guard let artwork = record.artwork.flatMap({ catalogArtwork($0.absoluteString) }),
              albumCoverLocation(record.id) == nil else { return }
        do {
            let (data, ext) = try await fetchCover(artwork)
            guard !data.isEmpty else { return }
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
