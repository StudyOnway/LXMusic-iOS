import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(MusicKit)
import MusicKit
#endif

enum AppleMusicCatalogError: Error, LocalizedError, Equatable {
    case subscriptionRequired, songUnavailable
    case authorizationRequired, accessDenied, configurationRequired, tokenUnavailable, signInRequired, privacyRequired

    var errorDescription: String? {
        switch self {
        case .subscriptionRequired: "当前 Apple Music 账号没有完整歌曲播放权限。"
        case .songUnavailable: "这首歌在当前 Apple Music 账号的地区不可播放。"
        case .authorizationRequired: "请授权访问 Apple Music。"
        case .accessDenied: "Apple Music 访问未获允许，请在系统设置中开启。"
        case .configurationRequired: "Apple Music 服务配置或开发者凭据无效。"
        case .tokenUnavailable: "无法取得 Apple Music 访问凭据。"
        case .signInRequired: "请先登录系统 Apple Music 账户。"
        case .privacyRequired: "请先在系统“音乐”中确认 Apple Music 隐私条款。"
        }
    }
}

enum AppleMusicAccess {
    #if canImport(MusicKit) && os(iOS)
    static func canPlayCatalog() async throws -> Bool {
        switch MusicAuthorization.currentStatus {
        case .authorized: break
        case .notDetermined: throw AppleMusicCatalogError.authorizationRequired
        default: throw AppleMusicCatalogError.accessDenied
        }
        do { return try await MusicSubscription.current.canPlayCatalogContent }
        catch { throw AppleMusicCatalog.catalogError(error) }
    }

    static func playableSong(id: String) async throws -> Song {
        guard try await canPlayCatalog() else { throw AppleMusicCatalogError.subscriptionRequired }
        try Task.checkCancellation()
        let request = MusicCatalogResourceRequest<Song>(matching: \.id, equalTo: MusicItemID(id))
        let response: MusicCatalogResourceResponse<Song>
        do { response = try await request.response() }
        catch { throw AppleMusicCatalog.catalogError(error) }
        guard let song = response.items.first, song.playParameters != nil else {
            throw AppleMusicCatalogError.songUnavailable
        }
        return song
    }
    #endif

    static var isAuthorized: Bool {
        #if canImport(MusicKit)
        MusicAuthorization.currentStatus == .authorized
        #else
        false
        #endif
    }

    @MainActor static func requestAuthorization() async throws {
        #if canImport(MusicKit)
        guard await MusicAuthorization.request() == .authorized else {
            throw AppleMusicCatalogError.accessDenied
        }
        #else
        throw NativeCatalogError.unsupported
        #endif
    }
}

private actor AppleMusicPageLinks {
    private var pages: [String: [Int: URL]] = [:]

    func url(for key: String, page: Int) -> URL? { pages[key]?[page] }

    func save(_ url: URL?, for key: String, page: Int) throws {
        if pages[key] == nil, pages.count >= 40 { pages.removeValue(forKey: pages.keys.first!) }
        if let url, pages[key]?.contains(where: { $0.key < page && $0.value == url }) == true {
            throw NativeCatalogError.malformed
        }
        pages[key, default: [:]][page] = url
    }
}

/// MusicDataRequest supplies Apple's developer token; only catalog metadata crosses this boundary.
struct AppleMusicCatalog: Sendable {
    typealias Storefront = @Sendable () async throws -> String
    private let transport: NativeCatalog.Transport
    private let storefront: Storefront
    private let links = AppleMusicPageLinks()

    init(transport: @escaping NativeCatalog.Transport = liveTransport,
         storefront: @escaping Storefront = liveStorefront) {
        self.transport = transport
        self.storefront = storefront
    }

    static let liveStorefront: Storefront = {
        guard AppleMusicAccess.isAuthorized else { throw AppleMusicCatalogError.authorizationRequired }
        #if canImport(MusicKit)
        return try await MusicDataRequest.currentCountryCode
        #else
        throw NativeCatalogError.unsupported
        #endif
    }

    static let liveTransport: NativeCatalog.Transport = { request in
        guard AppleMusicAccess.isAuthorized else { throw AppleMusicCatalogError.authorizationRequired }
        #if canImport(MusicKit)
        do {
            let response = try await MusicDataRequest(urlRequest: request).response()
            return (response.data, response.urlResponse)
        } catch { throw Self.catalogError(error) }
        #else
        throw NativeCatalogError.unsupported
        #endif
    }

