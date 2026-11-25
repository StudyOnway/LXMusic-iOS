import Foundation

extension NativeCatalog {
    func migu(_ operation: CatalogOperation, query: CatalogQuery = .init()) async throws -> CatalogRowsPage {
        guard query.page > 0, query.pageSize > 0 else { throw NativeCatalogError.malformed }
        switch operation {
        case let .search(kind, text):
            return try await miguSearch(kind, text: text, query: query)
        case .hot:
            let data = try await get("https://jadeite.migu.cn/music_search/v3/search/hotword")
            try data.check("code", equals: "000000")
            let groups = try data.list("data.hotwords")
            let words = try groups.flatMap { try $0.list("hotwordList") }.filter { $0.text("resourceType") == "song" }
            return .slice(words, query: query)
        case .collections(.board):
            let data = try await miguGet("pc/bmw/rank/rank-index/v1.0")
            let tree = try data.list("data.contents")
            let rows = Self.miguBoards(tree, category: query.category)
            return .slice(rows, query: query)
        case .collections(.playlist):
            if query.category.isEmpty {
                // The recommendation dashboard ignores pageNo and has no advancing continuation.
                let data = try await miguGet("pc/bmw/page-data/playlist-square-recommend/v1.0", ["templateVersion": "2", "pageNo": "1"])
                return .slice(try Self.miguPlaylists(data), query: query)
            }
            return try await miguWindow(query, size: 30) { page in
                let data = try await miguGet("pc/v1.0/template/musiclistplaza-listbytag/release", [
                    "templateVersion": "2", "tagId": query.category, "pageNumber": String(page)
                ])
                let rows = try Self.miguPlaylists(data)
                var more: Bool?
                if data.at("data.nextPageUrl") != nil {
                    let next = URLComponents(string: data.text("data.nextPageUrl"))?.queryItems?
                        .first { $0.name == "pageNumber" }?.value.flatMap(Int.init)
                    more = next.map { $0 > page } ?? false
                }
                return (rows, Int(data.text("data.totalCount")), more)
            }
        case let .tracks(item):
            guard !item.key.isEmpty else { throw NativeCatalogError.malformed }
            switch item.kind {
            case .board:
                let data = try await miguGet("MIGUM2.0/v1.0/content/querycontentbyId.do", ["columnId": item.key, "needAll": "0"])
                return .slice(try data.list("columnInfo.contents", emptyWhen: "columnInfo.contentsCount"), query: query)
            case .album:
                // queryAlbumSong always returns 50 songs per upstream page, ignoring pageSize.
                return try await miguWindow(query, size: 50) { page in
                    let data = try await miguGet("MIGUM2.0/v1.0/content/queryAlbumSong", ["albumId": item.key, "pageNo": String(page)])
                    if let body = data["data"] as? CatalogRow, body.isEmpty { return ([], nil, false) }
                    return (try data.list("data.songList", emptyWhen: "data.totalCount"), Int(data.text("data.totalCount")), nil)
                }
            case .playlist, .artist:
                let playlist = item.kind == .playlist
                let endpoint = playlist ? "MIGUM3.0/resource/playlist/song/v2.0" : "MIGUM2.0/v1.0/content/singer_songs.do"
                var params = [playlist ? "playlistId" : "singerId": item.key,
                              "pageNo": String(query.page), "pageSize": String(query.pageSize)]
                if !playlist { params["resourceType"] = "2" }
                let data = try await miguGet(endpoint, params)
                let count = playlist ? "data.totalCount" : "songNum"
                let rows = try data.list(playlist ? "data.songList" : "songlist", emptyWhen: count)
                return CatalogRowsPage(rows, query: query, total: Int(data.text(count)), hasMore: rows.isEmpty ? false : nil)
            default: throw NativeCatalogError.unsupported
            }
        default: throw NativeCatalogError.unsupported
        }
    }

    func miguCategories(_ kind: CatalogKind) async throws -> [CatalogCategory] {
        if kind == .board {
            let data = try await miguGet("pc/bmw/rank/rank-index/v1.0")
            var categories = [CatalogCategory]()
            func visit(_ rows: [CatalogRow]) {
                for row in rows where row.text("rankId").isEmpty {
                    let children = row["contents"] as? [CatalogRow] ?? []
                    let name = row.text("style", "title")
                    if !name.isEmpty, !Self.miguBoards(children).isEmpty {
                        categories.append(CatalogCategory(id: row.text("view", "style", "title"), name: name))
                    }
                    visit(children)
                }
            }
            visit(try data.list("data.contents"))
            var seen = Set<String>()
            return categories.filter { seen.insert($0.id).inserted }
        }
        guard kind == .playlist else { return [] }
        let data = try await miguGet("pc/v1.0/template/musiclistplaza-taglist/release")
        var result = [CatalogCategory](), seen = Set<String>()
        for group in try data.list("data") {
            for row in try group.list("content") {
                guard let texts = row["texts"] as? [String], texts.count >= 2,
                      !texts[0].isEmpty, !texts[1].isEmpty else { throw NativeCatalogError.malformed }
                if seen.insert(texts[1]).inserted {
                    result.append(CatalogCategory(id: texts[1], name: texts[0], group: group.text("header.title")))
                }
            }
        }
        return result
    }

