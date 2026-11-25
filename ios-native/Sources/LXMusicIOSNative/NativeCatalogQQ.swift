import Foundation

extension NativeCatalog {
    func qq(_ operation: CatalogOperation, query: CatalogQuery = .init()) async throws -> CatalogRowsPage {
        let module: String, method: String, params: CatalogRow, path: String
        var comm: CatalogRow = ["ct": 19, "cv": 1859]
        var totalPath = ""
        switch operation {
        case let .search(kind, text):
            module = "music.search.SearchCgiService"; method = "DoSearchForQQMusicDesktop"
            comm = ["_channelid": "0", "_os_version": "6.2.9200-2", "ct": "19", "cv": "2151",
                    "guid": "1F70E520B2EAA7D25E11760783C53CA9", "patch": "118", "psrf_access_token_expiresAt": 0,
                    "psrf_qqaccess_token": "", "psrf_qqopenid": "", "psrf_qqunionid": "", "tmeAppID": "qqmusic",
                    "tmeLoginType": 0, "uin": "0", "wid": "7223299733393904640"]
            let searchID = UUID().uuidString.replacingOccurrences(of: "-", with: "") + String(format: "%05d", Int.random(in: 0..<100000))
            params = ["query": text, "num_per_page": query.pageSize, "page_num": query.page,
                      "search_type": kind == .album ? 2 : kind == .artist ? 1 : 0,
                      "grp": 1, "remoteplace": "txt.newclient.top", "searchid": searchID]
            path = "body." + (kind == .artist ? "singer" : kind.rawValue) + ".list"
            totalPath = "meta.sum"
        case .hot:
            module = "tencent_musicsoso_hotkey.HotkeyService"; method = "GetHotkeyForQQMusicPC"
            params = ["uin": 0]; path = "vec_hotkey"
        case .collections(.board):
            module = "musicToplist.ToplistInfoServer"; method = "GetAll"; params = [:]; path = "group"
            comm = ["ct": 20, "cv": 1859]
        case .collections(.playlist):
            comm = ["cv": 1602, "ct": 20]
            if query.category.isEmpty && query.sort == "recommend" {
                module = "music.playlist.PlaylistSquare"; method = "GetRecommendWhole"
                params = ["IsReqFeed": true, "FeedReq": ["From": query.offset, "Size": query.pageSize]]
                path = "FeedRsp.List"; totalPath = "FeedRsp.FromLimit"
            } else {
                guard let id = Int(query.category.isEmpty ? (query.sort == "new" ? "2" : "3") : query.category) else { throw NativeCatalogError.malformed }
                module = "playlist.PlayListCategoryServer"; method = "get_category_content"
                params = ["titleid": id, "caller": "0", "category_id": id, "size": query.pageSize, "page": query.page - 1, "use_page": 1]
                path = "content.v_item"; totalPath = "content.total_cnt"
            }
        case let .tracks(item):
            switch item.kind {
            case .artist:
                module = "musichall.song_list_server"; method = "GetSingerSongList"
                params = ["singerMid": item.key, "begin": query.offset, "num": query.pageSize, "order": 1]; path = "songList"
                totalPath = "totalNum"
            case .album:
                module = "music.musichallAlbum.AlbumSongList"; method = "GetAlbumSongList"
                params = ["albumMid": item.key, "begin": query.offset, "num": query.pageSize, "order": 2]; path = "songList"
                totalPath = "totalNum"
            case .board:
                guard let id = Int(item.key) else { throw NativeCatalogError.malformed }
                module = "musicToplist.ToplistInfoServer"; method = "GetDetail"
                var detail: CatalogRow = ["topid": id, "offset": query.offset, "num": query.pageSize]
                if !item.subtitle.isEmpty { detail["period"] = item.subtitle }
                params = detail; path = "songInfoList"; totalPath = "data.totalNum"
                comm = ["uin": 0, "format": "json", "ct": 20, "cv": 1859]
            case .playlist:
                guard let id = Int(item.key) else { throw NativeCatalogError.malformed }
                module = "music.srfDissInfo.aiDissInfo"; method = "uniform_get_Dissinfo"
                params = ["disstid": id, "userinfo": 1, "tag": 1, "orderlist": 1, "song_begin": query.offset, "song_num": query.pageSize, "onlysonglist": 0, "enc_host_uin": ""]; path = "songlist"
                totalPath = "total_song_num"
                comm = ["cv": 4747474, "ct": 24, "format": "json", "inCharset": "utf-8", "outCharset": "utf-8", "platform": "yqq.json", "needNewCode": 1, "uin": 0]
            default: throw NativeCatalogError.unsupported
            }
        default: throw NativeCatalogError.unsupported
        }
        let data = try await qqRPC(module, method: method, params: params, comm: comm)
        let countPath = totalPath.isEmpty ? nil : "req.data." + totalPath
        let rows = try data.list("req.data." + path, emptyWhen: countPath)
        if case .collections(.board) = operation {
            let groups = rows.filter { query.category.isEmpty || $0.text("groupId") == query.category }
            return .slice(try groups.flatMap { try $0.list("toplist") }.filter { $0.text("topId") != "201" }, query: query)
        }
        if case .hot = operation { return .slice(rows, query: query) }
        let total = countPath.flatMap { Int(data.text($0)) }
        return CatalogRowsPage(rows, query: query, total: total, hasMore: rows.isEmpty ? false : nil)
    }

