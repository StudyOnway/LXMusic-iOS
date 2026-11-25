import Foundation

extension NativeCatalog {
    func kuwo(_ operation: CatalogOperation, query: CatalogQuery = .init()) async throws -> CatalogRowsPage {
        let search = "https://search.kuwo.cn/r.s"
        switch operation {
        case let .search(kind, text):
            let type = kind == .song ? "music" : kind.rawValue
            var params = ["ft": type, "all": text, "pn": String(query.page - 1), "rn": String(query.pageSize), "mobi": "1", "encoding": "utf8", "rformat": "json"]
            if kind == .song {
                params.merge(["client": "kt", "uid": "794762570", "ver": "kwplayer_ar_9.2.2.1", "vipver": "1",
                              "show_copyright_off": "1", "newver": "1", "cluster": "0", "strategy": "2012",
                              "vermerge": "1", "issubtitle": "1"]) { _, value in value }
            }
            let data = try await get(search, params)
            let count = data["TOTAL"] == nil ? "total" : "TOTAL"
            if data.text("SHOW") == "0", let total = Int(data.text(count)), total > 0 { throw NativeCatalogError.unavailable }
            let rows = try data.list(kind == .album ? "albumlist" : "abslist", emptyWhen: count)
            return CatalogRowsPage(rows, query: query, total: Int(data.text(count)), hasMore: rows.isEmpty ? false : nil)
        case .hot:
            let data = try await get("https://hotword.kuwo.cn/hotword.s", ["newver": "2", "rformat": "json", "encoding": "utf8", "tabid": "1"])
            try data.check("status", equals: "ok")
            return .slice(try data.list("tagvalue"), query: query)
        case .collections(.board):
            let data = try await get("https://wapi.kuwo.cn/api/pc/bang/list")
            func boards(_ row: CatalogRow, selected: Bool) -> [CatalogRow] {
                let selected = selected || row.text("id") == query.category
                if ["1", "2"].contains(row.text("source")), !row.text("sourceid").isEmpty { return selected ? [row] : [] }
                return (row["child"] as? [CatalogRow] ?? []).flatMap { boards($0, selected: selected) }
            }
            let groups = try data.list("child")
            let rows = groups.flatMap { boards($0, selected: query.category.isEmpty) }
            guard !query.category.isEmpty || groups.isEmpty || !rows.isEmpty else { throw NativeCatalogError.malformed }
            return .slice(rows, query: query)
        case .collections(.playlist):
            var params = ["loginUid": "0", "loginSid": "0", "appUid": "76039576", "pn": String(query.page), "rn": String(query.pageSize)]
            let route: String
            if query.category.isEmpty {
                route = "getRcmPlayList"
                params["order"] = query.sort == "new" ? "new" : "hot"
            } else {
                let tag = query.category.split(separator: "-")
                guard tag.count == 2, tag[1] == "10000" else { throw NativeCatalogError.unsupported }
                route = "getTagPlayList"
                params["id"] = String(tag[0])
            }
            let data = try await get("https://wapi.kuwo.cn/api/pc/classify/playlist/" + route, params)
            try data.check("code", equals: "200")
            let rows = try data.list("data.data", emptyWhen: "data.total")
            return CatalogRowsPage(rows, query: query, total: Int(data.text("data.total")), hasMore: rows.isEmpty ? false : nil)
        case let .tracks(item):
            let data: CatalogRow
            switch item.kind {
            case .board:
                data = try await get("https://kbangserver.kuwo.cn/ksong.s", ["from": "pc", "fmt": "json", "pn": String(query.page - 1), "rn": String(query.pageSize), "type": "bang", "data": "content", "id": item.key, "isbang": "1", "pcmp4": "1", "show_copyright_off": "0"])
            case .playlist:
                data = try await get("https://nplserver.kuwo.cn/pl.svc", ["op": "getlistinfo", "pid": item.key, "pn": String(query.page - 1), "rn": String(query.pageSize), "encode": "utf8", "keyset": "pl2012", "identity": "kuwo", "pcmp4": "1", "newver": "1", "vipver": "MUSIC_9.0.5.0_W1"])
                try data.check("result", equals: "ok")
            case .artist, .album:
                let album = item.kind == .album
                data = try await get(search, ["stype": album ? "albuminfo" : "artist2music", album ? "albumid" : "artistid": item.key, "pn": String(query.page - 1), "rn": String(query.pageSize), "mobi": "1", "encoding": "utf8", "rformat": "json", "client": "kt", "vipver": "MUSIC_9.1.0", "show_copyright_off": "0"])
            default: throw NativeCatalogError.unsupported
            }
            let count = item.kind == .album ? "songnum" : item.kind == .board ? "num" : "total"
            let rows = try data.list("musiclist", emptyWhen: count)
            return CatalogRowsPage(rows, query: query, total: Int(data.text(count, "TOTAL")), hasMore: rows.isEmpty ? false : nil)
        default: throw NativeCatalogError.unsupported
        }
    }