    private func miguGet(_ endpoint: String, _ params: [String: String] = [:]) async throws -> CatalogRow {
        let data = try await get("https://app.c.nf.migu.cn/" + endpoint, params, referer: "https://m.music.migu.cn/", headers: [
            "channel": "0146921",
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 13_2_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/13.0.3 Mobile/15E148 Safari/604.1"
        ])
        try data.check("code", equals: "000000")
        return data
    }

    private func miguSearch(_ kind: CatalogKind, text: String, query: CatalogQuery) async throws -> CatalogRowsPage {
        guard [.song, .album, .artist].contains(kind) else { throw NativeCatalogError.unsupported }
        let type = kind == .artist ? "singer" : kind.rawValue
        let switches = ["song", "album", "singer", "tagSong", "mvSong", "bestShow", "songlist", "lyricSong"].map { key in
            let enabled = key == type || (kind == .song && (key == "tagSong" || key == "bestShow"))
            return "\"\(key)\":\(enabled ? 1 : 0)"
        }.joined(separator: ",")
        let data = try await get("https://jadeite.migu.cn/music_search/v3/search/searchAll", [
            "text": text, "pageNo": String(query.page), "pageSize": String(query.pageSize),
            "searchSwitch": "{" + switches + "}", "isCorrect": "0", "isCopyright": "1", "sort": "0", "sid": "USS"
        ], headers: Self.miguSearchHeaders(text))
        try data.check("code", equals: "000000")
        let prefix = type + "ResultData"
        let total = Int(data.text(prefix + ".totalCount"))
        let rows: [CatalogRow], consumed: Int
        if kind == .song, let groups = data.at(prefix + ".resultList") as? [[CatalogRow]] {
            var seen = Set<String>()
            rows = groups.flatMap { $0 }.filter {
                let copyright = $0.text("copyrightId")
                return !$0.text("songId").isEmpty && !copyright.isEmpty && seen.insert(copyright).inserted
            }
            consumed = groups.count
        } else {
            rows = try data.list(prefix + ".result", emptyWhen: prefix + ".totalCount")
            consumed = rows.count
        }
        // Pagination counts result groups before filtering duplicate/unavailable copyrights.
        let more = consumed > 0 && (total.map { query.offset + consumed < $0 } ?? (consumed >= query.pageSize))
        return CatalogRowsPage(rows, query: query, total: total, hasMore: more)
    }

    static func miguSearchHeaders(_ text: String, timestamp: String = String(Int64(Date().timeIntervalSince1970 * 1000))) -> [String: String] {
        let device = "963B7AA0D21511ED807EE5846EC87D20"
        let sign = miguMD5(text + "6cdc72a439cef99a3418d2a78aa28c73yyapp2d16148780a1dcc7408e06336b98cfd50" + device + timestamp)
        return ["uiVersion": "A_music_3.6.1", "deviceId": device, "timestamp": timestamp, "sign": sign, "channel": "0146921",
                "User-Agent": "Mozilla/5.0 (Linux; U; Android 11.0.0; zh-cn; MI 11 Build/OPR1.170623.032) AppleWebKit/534.30 (KHTML, like Gecko) Version/4.0 Mobile Safari/534.30"]
    }

    private func miguWindow(_ query: CatalogQuery, size: Int,
                            load: (Int) async throws -> (rows: [CatalogRow], total: Int?, more: Bool?)) async throws -> CatalogRowsPage {
        var page = query.offset / size + 1, skip = query.offset % size
        var rows = [CatalogRow](), total: Int?, more = false
        repeat {
            let batch = try await load(page)
            total = batch.total ?? total
            let available = Array(batch.rows.dropFirst(skip))
            let count = min(query.pageSize - rows.count, available.count)
            rows.append(contentsOf: available.prefix(count))
            let upstreamMore = !batch.rows.isEmpty && (batch.more ?? total.map { (page - 1) * size + batch.rows.count < $0 } ?? (batch.rows.count >= size))
            more = count < available.count || upstreamMore
            if rows.count == query.pageSize || !upstreamMore { break }
            page += 1
            skip = 0
        } while true
        return CatalogRowsPage(rows, query: query, total: total, hasMore: more)
    }

    private static func miguBoards(_ tree: [CatalogRow], category: String = "") -> [CatalogRow] {
        var seen = Set<String>()
        func visit(_ rows: [CatalogRow], selected: Bool) -> [CatalogRow] {
            rows.flatMap { row -> [CatalogRow] in
                let matches = selected || row.text("view", "style", "title") == category
                let id = row.text("rankId")
                if !id.isEmpty { return matches && seen.insert(id).inserted ? [row] : [] }
                return visit(row["contents"] as? [CatalogRow] ?? [], selected: matches)
            }
        }
        return visit(tree, selected: category.isEmpty)
    }

