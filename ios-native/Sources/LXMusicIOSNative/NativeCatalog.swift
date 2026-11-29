import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum NativeCatalogError: Error, LocalizedError, Equatable {
    case malformed, unavailable, offline, unsupported

    var errorDescription: String? {
        let language = NativeLanguage.resolve(Locale.preferredLanguages.first ?? "en")
        let messages: (String, String, String) = switch self {
        case .malformed: ("站点返回的数据格式有误。", "站點傳回的資料格式有誤。", "The provider returned an unreadable catalog response.")
        case .unavailable: ("站点暂时不可用，请重试。", "站點暫時無法使用，請重試。", "The provider is unavailable. Try again.")
        case .offline: ("无网络连接。", "無網路連線。", "There is no network connection.")
        case .unsupported: ("不支持此目录操作。", "不支援此目錄操作。", "This catalog operation is not supported.")
        }
        switch language {
        case .simplifiedChinese: return messages.0
        case .traditionalChinese: return messages.1
        case .english: return messages.2
        }
    }
}

enum CatalogOperation {
    case search(CatalogKind, String), hot, collections(CatalogKind), tracks(CatalogItem)
}

private actor CatalogResultsCache {
    var values: [String: (date: Date, items: CatalogPage)] = [:]

    func lookup(_ key: String) -> CatalogPage? {
        guard let entry = values[key], Date().timeIntervalSince(entry.date) < 300 else { return nil }
        return entry.items
    }

    func save(_ items: CatalogPage, for key: String) {
        values[key] = (Date(), items)
        if values.count > 40, let oldest = values.min(by: { $0.value.date < $1.value.date }) { values[oldest.key] = nil }
    }
}

