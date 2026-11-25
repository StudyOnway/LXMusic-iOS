import Foundation

extension NativeCatalog {
    func netease(_ operation: CatalogOperation, query: CatalogQuery = .init()) async throws -> CatalogRowsPage {
        guard query.page > 0, query.pageSize > 0 else { throw NativeCatalogError.malformed }
        let endpoint: String, params: [String: String], path: String
        var count: String?
        var unpaged = false
        switch operation {
        case let .search(.song, text):
            return try await neteaseSongSearch(text, query: query)
        case let .search(kind, text):
            guard kind == .album || kind == .artist else { throw NativeCatalogError.unsupported }
            let type = kind == .album ? "10" : "100"
            endpoint = "cloudsearch/pc"
            params = ["s": text, "type": type, "limit": String(query.pageSize), "offset": String(query.offset), "total": String(query.page == 1)]
            path = "result." + kind.rawValue + "s"; count = "result." + kind.rawValue + "Count"
        case .hot:
            endpoint = "search/chart/detail"; params = ["id": "HOT_SEARCH_SONG#@#"]; path = "data.itemList"; unpaged = true
        case .collections(.board):
            guard query.category.isEmpty else { throw NativeCatalogError.unsupported }
            endpoint = "toplist"; params = [:]; path = "list"; unpaged = true
        case .collections(.playlist):
            endpoint = "playlist/list"
            params = ["cat": query.category.isEmpty ? "全部" : query.category,
                      "order": query.sort == "new" ? "new" : "hot", "limit": String(query.pageSize),
                      "offset": String(query.offset), "total": "true"]
            path = "playlists"; count = "total"
        case let .tracks(item):
            guard let id = Int64(item.key), id > 0 else { throw NativeCatalogError.malformed }
            switch item.kind {
            case .board, .playlist:
                return try await neteasePlaylist(item.key, query: query)
            case .album: endpoint = "v1/album/\(id)"; params = [:]; path = "songs"; unpaged = true
            case .artist: endpoint = "artist/\(id)"; params = [:]; path = "hotSongs"; unpaged = true
            default: throw NativeCatalogError.unsupported
            }
        default: throw NativeCatalogError.unsupported
        }
        let data = try await neteaseGet(endpoint, params)
        let rows = try data.list(path, emptyWhen: count)
        if unpaged { return .slice(rows, query: query) }
        return CatalogRowsPage(rows, query: query, total: count.flatMap { Int(data.text($0)) },
                               hasMore: data["more"] as? Bool)
    }

    func neteaseCategories(_ kind: CatalogKind) async throws -> [CatalogCategory] {
        // The toplist API exposes boards, but no named grouping taxonomy.
        guard kind == .playlist else { return [] }
        let data = try await neteaseGet("playlist/catalogue")
        let groups = data["categories"] as? CatalogRow ?? [:]
        var seen = Set<String>()
        return try data.list("sub").compactMap { row in
            let name = row.text("name")
            guard !name.isEmpty, seen.insert(name).inserted else { return nil }
            return CatalogCategory(id: name, name: name, group: groups[row.text("category")] as? String ?? "")
        }
    }

    private func neteaseGet(_ endpoint: String, _ params: [String: String] = [:]) async throws -> CatalogRow {
        let data = try await get("https://music.163.com/api/" + endpoint, params, referer: "https://music.163.com/", headers: [
            "origin": "https://music.163.com",
            "User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/60.0.3112.90 Safari/537.36"
        ])
        try data.check("code", equals: "200")
        return data
    }

