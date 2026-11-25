import Foundation

extension NativeCatalog {
    func kugou(_ operation: CatalogOperation, query: CatalogQuery = .init()) async throws -> CatalogRowsPage {
        let mobile = "https://mobiles.kugou.com/api/"
        let endpoint: String, params: [String: String], path: String
        switch operation {
        case let .search(.song, text):
            endpoint = "https://songsearch.kugou.com/song_search_v2"
            params = ["keyword": text, "page": String(query.page), "pagesize": String(query.pageSize), "userid": "0", "clientver": "",
                      "platform": "WebFilter", "filter": "2", "iscorrection": "1", "privilege_filter": "0", "area_code": "1"]
            path = "data.lists"
        case let .search(kind, text):
            endpoint = mobile + "v3/search/" + (kind == .artist ? "singer" : "album")
            params = ["keyword": text, "page": String(query.page), "pagesize": String(query.pageSize)]
            path = kind == .artist ? "data" : "data.info"
        case .hot:
            let hot = try await get("https://msearch.kugou.com/api/v3/search/hot_tab",
                ["appid": "1005", "clientver": "10026", "plat": "0", "signature": "ee44edb9d7155821412d220bcaf509dd"],
                headers: ["mid": UUID().uuidString.replacingOccurrences(of: "-", with: ""), "dfid": "-", "clienttime": String(Int(Date().timeIntervalSince1970))])
            try hot.check("status", equals: "1")
            return .slice(try hot.list("data.list").flatMap { try $0.list("keywords") }, query: query)
        case .collections(.board):
            endpoint = mobile + "v5/rank/list"; path = "data.info"
            params = ["version": "9108", "plat": "0", "showtype": "2", "parentid": "0", "apiver": "6", "area_code": "1", "withsong": "1"]
        case .collections(.playlist):
            let sort = ["hot": "6", "new": "7", "hot_collect": "3", "rise": "8"][query.sort] ?? "6"
            let info = try await kugouPlaylistData(["is_smarty": "1", "cdn": "cdn", "t": sort, "c": query.category])
            let data = try await kugouPlaylistData(["is_ajax": "1", "cdn": "cdn", "t": sort, "c": query.category,
                                                  "p": String(query.page), "pagesize": String(query.pageSize)])
            let rows = try data.list("special_db")
            return CatalogRowsPage(rows, query: query, total: Int(info.text("data.params.total")), hasMore: rows.isEmpty ? false : nil)
        case let .tracks(item):
            let route: (String, String) = switch item.kind {
            case .artist: ("v5/singer/song", "singerid")
            case .album: ("v3/album/song", "albumid")
            case .playlist: ("v3/special/song", "specialid")
            case .board: ("v3/rank/song", "rankid")
            default: throw NativeCatalogError.unsupported
            }
            endpoint = mobile + route.0; path = "data.info"
            var detail = [route.1: item.key, "page": String(query.page), "pagesize": String(query.pageSize)]
            if item.kind == .board || item.kind == .album {
                detail.merge(["version": "9108", "plat": "0", "area_code": item.kind == .album ? "0" : "1", "with_res_tag": "0"]) { _, value in value }
            }
            if item.kind == .board { detail["ranktype"] = "1"; detail["show_portrait_mv"] = "1" }
            params = detail
        default: throw NativeCatalogError.unsupported
        }
        let data = try await get(endpoint, params)
        try data.check("status", equals: "1")
        if data["error_code"] != nil { try data.check("error_code", equals: "0") }
        if data["errcode"] != nil { try data.check("errcode", equals: "0") }
        if case .search(.artist, _) = operation, data["data"] is NSNull { return CatalogRowsPage([], query: query, total: 0) }
        let rows = try data.list(path, emptyWhen: "data.total")
        if case .collections(.board) = operation {
            guard query.category.isEmpty else { return CatalogRowsPage([], query: query, total: 0) }
            return .slice(rows.filter { $0["isvol"] == nil || $0.text("isvol") == "1" }, query: query)
        }
        // Singer search returns a complete array, without a paging envelope.
        if case .search(.artist, _) = operation { return .slice(rows, query: query) }
        let total = Int(data.text("data.total"))
        let hasMore: Bool? = rows.isEmpty || data.text("data.has_next") == "0" ? false : nil
        return CatalogRowsPage(rows, query: query, total: total, hasMore: hasMore)
    }

