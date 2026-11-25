import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import LXMusicIOSNative

final class CatalogWesternPaginationTests: XCTestCase, @unchecked Sendable {
    private static func arguments(_ request: URLRequest) throws -> [String: String] {
        let url = try XCTUnwrap(request.url)
        return Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }

    private static func rpc(_ request: URLRequest) throws -> CatalogRow {
        let data = try request.httpBody ?? Data(XCTUnwrap(try arguments(request)["data"]).utf8)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? CatalogRow)
    }

    private static func response(_ body: CatalogRow, _ request: URLRequest) throws -> (Data, URLResponse) {
        (try JSONSerialization.data(withJSONObject: body),
         try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)))
    }

    func testSongSearchPagesUseUpstreamRelevanceFlagsAndPreserveOrder() async throws {
        for site in [MusicSite.kw, .kg, .tx] {
            for page in 1...2 {
                let catalog = NativeCatalog { request in
                    let args = try Self.arguments(request)
                    let first = page * 10 + 2
                    let second = page * 10 + 1
                    switch site {
                    case .kw:
                        XCTAssertEqual(request.url?.host, "search.kuwo.cn")
                        let expected = ["all": "C++ live", "pn": String(page - 1), "rn": "2", "client": "kt", "uid": "794762570",
                                        "ver": "kwplayer_ar_9.2.2.1", "vipver": "1", "show_copyright_off": "1", "newver": "1",
                                        "ft": "music", "cluster": "0", "strategy": "2012", "encoding": "utf8", "rformat": "json",
                                        "vermerge": "1", "mobi": "1", "issubtitle": "1"]
                        XCTAssertEqual(args, expected)
                        return try Self.response(["TOTAL": "4", "abslist": [
                            ["MUSICRID": "MUSIC_\(first)", "SONGNAME": "First"],
                            ["MUSICRID": "MUSIC_\(second)", "SONGNAME": "Second"]]], request)
                    case .kg:
                        XCTAssertEqual(request.url?.host, "songsearch.kugou.com")
                        XCTAssertEqual(args, ["keyword": "C++ live", "page": String(page), "pagesize": "2", "userid": "0", "clientver": "",
                                              "platform": "WebFilter", "filter": "2", "iscorrection": "1", "privilege_filter": "0", "area_code": "1"])
                        return try Self.response(["status": 1, "error_code": 0, "data": ["total": 4, "lists": [
                            ["FileHash": String(first), "OriSongName": "First"], ["FileHash": String(second), "OriSongName": "Second"]]]], request)
                    case .tx:
                        XCTAssertEqual(request.httpMethod, "POST")
                        XCTAssertEqual(request.url?.path, "/cgi-bin/musics.fcg")
                        XCTAssertEqual(args["sign"], CatalogQQSigning.sign(try XCTUnwrap(request.httpBody)))
                        let rpc = try Self.rpc(request)
                        XCTAssertEqual(rpc.text("req.module"), "music.search.SearchCgiService")
                        XCTAssertEqual(rpc.text("req.method"), "DoSearchForQQMusicDesktop")
                        XCTAssertEqual(rpc.text("req.param.query"), "C++ live")
                        XCTAssertEqual(rpc.text("req.param.page_num"), String(page))
                        XCTAssertEqual(rpc.text("req.param.num_per_page"), "2")
                        XCTAssertEqual(rpc.text("req.param.search_type"), "0")
                        XCTAssertEqual(rpc.text("req.param.grp"), "1")
                        XCTAssertEqual(rpc.text("req.param.remoteplace"), "txt.newclient.top")
                        XCTAssertNotNil(rpc.text("req.param.searchid").range(of: "^[0-9A-F]{32}[0-9]{5}$", options: .regularExpression))
                        XCTAssertEqual(rpc.text("comm.ct"), "19")
                        XCTAssertEqual(rpc.text("comm.cv"), "2151")
                        XCTAssertEqual(rpc.text("comm.patch"), "118")
                        return try Self.response(["code": 0, "req": ["code": 0, "data": ["meta": ["sum": 4], "body": ["song": ["list": [
                            ["mid": String(first), "title": "First", "file": ["media_mid": "media-first"]],
                            ["mid": String(second), "title": "Second", "file": ["media_mid": "media-second"]]]]]]]], request)
                    default: throw NativeCatalogError.unsupported
                    }
                }
                let result = try await catalog.searchPage("C++ live", site: site, kind: .song, query: CatalogQuery(page: page, pageSize: 2))
                XCTAssertEqual(result.items.map(\.key), [String(page * 10 + 2), String(page * 10 + 1)])
                XCTAssertEqual(result.total, 4)
                XCTAssertEqual(result.hasMore, page == 1, "A full final page must stop: \(site)")
                if site == .tx { XCTAssertEqual(result.items.first?.fields["strMediaMid"], "media-first") }
            }
        }
    }

    func testPlaylistPagesCategoryFiltersAndSupportedSorts() async throws {
        for site in [MusicSite.kw, .kg, .tx] {
            for category in ["", site == .kw ? "20-10000" : "20"] {
                for sort in ["hot", "new"] {
                    for page in 1...2 {
                        let catalog = NativeCatalog { request in
                            let args = try Self.arguments(request)
                            let id = String(page)
                            switch site {
                            case .kw:
                                XCTAssertEqual(request.url?.lastPathComponent, category.isEmpty ? "getRcmPlayList" : "getTagPlayList")
                                XCTAssertEqual(args["pn"], String(page))
                                XCTAssertEqual(args["rn"], "1")
                                XCTAssertEqual(args["id"], category.isEmpty ? nil : "20")
                                XCTAssertEqual(args["order"], category.isEmpty ? sort : nil)
                                XCTAssertEqual(args["appUid"], "76039576")
                                return try Self.response(["code": 200, "data": ["total": 2, "data": [["id": id, "name": "Mix"]]]], request)
                            case .kg:
                                XCTAssertEqual(request.url?.host, "www2.kugou.com")
                                XCTAssertEqual(request.url?.path, "/yueku/v9/special/getSpecial")
                                XCTAssertEqual(request.value(forHTTPHeaderField: "Host"), "www2.kugou.kugou.com")
                                XCTAssertEqual(args["c"], category)
                                XCTAssertEqual(args["t"], sort == "hot" ? "6" : "7")
                                XCTAssertEqual(args["cdn"], "cdn")
                                if args["is_smarty"] == "1" {
                                    return try Self.response(["status": 1, "data": ["params": ["total": 2]]], request)
                                }
                                XCTAssertEqual(args["is_ajax"], "1")
                                XCTAssertEqual(args["p"], String(page))
                                XCTAssertEqual(args["pagesize"], "1")
                                return try Self.response(["status": 1, "special_db": [["specialid": id, "specialname": "Mix"]]], request)
                            case .tx:
                                let rpc = try Self.rpc(request)
                                XCTAssertEqual(rpc.text("req.module"), "playlist.PlayListCategoryServer")
                                XCTAssertEqual(rpc.text("req.method"), "get_category_content")
                                let tag = category.isEmpty ? (sort == "hot" ? "3" : "2") : category
                                XCTAssertEqual(rpc.text("req.param.category_id"), tag)
                                XCTAssertEqual(rpc.text("req.param.titleid"), tag)
                                XCTAssertEqual(rpc.text("req.param.caller"), "0")
                                XCTAssertEqual(rpc.text("req.param.use_page"), "1")
                                XCTAssertEqual(rpc.text("req.param.page"), String(page - 1))
                                XCTAssertEqual(rpc.text("req.param.size"), "1")
                                XCTAssertNil(rpc.at("req.param.order"))
                                XCTAssertEqual(rpc.text("comm.ct"), "20")
                                XCTAssertEqual(rpc.text("comm.cv"), "1602")
                                return try Self.response(["code": 0, "req": ["code": 0, "data": ["content": ["total_cnt": 2, "v_item": [
                                    ["basic": ["tid": id, "title": "Mix", "creator": ["nick": "Author"]]]]]]]], request)
                            default: throw NativeCatalogError.unsupported
                            }
                        }
                        let result = try await catalog.collectionsPage(site, kind: .playlist, query: CatalogQuery(page: page, pageSize: 1, category: category, sort: sort))
                        XCTAssertEqual(result.items.map(\.key), [String(page)])
                        XCTAssertEqual(result.total, 2)
                        XCTAssertEqual(result.hasMore, page == 1)
                    }
                }
            }
        }
    }

    func testPlaylistCategoriesComeFromProviderTaxonomy() async throws {
        let kuwo = NativeCatalog { request in
            XCTAssertEqual(request.url?.lastPathComponent, "getTagList")
            XCTAssertEqual(try Self.arguments(request)["cmd"], "rcm_keyword_playlist")
            return try Self.response(["code": 200, "data": [["name": "Language", "data": [
                ["id": "20", "name": "English", "digest": "10000"],
                ["id": "211", "name": "Editorial zone", "digest": "43"]]]]], request)
        }
        let kw = try await kuwo.kuwoCategories(.playlist)
        XCTAssertEqual(kw, [CatalogCategory(id: "20-10000", name: "English", group: "Language")])

        let kugou = NativeCatalog { request in
            XCTAssertEqual(try Self.arguments(request), ["is_smarty": "1"])
            return try Self.response(["status": 1, "data": ["tagids": [
                "Language": ["id": 2, "data": [["id": 20, "name": "English"]]],
                "Theme": ["id": 1, "data": [["id": 12, "name": "Classics"]]]]]], request)
        }
        let kg = try await kugou.kugouCategories(.playlist)
        XCTAssertEqual(kg, [CatalogCategory(id: "12", name: "Classics", group: "Theme"), CatalogCategory(id: "20", name: "English", group: "Language")])
        let kgBoards = try await kugou.kugouCategories(.board)
        XCTAssertTrue(kgBoards.isEmpty)

        let qq = NativeCatalog { request in
            let rpc = try Self.rpc(request)
            XCTAssertEqual(rpc.text("req.module"), "playlist.PlaylistAllCategoriesServer")
            XCTAssertEqual(rpc.text("req.method"), "get_all_categories")
            return try Self.response(["code": 0, "req": ["code": 0, "data": ["v_group": [
                ["group_name": "Language", "v_item": [["id": 167, "name": "English"]]]]]]], request)
        }
        let tx = try await qq.qqCategories(.playlist)
        XCTAssertEqual(tx, [CatalogCategory(id: "167", name: "English", group: "Language")])
    }

    func testBoardGroupsFilterBeforeLocalPagination() async throws {
        for site in [MusicSite.kw, .tx] {
            let catalog = NativeCatalog { request in
                if site == .kw {
                    return try Self.response(["child": [
                        ["id": "10", "name": "Official", "child": [["source": "2", "sourceid": "16", "name": "Top"]]],
                        ["id": "20", "name": "Global", "child": [
                            ["source": "1", "sourceid": "22", "name": "Western"], ["source": "2", "sourceid": "12", "name": "Billboard"]]]]], request)
                }
                return try Self.response(["code": 0, "req": ["code": 0, "data": ["group": [
                    ["groupId": 10, "groupName": "Official", "toplist": [["topId": 26, "title": "Top"]]],
                    ["groupId": 20, "groupName": "Global", "toplist": [["topId": 22, "title": "Western"], ["topId": 12, "title": "Billboard"]]]]]]], request)
            }
            let categories = try await catalog.categories(site, kind: .board)
            XCTAssertEqual(categories, [CatalogCategory(id: "10", name: "Official"), CatalogCategory(id: "20", name: "Global")])
            for page in 1...3 {
                let result = try await catalog.collectionsPage(site, kind: .board, query: CatalogQuery(page: page, pageSize: 1, category: "20"))
                XCTAssertEqual(result.items.map(\.key), page == 1 ? ["22"] : page == 2 ? ["12"] : [])
                XCTAssertEqual(result.total, 2)
                XCTAssertEqual(result.hasMore, page == 1)
            }
        }
    }

    func testTrackPagesUseProviderPageOriginsOffsetsAndTotals() async throws {
        for site in [MusicSite.kw, .kg, .tx] {
            for kind in [CatalogKind.board, .playlist, .artist, .album] {
                for page in 1...2 {
                    let catalog = NativeCatalog { request in
                        let args = try Self.arguments(request)
                        switch site {
                        case .kw:
                            XCTAssertEqual(args["pn"], String(page - 1))
                            XCTAssertEqual(args["rn"], "1")
                            let total = kind == .board ? "num" : kind == .album ? "songnum" : "total"
                            var body: CatalogRow = [total: "2", "musiclist": [["id": page, "name": "Song", "N_MINFO": "level:p,bitrate:320,format:mp3,size:9Mb"]]]
                            if kind == .playlist { body["result"] = "ok" }
                            if kind == .board { XCTAssertEqual(args["show_copyright_off"], "0") }
                            return try Self.response(body, request)
                        case .kg:
                            XCTAssertEqual(args["page"], String(page))
                            XCTAssertEqual(args["pagesize"], "1")
                            if kind == .board {
                                XCTAssertEqual(args["ranktype"], "1")
                                XCTAssertEqual(args["show_portrait_mv"], "1")
                                XCTAssertEqual(args["with_res_tag"], "0")
                            }
                            return try Self.response(["status": 1, "data": ["total": 2, "info": [["hash": String(page), "songname": "Song", "sqhash": "lossless"]]]], request)
                        case .tx:
                            let rpc = try Self.rpc(request)
                            let offset = kind == .playlist ? "song_begin" : kind == .board ? "offset" : "begin"
                            let size = kind == .playlist ? "song_num" : "num"
                            XCTAssertEqual(rpc.text("req.param." + offset), String(page - 1))
                            XCTAssertEqual(rpc.text("req.param." + size), "1")
                            let path = kind == .playlist ? "songlist" : kind == .board ? "songInfoList" : "songList"
                            var body: CatalogRow = [path: [["mid": String(page), "title": "Song", "file": ["media_mid": "resolver-mid"]]]]
                            if kind == .playlist { body["total_song_num"] = 2 }
                            else if kind == .board {
                                XCTAssertEqual(rpc.text("req.param.topid"), "16")
                                body["data"] = ["totalNum": 2]
                            } else { body["totalNum"] = 2 }
                            return try Self.response(["code": 0, "req": ["code": 0, "data": body]], request)
                        default: throw NativeCatalogError.unsupported
                        }
                    }
                    let item = CatalogItem(site: site, kind: kind, key: "16", title: "Collection")
                    let result = try await catalog.tracksPage(item, query: CatalogQuery(page: page, pageSize: 1))
                    XCTAssertEqual(result.items.map(\.key), [String(page)])
                    XCTAssertEqual(result.total, 2)
                    XCTAssertEqual(result.hasMore, page == 1)
                    if site == .tx { XCTAssertEqual(result.items.first?.fields["strMediaMid"], "resolver-mid") }
                    if site == .kg { XCTAssertTrue(result.items.first?.fields["_types"]?.contains("lossless") == true) }
                }
            }
        }
    }

    func testUnpagedKugouSingerSearchIsSlicedAndTerminates() async throws {
        let catalog = NativeCatalog { request in
            try Self.response(["status": 1, "data": [["singerid": 3, "singername": "First"], ["singerid": 1, "singername": "Second"]]], request)
        }
        for page in 1...3 {
            let result = try await catalog.searchPage("singer", site: .kg, kind: .artist, query: CatalogQuery(page: page, pageSize: 1))
            XCTAssertEqual(result.items.map(\.key), page == 1 ? ["3"] : page == 2 ? ["1"] : [])
            XCTAssertEqual(result.total, 2)
            XCTAssertEqual(result.hasMore, page == 1)
        }
    }

    func testEmptyPagesStopDespiteStaleTotals() async throws {
        for site in [MusicSite.kw, .kg, .tx] {
            let catalog = NativeCatalog { request in
                let body: CatalogRow
                switch site {
                case .kw: body = ["TOTAL": "100", "abslist": []]
                case .kg: body = ["status": 1, "data": ["total": 100, "lists": []]]
                case .tx: body = ["code": 0, "req": ["code": 0, "data": ["meta": ["sum": 100], "body": ["song": ["list": []]]]]]
                default: throw NativeCatalogError.unsupported
                }
                return try Self.response(body, request)
            }
            let result = try await catalog.searchPage("empty", site: site, kind: .song, query: CatalogQuery(page: 2, pageSize: 2))
            XCTAssertTrue(result.items.isEmpty)
            XCTAssertEqual(result.total, 100)
            XCTAssertFalse(result.hasMore)
        }
    }

    func testQQRecommendationsUseOffsetsAndFromLimit() async throws {
        for page in 1...2 {
            let catalog = NativeCatalog { request in
                let rpc = try Self.rpc(request)
                XCTAssertEqual(rpc.text("req.method"), "GetRecommendWhole")
                XCTAssertEqual(rpc.text("req.param.FeedReq.From"), String(page - 1))
                XCTAssertEqual(rpc.text("req.param.FeedReq.Size"), "1")
                return try Self.response(["code": 0, "req": ["code": 0, "data": ["FeedRsp": ["FromLimit": 2, "List": [
                    ["Playlist": ["basic": ["tid": page, "title": "Recommended"]]]]]]]], request)
            }
            let result = try await catalog.collectionsPage(.tx, kind: .playlist, query: CatalogQuery(page: page, pageSize: 1, sort: "recommend"))
            XCTAssertEqual(result.items.map(\.key), [String(page)])
            XCTAssertEqual(result.total, 2)
            XCTAssertEqual(result.hasMore, page == 1)
        }
    }
}