struct NativeCatalog: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private let transport: Transport
    private let appleMusic: AppleMusicCatalog
    private let cache = CatalogResultsCache()

    private static let http: URLSession = {
        let configuration = URLSessionConfiguration.default
        #if canImport(Darwin)
        configuration.waitsForConnectivity = true
        #endif
        configuration.timeoutIntervalForResource = 18
        return URLSession(configuration: configuration)
    }()
    static let liveTransport: Transport = { try await http.data(for: $0) }

    init(transport: @escaping Transport = liveTransport, appleMusic: AppleMusicCatalog = .init()) {
        self.transport = transport
        self.appleMusic = appleMusic
    }

    func search(_ text: String, site: MusicSite, kind: CatalogKind) async throws -> [CatalogItem] {
        try await searchPage(text, site: site, kind: kind).items
    }

    func searchPage(_ text: String, site: MusicSite, kind: CatalogKind, query: CatalogQuery = .init()) async throws -> CatalogPage {
        guard [.song, .artist, .album].contains(kind) else { throw NativeCatalogError.unsupported }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return CatalogPage(items: [], total: 0, hasMore: false) }
        return try await cachedPage(.search(kind, text), site, kind, query: query, key: "search:\(text)")
    }

    func hot(_ site: MusicSite) async throws -> [String] {
        let rows = try await rows(.hot, site, query: .init()).rows
        let words = rows.map { $0.text("key", "keyword", "query", "searchWord", "word") }.filter { !$0.isEmpty }
        guard rows.isEmpty || !words.isEmpty else { throw NativeCatalogError.malformed }
        var seen = Set<String>()
        return words.filter { seen.insert($0).inserted }
    }

    func collections(_ site: MusicSite, kind: CatalogKind) async throws -> [CatalogItem] {
        try await collectionsPage(site, kind: kind).items
    }

    func collectionsPage(_ site: MusicSite, kind: CatalogKind, query: CatalogQuery = .init()) async throws -> CatalogPage {
        guard kind == .board || kind == .playlist else { throw NativeCatalogError.unsupported }
        return try await cachedPage(.collections(kind), site, kind, query: query, key: "collections")
    }

    /// 首页下拉刷新专用入口：绕过五分钟结果缓存。
    func refreshCollectionsPage(_ site: MusicSite, kind: CatalogKind,
                                query: CatalogQuery = .init()) async throws -> CatalogPage {
        guard kind == .board || kind == .playlist,
              query.page > 0, (1...100).contains(query.pageSize),
              query.page <= Int.max / query.pageSize else { throw NativeCatalogError.malformed }
        if site == .am { return try await appleMusic.page(.collections(kind), kind: kind, query: query) }
        return try await items(.collections(kind), site, kind, query: query)
    }

    func tracks(_ item: CatalogItem) async throws -> [CatalogItem] { try await tracksPage(item).items }

    func detail(_ item: CatalogItem) async throws -> CatalogItem {
        guard item.site == .am else { return item }
        return try await appleMusic.detail(item)
    }

    func tracksPage(_ item: CatalogItem, query: CatalogQuery = .init()) async throws -> CatalogPage {
        guard item.kind != .song else { throw NativeCatalogError.unsupported }
        guard !item.key.isEmpty else { throw NativeCatalogError.malformed }
        return try await cachedPage(.tracks(item), item.site, .song, query: query, key: "tracks:\(item.id)")
    }

    func categories(_ site: MusicSite, kind: CatalogKind) async throws -> [CatalogCategory] {
        guard kind == .board || kind == .playlist else { throw NativeCatalogError.unsupported }
        switch site {
        case .kw: return try await kuwoCategories(kind)
        case .kg: return try await kugouCategories(kind)
        case .tx: return try await qqCategories(kind)
        case .wy: return try await neteaseCategories(kind)
        case .mg: return try await miguCategories(kind)
        case .am:
            // 流派项统一来自 storefront 流派目录，按 Apple 返回顺序整表取回，失败向 UI 传播（空态＋重试）。
            // 榜单分类 = 固定三类 + 流派歌曲榜（id 供榜单请求参数映射）；歌单分类 = 全部流派。
            var genres: [CatalogCategory] = []
            var page = 1
            repeat {
                let result = try await appleMusic.genres(query: CatalogQuery(page: page, pageSize: 100))
                genres.append(contentsOf: result.items)
                guard result.hasMore else { break }
                page += 1
            } while page <= Int.max / 100
            guard kind == .playlist else {
                return [CatalogCategory(id: "most-played-songs", name: "热门歌曲"),
                        CatalogCategory(id: "most-played-albums", name: "热门专辑"),
                        CatalogCategory(id: "daily-global-top-charts", name: "每日全球")]
                    + genres.map { CatalogCategory(id: "genre.\($0.id)", name: $0.name) }
            }
            return genres
        }
    }

    private func cachedPage(_ operation: CatalogOperation, _ site: MusicSite, _ kind: CatalogKind, query: CatalogQuery, key: String) async throws -> CatalogPage {
        guard query.page > 0, (1...100).contains(query.pageSize), query.page <= Int.max / query.pageSize else { throw NativeCatalogError.malformed }
        // MusicKit resolves the account storefront for each request; never reuse another storefront's cache.
        if site == .am { return try await appleMusic.page(operation, kind: kind, query: query) }
        let key = "\(site.rawValue):\(kind.rawValue):\(key):\(query.page):\(query.pageSize):\(query.category):\(query.sort)"
        if let existing = await cache.lookup(key) { return existing }
        let result = try await items(operation, site, kind, query: query)
        try Task.checkCancellation()
        await cache.save(result, for: key)
        return result
    }

    private func items(_ operation: CatalogOperation, _ site: MusicSite, _ kind: CatalogKind, query: CatalogQuery) async throws -> CatalogPage {
        let page = try await rows(operation, site, query: query)
        let rows = page.rows
        var seen = Set<String>()
        let items = rows.compactMap { row -> CatalogItem? in
            var item = switch site {
            case .kw: Self.kuwoItem(row, kind)
            case .kg: Self.kugouItem(row, kind)
            case .tx: Self.qqItem(row, kind)
            case .wy: Self.neteaseItem(row, kind)
            case .mg: Self.miguItem(row, kind)
            case .am: AppleMusicCatalog.item(row, kind: kind)
            }
            guard !item.key.isEmpty, !item.title.isEmpty, seen.insert(item.key).inserted else { return nil }
            if kind == .song, let duration = item.fields["duration"], !duration.isEmpty {
                if let seconds = Int(duration), seconds >= 0 {
                    item.fields["interval"] = String(format: "%02lld:%02lld", Int64(seconds / 60), Int64(seconds % 60))
                } else if duration.contains(":") { item.fields["interval"] = duration }
            }
            return item
        }
        guard rows.isEmpty || !items.isEmpty else { throw NativeCatalogError.malformed }
        return CatalogPage(items: items, total: page.total, hasMore: page.hasMore)
    }

    private func rows(_ operation: CatalogOperation, _ site: MusicSite, query: CatalogQuery) async throws -> CatalogRowsPage {
        switch site {
        case .kw: try await kuwo(operation, query: query)
        case .kg: try await kugou(operation, query: query)
        case .tx: try await qq(operation, query: query)
        case .wy: try await netease(operation, query: query)
        case .mg: try await migu(operation, query: query)
        case .am: throw NativeCatalogError.unsupported
        }
    }

    func get(_ endpoint: String, _ params: [String: String] = [:], referer: String? = nil, headers: [String: String] = [:]) async throws -> CatalogRow {
        guard var parts = URLComponents(string: endpoint), parts.scheme == "https" else { throw NativeCatalogError.malformed }
        if !params.isEmpty {
            parts.queryItems = params.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            // Many of the endpoints decode the query as application/x-www-form-urlencoded.
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = parts.url else { throw NativeCatalogError.malformed }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(referer, forHTTPHeaderField: "Referer")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        return try await send(request)
    }

    func post(_ endpoint: String, body: Data, headers: [String: String] = [:]) async throws -> CatalogRow {
        guard let url = URL(string: endpoint), url.scheme == "https" else { throw NativeCatalogError.malformed }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        return try await send(request)
    }

    private func send(_ request: URLRequest) async throws -> CatalogRow {
        try Task.checkCancellation()
        let data: Data, response: URLResponse
        do {
            do { (data, response) = try await transport(request) }
            catch let error as URLError where [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost].contains(error.code) {
                // Route transitions (Wi-Fi↔cellular, VPN tunnel up/down) fail the first
                // connect-phase attempt before the new route is ready; these fail fast,
                // so one immediate retry absorbs them without masking persistent failures.
                try await Task.sleep(nanoseconds: 400_000_000)
                (data, response) = try await transport(request)
            }
        }
        catch let error as URLError {
            if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
            if error.code == .notConnectedToInternet { throw NativeCatalogError.offline }
            throw NativeCatalogError.unavailable
        } catch is CancellationError { throw CancellationError() }
        catch { throw NativeCatalogError.unavailable }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw NativeCatalogError.unavailable }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? CatalogRow else { throw NativeCatalogError.malformed }
        return json
    }

}