    private func neteaseSongSearch(_ text: String, query: CatalogQuery) async throws -> CatalogRowsPage {
        var rows = [CatalogRow](), total: Int?, more = false
        repeat {
            let offset = query.offset + rows.count
            let data = try await neteaseGet("search/song/list/page", [
                "keyword": text, "needCorrect": "1", "channel": "typing", "scene": "normal",
                "offset": String(offset), "limit": String(query.pageSize - rows.count), "total": String(offset == 0)
            ])
            // Some deployments still return the cloudsearch response shape.
            let modern = data["data"] != nil
            let batch = try data.list(modern ? "data.resources" : "result.songs",
                                      emptyWhen: modern ? "data.totalCount" : "result.songCount")
            let songs = try batch.map { row -> CatalogRow in
                if !modern { return row }
                guard let song = row.at("baseInfo.simpleSongData") as? CatalogRow else { throw NativeCatalogError.malformed }
                return song
            }
            total = Int(data.text(modern ? "data.totalCount" : "result.songCount")) ?? total
            rows.append(contentsOf: songs.prefix(query.pageSize - rows.count))
            more = !batch.isEmpty && ((data.at("data.hasMore") as? Bool)
                ?? total.map { offset + batch.count < $0 } ?? (batch.count >= query.pageSize))
            // This endpoint can cap a response below the requested limit; advance by actual consumption.
        } while rows.count < query.pageSize && more
        return CatalogRowsPage(rows, query: query, total: total, hasMore: more)
    }

    private func neteasePlaylist(_ id: String, query: CatalogQuery) async throws -> CatalogRowsPage {
        let data = try await neteaseGet("v6/playlist/detail", ["id": id, "n": "100000", "s": "8"])
        guard let trackIDs = data.at("playlist.trackIds") as? [CatalogRow] else {
            let tracks = try data.list("playlist.tracks", emptyWhen: "playlist.trackCount")
            guard Int(data.text("playlist.trackCount")) == tracks.count else { throw NativeCatalogError.malformed }
            return .slice(tracks, query: query)
        }
        let ids = try trackIDs.dropFirst(query.offset).prefix(query.pageSize).map { row -> String in
            let id = row.text("id")
            guard let number = Int64(id), number > 0 else { throw NativeCatalogError.malformed }
            return id
        }
        var songs = [String: CatalogRow]()
        // Bound URL size while preserving the trackIds order, including unavailable/missing details.
        for start in stride(from: 0, to: ids.count, by: 200) {
            let batch = Array(ids.dropFirst(start).prefix(200))
            let details = try await neteaseGet("v3/song/detail", [
                "c": "[" + batch.map { "{\"id\":\($0)}" }.joined(separator: ",") + "]",
                "ids": "[" + batch.joined(separator: ",") + "]"
            ])
            let privileges = details["privileges"] as? [CatalogRow] ?? []
            for var song in try details.list("songs") {
                let key = song.text("id")
                if let privilege = privileges.first(where: { $0.text("id") == key }) { song["privilege"] = privilege }
                songs[key] = song
            }
        }
        return CatalogRowsPage(ids.compactMap { songs[$0] }, query: query, total: trackIDs.count,
                               hasMore: query.offset + ids.count < trackIDs.count)
    }

    static func neteaseItem(_ row: CatalogRow, _ kind: CatalogKind) -> CatalogItem {
        let id = row.text("idStr", "id")
        var fields = [String: String](), subtitle = row.text("creator.nickname", "artist.name", "updateFrequency")
        if kind == .song {
            subtitle = row.names("ar")
            if subtitle.isEmpty { subtitle = row.names("artists") }
            let formats = [("128k", "l"), ("320k", "h"), ("flac", "sq"), ("flac24bit", "hr")]
            let maxBitrate = Int(row.text("privilege.maxbr")) ?? 0
            fields = catalogQualities(formats.compactMap { quality, key in
                let size = row.text(key + ".size")
                let supported = quality == "flac24bit" ? row.text("privilege.maxBrLevel") == "hires"
                    : maxBitrate >= (quality == "flac" ? 999000 : quality == "320k" ? 320000 : 128000)
                return (Int64(size) ?? 0) > 0 || supported ? (quality, size, "") : nil
            })
            fields["songmid"] = id
            fields["albumId"] = row.text("al.id", "album.id")
            if let ms = Int(row.text("dt", "duration")) { fields["duration"] = String(ms / 1000) }
        }
        return CatalogItem(site: .wy, kind: kind, key: id, title: row.text("name"), subtitle: subtitle, album: row.text("al.name", "album.name"),
                           artwork: catalogArtwork(row.text("al.picUrl", "album.picUrl", "coverImgUrl", "picUrl", "img1v1Url")), fields: fields)
    }
}