    func detail(_ item: CatalogItem) async throws -> CatalogItem {
        guard item.site == .am, item.kind != .board else { throw NativeCatalogError.unsupported }
        let country = try await countryCode(saved: item.fields["storefront"])
        let includes: [String: String] = switch item.kind {
        case .song: ["include": "artists,albums"]
        case .album: ["include": "artists"]
        default: [:]
        }
        let url = try Self.url(country: country, path: "\(Self.resource(item.kind))/\(try Self.identifier(item.key))", params: includes)
        let json = try await send(url)
        guard let row = try json.list("data").first else { throw NativeCatalogError.unavailable }
        guard row.text("type") == Self.resource(item.kind) else { throw NativeCatalogError.malformed }
        var result = Self.item(row, kind: item.kind)
        guard result.key == item.key, !result.title.isEmpty else { throw NativeCatalogError.malformed }
        result.fields["storefront"] = country
        return result
    }

    /// Storefront genre catalog (GET /v1/catalog/{storefront}/genres); offsets advance via the response next link.
    func genres(query: CatalogQuery = .init()) async throws -> CatalogCategoryPage {
        guard query.page > 0, (1...100).contains(query.pageSize), query.page <= Int.max / query.pageSize else { throw NativeCatalogError.malformed }
        let country = try await countryCode()
        let initial = try Self.url(country: country, path: "genres", params: ["limit": String(query.pageSize)])
        let streamKey = initial.absoluteString
        let url: URL
        if query.page == 1 { url = initial }
        else {
            // A genre's offset is opaque; only follow the next link returned by Apple.
            if await links.url(for: streamKey, page: query.page) == nil {
                for page in 1..<query.page {
                    try Task.checkCancellation()
                    var previous = query
                    previous.page = page
                    let result = try await genres(query: previous)
                    if !result.hasMore { return CatalogCategoryPage(items: [], hasMore: false) }
                }
            }
            guard let next = await links.url(for: streamKey, page: query.page) else { throw NativeCatalogError.unavailable }
            url = next
        }
        let json = try await send(url)
        let rows = try json.list("data")
        let items = try rows.map { row -> CatalogCategory in
            guard row.text("type") == "genres" else { throw NativeCatalogError.malformed }
            let id = row.text("id")
            let name = row.text("attributes.name")
            guard !id.isEmpty, !name.isEmpty else { throw NativeCatalogError.malformed }
            return CatalogCategory(id: id, name: name)
        }
        let nextText = json.text("next")
        let next = nextText.isEmpty ? nil : try Self.nextURL(nextText, initial: initial)
        if next == url { throw NativeCatalogError.malformed }
        try await links.save(next, for: streamKey, page: query.page + 1)
        return CatalogCategoryPage(items: items, hasMore: next != nil)
    }