    private static func miguPlaylists(_ data: CatalogRow) throws -> [CatalogRow] {
        let tree: [CatalogRow]
        if data.at("data.contents") != nil { tree = try data.list("data.contents") }
        else { tree = try data.list("data.contentItemList") }
        var seen = Set<String>()
        func leaves(_ rows: [CatalogRow]) -> [CatalogRow] {
            rows.flatMap { row -> [CatalogRow] in
                let id = row.text("resId", "logEvent.contentId")
                if row.text("resType", "logEvent.contentType") == "2021", !id.isEmpty {
                    return seen.insert(id).inserted ? [row] : []
                }
                return leaves((row["contents"] ?? row["itemList"]) as? [CatalogRow] ?? [])
            }
        }
        return leaves(tree)
    }

    static func miguItem(_ input: CatalogRow, _ kind: CatalogKind) -> CatalogItem {
        let row = input["objectInfo"] as? CatalogRow ?? input
        let id: String, title: String
        var fields = [String: String](), singer = row.text("singer")
        var album = row.text("album"), image = row.text("img3", "img2", "img1", "imageUrl", "img")
        if image.isEmpty { image = ((row["albumImgs"] ?? row["imgItems"]) as? [CatalogRow])?.first?.text("img") ?? "" }
        if image.hasPrefix("/") && !image.hasPrefix("//") { image = "https://d.musicapp.migu.cn" + image }
        switch kind {
        case .song:
            id = row.text("songId", "id"); title = row.text("songName", "name")
            for key in ["singers", "artists", "singerList"] where singer.isEmpty { singer = row.names(key) }
            let nestedAlbum = (row["albums"] as? [CatalogRow])?.first
            if album.isEmpty { album = nestedAlbum?.text("name") ?? "" }
            let rates = (row["newRateFormats"] ?? row["audioFormats"]) as? [CatalogRow] ?? []
            fields = catalogQualities(rates.compactMap { rate in
                guard let quality = ["PQ": "128k", "HQ": "320k", "SQ": "flac", "ZQ": "flac24bit", "ZQ24": "flac24bit"][rate.text("formatType")] else { return nil }
                return (quality, rate.text("size", "androidSize", "asize", "isize"), "")
            })
            fields["songmid"] = id
            fields["copyrightId"] = row.text("copyrightId")
            fields["contentId"] = row.text("contentId")
            fields["albumId"] = row.text("albumId").isEmpty ? nestedAlbum?.text("id") : row.text("albumId")
            fields["lrcUrl"] = row.text("lrcUrl", "lyricUrl")
            fields["mrcUrl"] = row.text("mrcUrl", "mrcurl")
            fields["trcUrl"] = row.text("trcUrl")
            fields["duration"] = row.text("duration", "length")
        case .album, .artist: id = row.text("id"); title = row.text("name")
        case .board: id = row.text("rankId"); title = row.text("rankName")
        case .playlist: id = row.text("resId", "logEvent.contentId"); title = row.text("txt", "title")
        }
        return CatalogItem(site: .mg, kind: kind, key: id, title: title, subtitle: singer, album: album, artwork: catalogArtwork(image), fields: fields)
    }
}

// The upstream search protocol requires MD5; keep signing available on non-Apple test hosts too.
private func miguMD5(_ text: String) -> String {
    var bytes = Array(text.utf8)
    let bitCount = UInt64(bytes.count) * 8
    bytes.append(0x80)
    while bytes.count % 64 != 56 { bytes.append(0) }
    for shift in stride(from: 0, to: 64, by: 8) { bytes.append(UInt8(truncatingIfNeeded: bitCount >> shift)) }
    let shifts: [UInt32] = [7, 12, 17, 22, 5, 9, 14, 20, 4, 11, 16, 23, 6, 10, 15, 21]
    let constants = (1...64).map { UInt32(abs(sin(Double($0))) * 4_294_967_296) }
    var state: [UInt32] = [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476]
    for start in stride(from: 0, to: bytes.count, by: 64) {
        let words: [UInt32] = (0..<16).map { index in
            let offset = start + index * 4
            return (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << ($1 * 8) }
        }
        var a = state[0], b = state[1], c = state[2], d = state[3]
        for i in 0..<64 {
            let f: UInt32, g: Int
            switch i {
            case 0..<16: f = (b & c) | (~b & d); g = i
            case 16..<32: f = (d & b) | (~d & c); g = (5 * i + 1) % 16
            case 32..<48: f = b ^ c ^ d; g = (3 * i + 5) % 16
            default: f = c ^ (b | ~d); g = (7 * i) % 16
            }
            let value = a &+ f &+ constants[i] &+ words[g]
            let shift = shifts[(i / 16) * 4 + i % 4]
            let next = b &+ ((value << shift) | (value >> (32 - shift)))
            a = d; d = c; c = b; b = next
        }
        state[0] &+= a; state[1] &+= b; state[2] &+= c; state[3] &+= d
    }
    return state.flatMap { word in
        stride(from: 0, to: 32, by: 8).map { UInt8(truncatingIfNeeded: word >> $0) }
    }.map { String(format: "%02x", $0) }.joined()
}