    private func qqRPC(_ module: String, method: String, params: CatalogRow, comm: CatalogRow = ["ct": 20, "cv": 1602]) async throws -> CatalogRow {
        let rpc: CatalogRow = ["comm": comm, "req": ["module": module, "method": method, "param": params] as CatalogRow]
        let json = try JSONSerialization.data(withJSONObject: rpc)
        let data: CatalogRow
        if module == "music.search.SearchCgiService" {
            data = try await post("https://u.y.qq.com/cgi-bin/musics.fcg?sign=" + CatalogQQSigning.sign(json), body: json,
                                  headers: ["User-Agent": "QQMusic 14090508(android 12)"])
        } else {
            data = try await get("https://u.y.qq.com/cgi-bin/musicu.fcg", ["data": String(decoding: json, as: UTF8.self)], referer: "https://y.qq.com/")
        }
        try data.check("code", equals: "0")
        try data.check("req.code", equals: "0")
        return data
    }

    func qqCategories(_ kind: CatalogKind) async throws -> [CatalogCategory] {
        switch kind {
        case .playlist:
            let data = try await qqRPC("playlist.PlaylistAllCategoriesServer", method: "get_all_categories", params: ["qq": ""])
            return try data.list("req.data.v_group").flatMap { group in
                try group.list("v_item").compactMap { tag in
                    guard !tag.text("id").isEmpty, !tag.text("name").isEmpty else { return nil }
                    return CatalogCategory(id: tag.text("id"), name: tag.text("name"), group: group.text("group_name"))
                }
            }
        case .board:
            let data = try await qqRPC("musicToplist.ToplistInfoServer", method: "GetAll", params: [:], comm: ["ct": 20, "cv": 1859])
            return try data.list("req.data.group").compactMap { group in
                guard !group.text("groupId").isEmpty, !group.text("groupName").isEmpty else { return nil }
                return CatalogCategory(id: group.text("groupId"), name: group.text("groupName"))
            }
        default: throw NativeCatalogError.unsupported
        }
    }

    static func qqItem(_ input: CatalogRow, _ kind: CatalogKind) -> CatalogItem {
        let row = input["songInfo"] as? CatalogRow ?? input
        let id: String, title: String, artist: String, image: String
        var fields = [String: String]()
        switch kind {
        case .song:
            id = row.text("mid"); title = row.text("title", "name"); artist = row.names("singer")
            let album = row.text("album.mid")
            image = album.isEmpty ? "" : "https://y.gtimg.cn/music/photo_new/T002R500x500M000\(album).jpg"
            let formats = [("128k", "size_128mp3"), ("320k", "size_320mp3"), ("flac", "size_flac"), ("flac24bit", "size_hires")]
            fields = catalogQualities(formats.compactMap { quality, key in
                let size = row.text("file." + key)
                return (Int64(size) ?? 0) > 0 ? (quality, size, "") : nil
            })
            fields["songmid"] = id
            fields["songId"] = row.text("id")
            fields["strMediaMid"] = row.text("file.media_mid")
            fields["albumMid"] = album
            fields["albumId"] = album
            fields["duration"] = row.text("interval")
        case .album:
            id = row.text("albumMID"); title = row.text("albumName"); artist = row.text("singerName"); image = row.text("albumPic")
        case .artist:
            id = row.text("singerMID"); title = row.text("singerName"); artist = ""; image = row.text("singerPic")
        case .board:
            id = row.text("topId"); title = row.text("title"); artist = row.text("period"); image = row.text("frontPicUrl", "headPicUrl")
        case .playlist:
            id = row.text("Playlist.basic.tid", "basic.tid"); title = row.text("Playlist.basic.title", "basic.title"); artist = row.text("Playlist.basic.creator.nick", "basic.creator.nick")
            image = row.text("Playlist.basic.cover.medium_url", "Playlist.basic.cover.default_url", "basic.cover.medium_url", "basic.cover.default_url")
        }
        return CatalogItem(site: .tx, kind: kind, key: id, title: title, subtitle: artist, album: row.text("album.name"), artwork: catalogArtwork(image), fields: fields)
    }
}