    func page(_ operation: CatalogOperation, kind: CatalogKind, query: CatalogQuery) async throws -> CatalogPage {
        let savedCountry: String?
        if case let .tracks(item) = operation { savedCountry = item.fields["storefront"] }
        else { savedCountry = nil }
        let country = try await countryCode(saved: savedCountry)
        var path: String
        var params = ["limit": String(query.pageSize)]
        var envelope = "data"
        var chart = ""
        var resultKind = kind
        switch operation {
        case let .search(type, text):
            path = "search"
            params = ["term": text, "types": Self.resource(type), "limit": String(min(25, query.pageSize))]
            if type == .song { params["include"] = "artists,albums" }
            if type == .album { params["include"] = "artists" }
            envelope = "results.\(Self.resource(type))"
        case .collections(.board) where !query.category.isEmpty:
            // 四类榜单分类（T3 id 方案）：一次 charts 请求直接返回该榜条目，无中间榜单跳板；
            // 分页沿用 charts 响应 next/offset，链接校验不变。
            let boardKind: CatalogKind
            switch query.category {
            case "most-played-songs": boardKind = .song
            case "most-played-albums": boardKind = .album
            case "daily-global-top-charts":
                boardKind = .song
                params["with"] = "dailyGlobalTopCharts"
            case let id where id.hasPrefix("genre."):
                boardKind = .song
                params["genre"] = try Self.identifier(String(id.dropFirst("genre.".count)))
            case let id: throw NativeCatalogError.malformed
            }
            path = "charts"
            params["types"] = Self.resource(boardKind)
            // 官方 limit 上限 200；页面大小沿用调用方口径。
            params["limit"] = String(min(200, query.pageSize))
            envelope = "results.\(Self.resource(boardKind))"
            chart = query.category == "daily-global-top-charts" ? "daily-global-top-charts" : "most-played"
            resultKind = boardKind
        case .collections(.board):
            if query.page > 1 { return CatalogPage(items: [], total: nil, hasMore: false) }
            let url = try Self.url(country: country, path: "charts", params: ["types": "songs", "limit": "1"])
            let json = try await send(url)
            let charts = try json.list("results.songs")
            let boards = try charts.map { chart -> CatalogItem in
                let id = try Self.identifier(chart.text("chart"))
                let name = chart.text("name")
                guard !name.isEmpty else { throw NativeCatalogError.malformed }
                return CatalogItem(site: .am, kind: .board, key: id, title: name,
                                   fields: ["storefront": country])
            }
            return CatalogPage(items: boards, total: boards.count, hasMore: false)
        case .collections(.playlist):
            // 流派分类结果：charts genre×playlists 在部分店面 404（真机取证），改按流派本地化名搜索
            // types=playlists，分页由响应 next 推进；空 category 表示“全部歌单”，保持 most-played 总榜。
            if query.category.isEmpty {
                path = "charts"
                params["types"] = "playlists"
                chart = "most-played"
                params["chart"] = chart
            } else {
                let term = query.genreName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !term.isEmpty else { throw NativeCatalogError.malformed }
                path = "search"
                params = ["term": term, "types": "playlists", "limit": String(min(25, query.pageSize))]
            }
            envelope = "results.playlists"
        case let .tracks(item):
            let id = try Self.identifier(item.key)
            switch item.kind {
            case .board:
                path = "charts"
                chart = id
                params["types"] = "songs"
                params["chart"] = id
                envelope = "results.songs"
            case .artist:
                // cn 店面带 include 的关系查询曾稳定超时/500（真机取证），条目映射对缺失关系对象防御式降级。
                path = "artists/\(id)/view/top-songs"
            case .album, .playlist:
                path = "\(Self.resource(item.kind))/\(id)/tracks"
            case .song: throw NativeCatalogError.unsupported
            }
        default: throw NativeCatalogError.unsupported
        }

        let initial = try Self.url(country: country, path: path, params: params)
        let streamKey = initial.absoluteString
        let url: URL
        if query.page == 1 { url = initial }
        else {
            // A relationship's offset is opaque; only follow the next link returned by Apple.
            if await links.url(for: streamKey, page: query.page) == nil {
                for page in 1..<query.page {
                    try Task.checkCancellation()
                    var previous = query
                    previous.page = page
                    let result = try await self.page(operation, kind: kind, query: previous)
                    if !result.hasMore { return CatalogPage(items: [], total: result.total, hasMore: false) }
                }
            }
            guard let next = await links.url(for: streamKey, page: query.page) else { throw NativeCatalogError.unavailable }
            url = next
        }
        let json = try await send(url)
        let container: CatalogRow
        if !chart.isEmpty {
            let charts = try json.list(envelope)
            // 信封路径已限定榜单类型，chart 名仅作优先匹配；名不一致时取首个（宽松匹配，Apple 端命名可能变化）。
            guard let matching = charts.first(where: { $0.text("chart") == chart }) ?? charts.first else {
                return CatalogPage(items: [], total: 0, hasMore: false)
            }
            container = matching
        } else if envelope == "data" { container = json }
        else {
            guard let results = json["results"] as? CatalogRow else { throw NativeCatalogError.malformed }
            // Apple omits the requested type when there are no search results.
            if results[Self.resource(kind)] == nil { return CatalogPage(items: [], total: 0, hasMore: false) }
            guard let value = json.at(envelope) as? CatalogRow else { throw NativeCatalogError.malformed }
            container = value
        }
        let rows = try container.list("data")
        let acceptsVideos: Bool
        if case let .tracks(item) = operation { acceptsVideos = item.kind == .playlist || item.kind == .album }
        else { acceptsVideos = false }
        guard rows.allSatisfy({ $0.text("type") == Self.resource(resultKind) || (acceptsVideos && $0.text("type") == "music-videos") }) else {
            throw NativeCatalogError.malformed
        }
        var seen = Set<String>()
        let items = rows.compactMap { row -> CatalogItem? in
            // Playlist relationships may also contain music videos, which are outside this catalog.
            guard row.text("type") == Self.resource(resultKind) else { return nil }
            var item = Self.item(row, kind: resultKind)
            guard !item.key.isEmpty, !item.title.isEmpty, seen.insert(item.key).inserted else { return nil }
            item.fields["storefront"] = country
            return item
        }
        if rows.contains(where: { $0.text("type") == Self.resource(resultKind) }), items.isEmpty {
            throw NativeCatalogError.malformed
        }
        let nextText = container.text("next")
        let next = nextText.isEmpty ? nil : try Self.nextURL(nextText, initial: initial)
        if next == url { throw NativeCatalogError.malformed }
        try await links.save(next, for: streamKey, page: query.page + 1)
        return CatalogPage(items: items, total: Int(container.text("meta.total")), hasMore: next != nil)
    }

    private func countryCode(saved: String? = nil) async throws -> String {
        try Task.checkCancellation()
        let value: String
        if let saved { value = saved.lowercased() }
        else {
            do { value = try await storefront().lowercased() }
            catch { throw Self.catalogError(error) }
        }
        guard value.count == 2, value.utf8.allSatisfy({ (97...122).contains($0) }) else { throw NativeCatalogError.malformed }
        return value
    }