typealias CatalogRow = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func at(_ path: String) -> Any? {
        path.split(separator: ".").reduce(self as Any?) { value, key in (value as? CatalogRow)?[String(key)] }
    }

    func text(_ paths: String...) -> String {
        for path in paths {
            switch at(path) {
            case let value as String where !value.isEmpty: return value.trimmingCharacters(in: .whitespacesAndNewlines)
            case let value as NSNumber: return value.stringValue
            default: continue
            }
        }
        return ""
    }

    func list(_ path: String, emptyWhen count: String? = nil) throws -> [CatalogRow] {
        if let rows = at(path) as? [CatalogRow] { return rows }
        if let count, text(count) == "0", at(path) == nil || at(path) is NSNull { return [] }
        throw NativeCatalogError.malformed
    }

    func check(_ key: String, equals success: String) throws {
        guard !text(key).isEmpty else { throw NativeCatalogError.malformed }
        guard text(key) == success else { throw NativeCatalogError.unavailable }
    }

    func names(_ path: String, _ key: String = "name") -> String {
        (at(path) as? [CatalogRow] ?? []).map { $0.text(key) }.filter { !$0.isEmpty }.joined(separator: "、")
    }
}

func catalogArtwork(_ value: String) -> URL? {
    let image = value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "{size}", with: "480")
    guard !image.contains(where: { $0.isWhitespace }),
          var parts = URLComponents(string: image), let host = parts.host, !host.isEmpty,
          parts.user == nil, parts.password == nil,
          [nil, "http", "https"].contains(parts.scheme) else { return nil }
    // Old Kuwo CDN aliases serve images over HTTP but fail TLS; the canonical host serves the same path.
    for alias in ["kwcdn", "sycdn"] {
        for number in 1...4 where host.lowercased() == "img\(number).\(alias).kuwo.cn" {
            parts.host = "img\(number).kuwo.cn"
        }
    }
    parts.scheme = "https"
    return parts.url
}

// Legacy user sources consume types/_types; store structured values as JSON in the string field bag.
func catalogQualities(_ entries: [(String, String, String)]) -> [String: String] {
    var lookup = [String: [String: String]](), ordered = [[String: String]]()
    for (quality, size, hash) in entries where !quality.isEmpty && lookup[quality] == nil {
        let display = Double(size).map { String(format: "%.2fM", $0 / 1048576) } ?? size
        var info = ["size": display]
        if !hash.isEmpty { info["hash"] = hash }
        lookup[quality] = info
        info["type"] = quality
        ordered.append(info)
    }
    func json(_ value: Any) -> String { (try? JSONSerialization.data(withJSONObject: value)).flatMap { String(data: $0, encoding: .utf8) } ?? "" }
    return ["types": json(ordered), "_types": json(lookup)]
}
