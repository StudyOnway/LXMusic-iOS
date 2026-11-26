import Foundation
#if canImport(Combine)
import Combine
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 导入阶段：idle → importing → done（完成文案）/ failed（错误文案）/ cancelled（已取消，整批丢弃）。
enum MusicPlaylistImportPhase: Equatable {
    case idle
    case importing
    case done(String)
    case failed(String)
    case cancelled
}

/// 导入错误分类（FR-029）：私密/需登录与不存在/无效链接分别报错；文案为规格指定文案。
enum MusicPlaylistImportError: Error {
    case invalidLink, notFound, loginRequired
}

/// 在线歌单导入管线（T7，FR-025..029，BR-005）：
/// 粘贴 QQ/网易云公开歌单链接或口令 → 解析歌单 ID（短链走重定向解析）→ 分页拉取曲目
/// （串行、失败重试一次）→ 跳过不可导入曲目并计数 → 生成同名本地歌单副本（可重名，不合并）。
/// 全程免登录公开接口（BR-005）：不用账号、不伪造 Cookie；落点为 MusicLibraryStore 本地歌单。
@available(iOS 15, *)
@MainActor
final class MusicPlaylistImportModel {
    static let loginRequiredMessage = "该歌单需要登录访问"
    static let notFoundMessage = "歌单不存在或链接无效"
    private static let emptyResultMessage = "没有可导入的歌曲"
    /// 远端歌单名缺失时的兜底副本名（store 拒绝空名，导入不应因名字缺失失败）。
    private static let fallbackPlaylistName = "在线歌单"

    #if canImport(Combine)
    @Published var linkText = ""
    @Published private(set) var phase: MusicPlaylistImportPhase = .idle
    @Published private(set) var importedCount = 0
    @Published private(set) var failedCount = 0
    @Published private(set) var totalCount: Int?
    #else
    var linkText = ""
    private(set) var phase: MusicPlaylistImportPhase = .idle
    private(set) var importedCount = 0
    private(set) var failedCount = 0
    private(set) var totalCount: Int?
    #endif

    private(set) var task: Task<Void, Never>?
    var importing: Bool {
        if case .importing = phase { return true }
        return false
    }

    private let catalog: NativeCatalog
    private let store: MusicLibraryStore
    private let resolveRedirect: @Sendable (URL) async throws -> URL
    private var collected = [CatalogItem]()
    private var seenItems = Set<String>()

    init(catalog: NativeCatalog, store: MusicLibraryStore, resolveRedirect: (@Sendable (URL) async throws -> URL)? = nil) {
        self.catalog = catalog
        self.store = store
        self.resolveRedirect = resolveRedirect ?? Self.defaultRedirectResolver
    }