    private static func resource(_ kind: CatalogKind) -> String {
        switch kind {
        case .song: "songs"
        case .album: "albums"
        case .artist: "artists"
        case .playlist: "playlists"
        case .board: "charts"
        }
    }

    private static func identifier(_ value: String) throws -> String {
        guard !value.isEmpty, value.count <= 200,
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }) else {
            throw NativeCatalogError.malformed
        }
        return value
    }

    private static func url(country: String, path: String, params: [String: String]) throws -> URL {
        var components = URLComponents(string: "https://api.music.apple.com/v1/catalog/\(country)/\(path)")!
        components.queryItems = params.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw NativeCatalogError.malformed }
        return url
    }

    static func nextURL(_ value: String, initial: URL) throws -> URL {
        guard let url = URL(string: value, relativeTo: initial)?.absoluteURL,
              url.scheme == "https", url.host == "api.music.apple.com", url.port == nil,
              url.user == nil, url.password == nil, url.fragment == nil,
              url.path == initial.path else { throw NativeCatalogError.malformed }
        return url
    }

    private func send(_ url: URL) async throws -> CatalogRow {
        try Task.checkCancellation()
        var request = URLRequest(url: url, timeoutInterval: 18)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data, response: URLResponse
        do { (data, response) = try await transport(request) }
        catch { throw Self.catalogError(error) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw NativeCatalogError.malformed }
        if http.statusCode == 401 || http.statusCode == 403 { throw AppleMusicCatalogError.configurationRequired }
        guard (200..<300).contains(http.statusCode) else { throw NativeCatalogError.unavailable }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? CatalogRow else { throw NativeCatalogError.malformed }
        if json["errors"] != nil { throw NativeCatalogError.unavailable }
        return json
    }

    static func catalogError(_ error: Error) -> Error {
        if error is CancellationError || Task.isCancelled { return CancellationError() }
        if let error = error as? AppleMusicCatalogError { return error }
        if let error = error as? NativeCatalogError { return error }
        #if canImport(MusicKit)
        if let error = error as? MusicTokenRequestError {
            switch error {
            case .permissionDenied, .userTokenRevoked: return AppleMusicCatalogError.accessDenied
            case .userNotSignedIn: return AppleMusicCatalogError.signInRequired
            case .privacyAcknowledgementRequired: return AppleMusicCatalogError.privacyRequired
            case .developerTokenRequestFailed: return AppleMusicCatalogError.configurationRequired
            case .unknown, .userTokenRequestFailed: return AppleMusicCatalogError.tokenUnavailable
            @unknown default: return AppleMusicCatalogError.tokenUnavailable
            }
        }
        if let error = error as? MusicDataRequest.Error, error.status == 401 || error.status == 403 {
            return AppleMusicCatalogError.configurationRequired
        }
        #endif
        if let error = error as? URLError {
            if error.code == .cancelled { return CancellationError() }
            return error.code == .notConnectedToInternet ? NativeCatalogError.offline : NativeCatalogError.unavailable
        }
        return NativeCatalogError.unavailable
    }

    static func musicPageURL(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw), url.scheme == "https", url.host == "music.apple.com",
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        return url
    }

    static func item(_ row: CatalogRow, kind: CatalogKind) -> CatalogItem {
        let attributes = row["attributes"] as? CatalogRow ?? [:]
        let artist = (row.at("relationships.artists.data") as? [CatalogRow])?.first
        let album = (row.at("relationships.albums.data") as? [CatalogRow])?.first
        var fields: [String: String] = ["songmid": row.text("id")]
        for key in ["releaseDate", "trackNumber", "discNumber", "trackCount", "isrc", "contentRating", "composerName", "recordLabel", "copyright"] {
            let value = attributes.text(key)
            if !value.isEmpty { fields[key] = value }
        }
        fields["appleMusicPage"] = musicPageURL(attributes.text("url"))?.absoluteString
        fields["publishTime"] = attributes.text("releaseDate")
        fields["artistId"] = artist?.text("id")
        fields["albumId"] = album?.text("id")
        if let milliseconds = Int64(attributes.text("durationInMillis")), milliseconds >= 0 {
            let seconds = milliseconds / 1000
            fields["duration"] = String(seconds)
            fields["interval"] = String(format: "%02lld:%02lld", seconds / 60, seconds % 60)
        }
        let artwork = attributes.text("artwork.url").replacingOccurrences(of: "{w}", with: "600")
            .replacingOccurrences(of: "{h}", with: "600")
        return CatalogItem(site: .am, kind: kind, key: row.text("id"), title: attributes.text("name"),
                           subtitle: attributes.text("artistName", "curatorName"), album: attributes.text("albumName"),
                           artwork: catalogArtwork(artwork), fields: fields)
    }
}