    func kuwoCategories(_ kind: CatalogKind) async throws -> [CatalogCategory] {
        switch kind {
        case .playlist:
            let data = try await get("https://wapi.kuwo.cn/api/pc/classify/playlist/getTagList",
                ["cmd": "rcm_keyword_playlist", "user": "0", "prod": "kwplayer_pc_9.0.5.0", "vipver": "9.0.5.0",
                 "source": "kwplayer_pc_9.0.5.0", "loginUid": "0", "loginSid": "0", "appUid": "76039576"])
            try data.check("code", equals: "200")
            return try data.list("data").flatMap { group in
                try group.list("data").compactMap { tag in
                    // Digest 43 describes editorial zones containing albums/artists as well as playlists.
                    guard tag.text("digest") == "10000", !tag.text("id").isEmpty, !tag.text("name").isEmpty else { return nil }
                    return CatalogCategory(id: tag.text("id") + "-10000", name: tag.text("name"), group: group.text("name"))
                }
            }
        case .board:
            let data = try await get("https://wapi.kuwo.cn/api/pc/bang/list")
            return try data.list("child").compactMap { group in
                guard let children = group["child"] as? [CatalogRow], !children.isEmpty,
                      !group.text("id").isEmpty, !group.text("name").isEmpty else { return nil }
                return CatalogCategory(id: group.text("id"), name: group.text("name"))
            }
        default: throw NativeCatalogError.unsupported
        }
    }

    static func kuwoItem(_ row: CatalogRow, _ kind: CatalogKind) -> CatalogItem {
        let id: String, name: String
        var fields = [String: String]()
        switch kind {
        case .song:
            let rid = row.text("MUSICRID", "musicrid", "id", "rid")
            id = rid.hasPrefix("MUSIC_") ? String(rid.dropFirst(6)) : rid
            name = row.text("SONGNAME", "songname", "name", "NAME")
            let formats = row.text("N_MINFO", "n_minfo", "MINFO", "minfo").components(separatedBy: ";")
            let qualities = formats.compactMap { format -> (String, String, String)? in
                let parts = format.components(separatedBy: ",")
                guard let bitrate = parts.first(where: { $0.hasPrefix("bitrate:") }),
                      let quality = ["128": "128k", "320": "320k", "2000": "flac", "4000": "flac24bit"][String(bitrate.dropFirst(8))] else { return nil }
                return (quality, String((parts.first { $0.hasPrefix("size:") } ?? "").dropFirst(5)).uppercased(), "")
            }
            fields = catalogQualities(qualities)
            fields["songmid"] = id
            fields["albumId"] = row.text("ALBUMID", "albumId", "albumid")
            fields["duration"] = row.text("DURATION", "duration")
        case .album: id = row.text("albumid", "id"); name = row.text("name", "title")
        case .artist: id = row.text("ARTISTID"); name = row.text("ARTIST")
        case .board: id = row.text("sourceid"); name = row.text("name")
        case .playlist: id = row.text("id"); name = row.text("name")
        }
        let artist = row.text("ARTIST", "artist", "uname").replacingOccurrences(of: "&nbsp;", with: " ")
        let artworkKeys: [String] = switch kind {
        case .board: ["pic2", "pic", "pic5", "hts_img", "hts_PICPATH", "pic120", "img"]
        case .playlist: ["img", "pic", "hts_img", "hts_PICPATH", "pic120"]
        default: ["hts_img", "hts_PICPATH", "pic120", "pic", "img", "PICPATH"]
        }
        // Nonempty placeholders must not hide a valid fallback image.
        let artwork = artworkKeys.lazy.compactMap { field -> URL? in
            let value = row.text(field)
            if let url = catalogArtwork(value) { return url }
            guard [.song, .album, .artist].contains(kind),
                  ["120/", "240/", "500/"].contains(where: { value.hasPrefix($0) }),
                  value.range(of: #"^[0-9]+/[A-Za-z0-9/_-]+\.(jpg|png|webp)$"#, options: .regularExpression) != nil else { return nil }
            let directory = kind == .artist ? "starheads" : "albumcover"
            return catalogArtwork("https://img1.kuwo.cn/star/\(directory)/\(value)")
        }.first
        return CatalogItem(site: .kw, kind: kind, key: id, title: name.replacingOccurrences(of: "&nbsp;", with: " "),
                           subtitle: kind == .artist ? "" : artist, album: row.text("ALBUM", "album"),
                           artwork: artwork, fields: fields)
    }
}