    private func kugouPlaylistData(_ params: [String: String]) async throws -> CatalogRow {
        // The upstream virtual host has no matching TLS certificate; use Kugou's valid TLS host.
        let data = try await get("https://www2.kugou.com/yueku/v9/special/getSpecial", params, headers: ["Host": "www2.kugou.kugou.com"])
        try data.check("status", equals: "1")
        return data
    }

    func kugouCategories(_ kind: CatalogKind) async throws -> [CatalogCategory] {
        if kind == .board { return [] }
        guard kind == .playlist else { throw NativeCatalogError.unsupported }
        let data = try await kugouPlaylistData(["is_smarty": "1"])
        guard let groups = data.at("data.tagids") as? [String: CatalogRow] else { throw NativeCatalogError.malformed }
        return try groups.sorted { (Int($0.value.text("id")) ?? 0) < (Int($1.value.text("id")) ?? 0) }.flatMap { name, group in
            try group.list("data").compactMap { tag in
                guard !tag.text("id").isEmpty, !tag.text("name").isEmpty else { return nil }
                return CatalogCategory(id: tag.text("id"), name: tag.text("name"), group: name)
            }
        }
    }

    static func kugouItem(_ row: CatalogRow, _ kind: CatalogKind) -> CatalogItem {
        let id: String, name: String
        var singer = row.text("SingerName", "singername", "username", "nickname"), fields = [String: String]()
        switch kind {
        case .song:
            let hash = row.text("FileHash", "hash")
            let audio = row.text("Audioid", "AudioID", "audio_id")
            id = hash.isEmpty ? "" : hash.uppercased()
            let parts = row.text("filename").components(separatedBy: " - ")
            let song = row.text("OriSongName", "SongName", "songname")
            name = song.isEmpty ? (parts.count > 1 ? parts.dropFirst().joined(separator: " - ") : parts[0]) : song
            if singer.isEmpty { singer = row.names("Singers") }
            if singer.isEmpty { singer = row.names("authors", "author_name") }
            if singer.isEmpty, parts.count > 1 { singer = parts[0] }
            let specs = [("128k", "FileHash", "hash", "FileSize", "filesize"), ("320k", "HQFileHash", "320hash", "HQFileSize", "320filesize"),
                         ("flac", "SQFileHash", "sqhash", "SQFileSize", "sqfilesize"), ("flac24bit", "ResFileHash", "hash_high", "ResFileSize", "filesize_high")]
            fields = catalogQualities(specs.compactMap { quality, upper, lower, size, altSize in
                let value = row.text(upper, lower)
                return value.isEmpty ? nil : (quality, row.text(size, altSize), value)
            })
            fields["hash"] = hash
            fields["songmid"] = audio
            fields["albumId"] = row.text("AlbumID", "album_id", "albumid")
            fields["albumAudioId"] = row.text("ID", "album_audio_id")
            fields["duration"] = row.text("Duration", "duration")
        case .artist: id = row.text("singerid"); name = row.text("singername"); singer = ""
        case .album: id = row.text("albumid"); name = row.text("albumname")
        case .board: id = row.text("rankid"); name = row.text("rankname")
        case .playlist: id = row.text("specialid"); name = row.text("specialname")
        }
        return CatalogItem(site: .kg, kind: kind, key: id, title: name, subtitle: singer, album: row.text("AlbumName", "album_name", "remark"),
                           artwork: catalogArtwork(row.text("imgurl", "img", "album_sizable_cover", "banner7url")), fields: fields)
    }
}