    /// 默认短链解析：跟随重定向取最终 URL（URLSession 自动 302；响应体落盘即删，只取 URL）。
    static let defaultRedirectResolver: @Sendable (URL) async throws -> URL = { url in
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 15_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148",
                         forHTTPHeaderField: "User-Agent")
        let (temporary, response) = try await URLSession.shared.download(for: request)
        try? FileManager.default.removeItem(at: temporary)
        return response.url ?? url
    }

    func startImport(_ playlist: CatalogItem? = nil) {
        guard !importing else { return }
        phase = .importing
        task = Task { await run(playlist) }
    }

    /// 取消导入：已完成的曲目整批丢弃（仓库只在成功结尾一次性落库），提示已取消。
    func cancel() {
        task?.cancel()
    }

    /// 完整导入一次（视图层经 startImport 调用；测试直接 await 以便确定性断言）。
    func run(_ playlist: CatalogItem? = nil) async {
        phase = .importing
        do {
            try Task.checkCancellation()
            let name: String
            let items: [CatalogItem]
            if let playlist {
                guard playlist.kind == .playlist else { throw MusicPlaylistImportError.invalidLink }
                if playlist.site == .tx || playlist.site == .wy {
                    (name, items) = try await fetchPlaylist(site: playlist.site, id: playlist.key)
                } else {
                    name = playlist.title
                    items = try await Self.collectTracks { page in
                        try await self.withRetry { try await self.catalog.tracksPage(playlist, query: CatalogQuery(page: page)) }
                    }
                    importedCount = items.count
                    failedCount = 0
                }
            } else {
                let (site, id) = try await resolveLink()
                (name, items) = try await fetchPlaylist(site: site, id: id)
            }
            try Task.checkCancellation()
            guard !items.isEmpty else {
                phase = .failed(Self.emptyResultMessage)
                return
            }
            do {
                try store.createPlaylist(named: name, adding: items, allowDuplicateName: true)
            } catch {
                phase = .failed("导入失败：" + Self.detail(error))
                return
            }
            phase = .done(doneMessage)
        } catch is CancellationError {
            phase = .cancelled
        } catch {
            phase = .failed(failureMessage(error))
        }
    }

    static func collectTracks(fetch: (Int) async throws -> CatalogPage) async throws -> [CatalogItem] {
        var songs: [CatalogItem] = []
        var seen = Set<String>()
        var page = 1
        while true {
            try Task.checkCancellation()
            let result = try await fetch(page)
            let added = result.items.filter { $0.kind == .song && !$0.key.isEmpty && seen.insert($0.id).inserted }
            songs.append(contentsOf: added)
            if !result.hasMore { return songs }
            // 重复页不能当作整张克隆成功，也不能无限翻页。
            guard !added.isEmpty else { throw NativeCatalogError.unavailable }
            page += 1
        }
    }

    // MARK: 解析

    private func resolveLink() async throws -> (site: MusicSite, id: String) {
        var link = MusicPlaylistLinkParser.parse(linkText)
        if case .short(let url) = link {
            guard let normalized = Self.upgradedToHTTPS(url) else { throw MusicPlaylistImportError.invalidLink }
            let resolved = try await withRetry { try await self.resolveRedirect(normalized) }
            link = MusicPlaylistLinkParser.parse(url: resolved)
        }
        switch link {
        case .qq(let id): return (.tx, id)
        case .netease(let id): return (.wy, id)
        default: throw MusicPlaylistImportError.invalidLink
        }
    }

    /// ATS：解析与短链访问一律 https（http 明文升级，非 http/https 一律拒绝）。
    private static func upgradedToHTTPS(_ url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.host != nil else { return nil }
        if parts.scheme?.lowercased() == "http" { parts.scheme = "https" }
        guard parts.scheme?.lowercased() == "https" else { return nil }
        return parts.url
    }

    // MARK: 拉取（串行分页 + 失败重试一次）

    private func fetchPlaylist(site: MusicSite, id: String) async throws -> (name: String, items: [CatalogItem]) {
        collected = []
        seenItems = []
        importedCount = 0
        failedCount = 0
        totalCount = nil
        switch site {
        case .tx: return try await fetchQQPlaylist(disstid: id)
        case .wy: return try await fetchNeteasePlaylist(id: id)
        default: throw MusicPlaylistImportError.invalidLink
        }
    }

    private func fetchQQPlaylist(disstid: String) async throws -> (name: String, items: [CatalogItem]) {
        guard let numericID = Int64(disstid) else { throw MusicPlaylistImportError.notFound }
        let pageSize = 100
        var offset = 0
        var title = ""
        while true {
            let page = try await withRetry { try await self.qqPage(disstid: numericID, offset: offset, pageSize: pageSize) }
            if title.isEmpty {
                // 实测（2026-11-21）：不存在的 disstid 返回 req.code=0 + 空 dirinfo.title + total 0。
                guard !page.title.isEmpty else { throw MusicPlaylistImportError.notFound }
                title = page.title
            }
            totalCount = page.total
            try Task.checkCancellation()
            record(page.rows, site: .tx)
            offset += page.rows.count
            guard offset < page.total, !page.rows.isEmpty else { break }
        }
        return (title, collected)
    }

    private func fetchNeteasePlaylist(id: String) async throws -> (name: String, items: [CatalogItem]) {
        let detail = try await withRetry { try await self.neteasePlaylistDetail(id: id) }
        let name = detail.name.isEmpty ? Self.fallbackPlaylistName : detail.name
        let trackIDs = detail.trackIDs
        totalCount = trackIDs.count
        // 免登录接口对私密歌单（实测「我喜欢的音乐」占位）返回空 trackIds。
        guard !trackIDs.isEmpty else { throw MusicPlaylistImportError.loginRequired }
        for start in stride(from: 0, to: trackIDs.count, by: 200) {
            try Task.checkCancellation()
            let batch = Array(trackIDs[start..<min(start + 200, trackIDs.count)])
            let rows = try await withRetry { try await self.neteaseSongDetails(batch) }
            record(rows, site: .wy)
        }
        return (name, collected)
    }

    /// QQ 公开歌单分页（实测 2026-11-21，参数与 NativeCatalogQQ 歌单曲目页一致）：
    /// musicu.fcg GET `data=` JSON，module music.srfDissInfo.aiDissInfo / uniform_get_Dissinfo，
    /// param song_begin/song_num 分页；songlist 为扁平 songInfo 行；total_song_num 为总数。
    private func qqPage(disstid: Int64, offset: Int, pageSize: Int) async throws -> (title: String, total: Int, rows: [CatalogRow]) {
        let rpc: CatalogRow = [
            "comm": ["cv": 4747474, "ct": 24, "format": "json", "inCharset": "utf-8", "outCharset": "utf-8",
                     "platform": "yqq.json", "needNewCode": 1, "uin": 0],
            "req": ["module": "music.srfDissInfo.aiDissInfo", "method": "uniform_get_Dissinfo",
                    "param": ["disstid": disstid, "userinfo": 1, "tag": 1, "orderlist": 1,
                              "song_begin": offset, "song_num": pageSize, "onlysonglist": 0, "enc_host_uin": ""] as CatalogRow] as CatalogRow]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: rpc), as: UTF8.self)
        let data = try await catalog.get("https://u.y.qq.com/cgi-bin/musicu.fcg", ["data": json], referer: "https://y.qq.com/")
        guard data.text("code") == "0", data.text("req.code") == "0" else {
            // 服务端明确拒绝（私密/无权限歌单）；不存在的歌单实测走 code=0 + 空数据，不进这里。
            throw MusicPlaylistImportError.loginRequired
        }
        let title = data.text("req.data.dirinfo.title")
        guard !title.isEmpty else { throw MusicPlaylistImportError.notFound }
        let rows = try data.list("req.data.songlist", emptyWhen: "req.data.total_song_num")
        return (title, Int(data.text("req.data.total_song_num")) ?? 0, rows)
    }

    /// 网易云歌单详情（实测 2026-11-21，与 NativeCatalogNetEase 同参）：
    /// v6/playlist/detail 免登录返回全量 trackIds 但 tracks 截断 10 条 → 曲目详情必须走 v3/song/detail。
    private func neteasePlaylistDetail(id: String) async throws -> (name: String, trackIDs: [String]) {
        let data = try await catalog.get("https://music.163.com/api/v6/playlist/detail", ["id": id, "n": "100000", "s": "8"],
                                         referer: "https://music.163.com/",
                                         headers: ["origin": "https://music.163.com",
                                                   "User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/60.0.3112.90 Safari/537.36"])
        let code = data.text("code")
        if code == "301" { throw MusicPlaylistImportError.loginRequired }
        if code == "404" || data["playlist"] == nil { throw MusicPlaylistImportError.notFound }
        guard code == "200", let playlist = data["playlist"] as? CatalogRow else { throw NativeCatalogError.unavailable }
        let trackIDs = ((playlist["trackIds"] as? [CatalogRow]) ?? []).compactMap { Self.digits($0.text("id")) }
        return (playlist.text("name"), trackIDs)
    }

    /// 网易云曲目详情批量补齐（与 NativeCatalogNetEase 同参）：v3/song/detail 对已删除/不可见
    /// 曲目缺席 songs（privileges 仍返回）→ 缺席即该曲目失败，跳过计数。
    private func neteaseSongDetails(_ ids: [String]) async throws -> [CatalogRow] {
        let data = try await catalog.get("https://music.163.com/api/v3/song/detail",
                                         ["c": "[" + ids.map { "{\"id\":\($0)}" }.joined(separator: ",") + "]",
                                          "ids": ids.joined(separator: ",")],
                                         referer: "https://music.163.com/",
                                         headers: ["origin": "https://music.163.com",
                                                   "User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/60.0.3112.90 Safari/537.36"])
        guard data.text("code") == "200" else { throw NativeCatalogError.unavailable }
        let privileges = data["privileges"] as? [CatalogRow] ?? []
        return (data["songs"] as? [CatalogRow] ?? []).map { song -> CatalogRow in
            var song = song
            let key = song.text("id")
            if let privilege = privileges.first(where: { $0.text("id") == key }) { song["privilege"] = privilege }
            return song
        }
    }

    // MARK: 曲目映射与计数

    /// 平台曲目行 → 歌曲条目（site 对应五站模型：QQ=tx、网易云=wy）；关键字段缺失返回 nil（该曲失败）。
    private nonisolated static func songItem(_ row: CatalogRow, site: MusicSite) -> CatalogItem? {
        let item = switch site {
        case .tx: NativeCatalog.qqItem(row, .song)
        case .wy: NativeCatalog.neteaseItem(row, .song)
        default: CatalogItem(site: site, kind: .song, key: "", title: "")
        }
        guard !item.key.isEmpty, !item.title.isEmpty else { return nil }
        return item
    }

    private func record(_ rows: [CatalogRow], site: MusicSite) {
        for item in rows.compactMap({ Self.songItem($0, site: site) })
        where seenItems.insert(item.id).inserted { collected.append(item) }
        importedCount = collected.count
        failedCount = max(0, (totalCount ?? collected.count) - collected.count)
    }

    private static func digits(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.count <= 18, value.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return value
    }

    private func withRetry<T>(_ operation: () async throws -> T) async throws -> T {
        do { return try await operation() }
        catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()  // 已取消则不再重试
            return try await operation()
        }
    }

    // MARK: 文案

    private var doneMessage: String {
        if failedCount > 0 { return "已导入 \(importedCount) 首，\(failedCount) 首失败" }
        return "已导入 \(importedCount) 首"
    }

    private func failureMessage(_ error: Error) -> String {
        switch error as? MusicPlaylistImportError {
        case .invalidLink, .notFound: return Self.notFoundMessage
        case .loginRequired: return Self.loginRequiredMessage
        default: return "导入失败：" + Self.detail(error)
        }
    }

    private static func detail(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

#if canImport(Combine)
@available(iOS 15, *)
extension MusicPlaylistImportModel: ObservableObject {}
#endif
