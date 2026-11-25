import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import LXMusicIOSNative

final class CatalogEasternPaginationTests: XCTestCase, @unchecked Sendable {
    private static func params(_ request: URLRequest) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") })
    }

    private func fixture(_ respond: @escaping @Sendable (URLRequest) throws -> CatalogRow) -> NativeCatalog {
        NativeCatalog { request in
            let data = try JSONSerialization.data(withJSONObject: respond(request))
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    private static func song(_ id: Int) -> CatalogRow {
        ["id": id, "name": "Song \(id)", "dt": 65000, "al": ["id": 12, "name": "Album"],
         "ar": [["name": "Singer"]], "h": ["size": 1048576]]
    }

    func testNetEasePageTwoUsesUpstreamSongSearchAndUnwrapsMetadata() async throws {
        let api = fixture { request in
            XCTAssertEqual(request.url?.path, "/api/search/song/list/page")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://music.163.com/")
            XCTAssertEqual(Self.params(request), ["keyword": "C++ & 海#?", "needCorrect": "1", "channel": "typing",
                                                   "scene": "normal", "offset": "30", "limit": "30", "total": "false"])
            return ["code": 200, "data": ["resources": [["baseInfo": ["simpleSongData": Self.song(31)]]],
                                          "totalCount": 31, "hasMore": false]]
        }
        let page = try await api.netease(.search(.song, "C++ & 海#?"), query: CatalogQuery(page: 2))
        XCTAssertEqual(page.rows.map { $0.text("id") }, ["31"])
        XCTAssertEqual(page.total, 31)
        XCTAssertFalse(page.hasMore)
        let item = NativeCatalog.neteaseItem(try XCTUnwrap(page.rows.first), .song)
        XCTAssertEqual(item.fields["songmid"], "31")
        XCTAssertEqual(item.fields["albumId"], "12")
        XCTAssertEqual(item.fields["duration"], "65")
        XCTAssertEqual(item.subtitle, "Singer")
        XCTAssertTrue(item.fields["_types"]?.contains("320k") == true)
    }

    func testNetEaseFillsThirtyRowsWhenServerCapsResponseAtTwenty() async throws {
        let api = fixture { request in
            let args = Self.params(request)
            let offset = try XCTUnwrap(Int(args["offset"] ?? ""))
            XCTAssertTrue([30, 50].contains(offset))
            XCTAssertEqual(args["limit"], offset == 30 ? "30" : "10")
            let end = offset == 30 ? 50 : 60
            let resources = ((offset + 1)...end).map { ["baseInfo": ["simpleSongData": Self.song($0)]] }
            return ["code": 200, "data": ["resources": resources, "totalCount": 60, "hasMore": end < 60]]
        }
        let page = try await api.netease(.search(.song, "Love"), query: CatalogQuery(page: 2))
        XCTAssertEqual(page.rows.map { $0.text("id") }, (31...60).map(String.init))
        XCTAssertEqual(page.total, 60)
        XCTAssertFalse(page.hasMore)
    }

    func testNetEasePlaylistCategoriesAndSupportedSortRequests() async throws {
        let api = fixture { request in
            if request.url?.path == "/api/playlist/catalogue" {
                return ["code": 200, "categories": ["0": "语种", "1": "风格"],
                        "sub": [["name": "华语", "category": 0], ["name": "摇滚", "category": 1]]]
            }
            XCTAssertEqual(request.url?.path, "/api/playlist/list")
            let args = Self.params(request)
            XCTAssertEqual(args["cat"], "摇滚")
            XCTAssertEqual(args["offset"], "30")
            XCTAssertEqual(args["limit"], "30")
            XCTAssertTrue(["hot", "new"].contains(args["order"] ?? ""))
            return ["code": 200, "playlists": [["id": 41, "name": args["order"]!]], "total": 31, "more": false]
        }
        let categories = try await api.neteaseCategories(.playlist)
        XCTAssertEqual(categories, [CatalogCategory(id: "华语", name: "华语", group: "语种"),
                                    CatalogCategory(id: "摇滚", name: "摇滚", group: "风格")])
        for sort in ["hot", "new", "unsupported"] {
            let page = try await api.netease(.collections(.playlist), query: CatalogQuery(page: 2, category: "摇滚", sort: sort))
            XCTAssertEqual(page.rows.first?.text("name"), sort == "new" ? "new" : "hot")
            XCTAssertFalse(page.hasMore)
        }
        let noNetwork = NativeCatalog { _ in XCTFail("No board taxonomy endpoint exists"); throw NativeCatalogError.unsupported }
        let boards = try await noNetwork.neteaseCategories(.board)
        XCTAssertTrue(boards.isEmpty)
    }

    func testNetEaseFullPlaylistPagesUseTrackIDsAndRestoreDetailOrder() async throws {
        let api = fixture { request in
            let args = Self.params(request)
            if request.url?.path == "/api/v6/playlist/detail" {
                XCTAssertEqual(args["id"], "77")
                XCTAssertEqual(args["n"], "100000")
                return ["code": 200, "playlist": ["trackCount": 141, "trackIds": (1...141).map { ["id": $0] },
                                                   "tracks": (1...100).map(Self.song)]]
            }
            XCTAssertEqual(request.url?.path, "/api/v3/song/detail")
            let ids = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(args["ids"]).utf8)) as? [Int])
            let objects = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(args["c"]).utf8)) as? [[String: Int]])
            XCTAssertEqual(objects.compactMap { $0["id"] }, ids)
            XCTAssertEqual(ids, ids.first == 91 ? Array(91...120) : Array(121...141))
            // Details can be unordered, and an unavailable song can be absent.
            return ["code": 200, "songs": ids.reversed().filter { $0 != 110 }.map(Self.song),
                    "privileges": ids.map { ["id": $0, "maxbr": 999000, "maxBrLevel": "hires"] }]
        }
        let item = CatalogItem(site: .wy, kind: .playlist, key: "77", title: "Long playlist")
        let middle = try await api.netease(.tracks(item), query: CatalogQuery(page: 4))
        XCTAssertEqual(middle.rows.map { $0.text("id") }, (91...120).filter { $0 != 110 }.map(String.init))
        XCTAssertEqual(middle.total, 141)
        XCTAssertTrue(middle.hasMore)
        let track = NativeCatalog.neteaseItem(try XCTUnwrap(middle.rows.first), .song)
        XCTAssertTrue(track.fields["_types"]?.contains("flac24bit") == true)
        let last = try await api.netease(.tracks(item), query: CatalogQuery(page: 5))
        XCTAssertEqual(last.rows.map { $0.text("id") }, (121...141).map(String.init))
        XCTAssertFalse(last.hasMore)
        let after = try await api.netease(.tracks(item), query: CatalogQuery(page: 6))
        XCTAssertTrue(after.rows.isEmpty)
        XCTAssertFalse(after.hasMore)
    }

    func testNetEaseMissingDetailsStillAdvanceByTrackIDPositions() async throws {
        let api = fixture { request in
            if request.url?.path == "/api/v6/playlist/detail" {
                return ["code": 200, "playlist": ["trackCount": 4, "trackIds": (1...4).map { ["id": $0] }]]
            }
            return ["code": 200, "songs": []]
        }
        let item = CatalogItem(site: .wy, kind: .board, key: "77", title: "Board")
        let first = try await api.netease(.tracks(item), query: CatalogQuery(pageSize: 2))
        XCTAssertTrue(first.rows.isEmpty)
        XCTAssertTrue(first.hasMore)
        let last = try await api.netease(.tracks(item), query: CatalogQuery(page: 2, pageSize: 2))
        XCTAssertTrue(last.rows.isEmpty)
        XCTAssertFalse(last.hasMore)
    }

    func testNetEaseDoesNotPretendTruncatedPreviewIsFullPlaylist() async throws {
        let api = fixture { _ in ["code": 200, "playlist": ["tracks": [Self.song(1)], "trackCount": 100]] }
        do {
            _ = try await api.netease(.tracks(CatalogItem(site: .wy, kind: .playlist, key: "77", title: "List")))
            XCTFail("A truncated preview without trackIds must not look complete")
        } catch { XCTAssertEqual(error as? NativeCatalogError, .malformed) }
    }

    func testNetEaseUnpagedBoardsAlbumsAndArtistHotSongsAreSliced() async throws {
        for kind in [CatalogKind.board, .album, .artist] {
            let api = fixture { request in
                let path = kind == .board ? "/api/toplist" : kind == .album ? "/api/v1/album/77" : "/api/artist/77"
                XCTAssertEqual(request.url?.path, path)
                let key = kind == .board ? "list" : kind == .album ? "songs" : "hotSongs"
                return ["code": 200, key: (1...4).map(Self.song)]
            }
            let operation: CatalogOperation = kind == .board ? .collections(.board)
                : .tracks(CatalogItem(site: .wy, kind: kind, key: "77", title: "Item"))
            let page = try await api.netease(operation, query: CatalogQuery(page: 2, pageSize: 3))
            XCTAssertEqual(page.rows.map { $0.text("id") }, ["4"])
            XCTAssertEqual(page.total, 4)
            XCTAssertFalse(page.hasMore)
        }
    }

    func testMiguSignatureMatchesIndependentUTF8MD5Vectors() {
        for (text, signature) in [("Love", "71bbb6807b944931c2480b5baaf34397"),
                                  ("C++ & 海#?", "dcd2e6037a0685e1641b45ad85506609"),
                                  ("", "6c2496c425fed39510c99493030b0fa3")] {
            let headers = NativeCatalog.miguSearchHeaders(text, timestamp: "1700000000000")
            XCTAssertEqual(headers["sign"], signature)
            XCTAssertEqual(headers["timestamp"], "1700000000000")
            XCTAssertEqual(headers["deviceId"], "963B7AA0D21511ED807EE5846EC87D20")
        }
    }

    func testMiguSongSearchUsesSignedV3AndPreservesResolverFields() async throws {
        let api = fixture { request in
            XCTAssertEqual(request.url?.host, "jadeite.migu.cn")
            XCTAssertEqual(request.url?.path, "/music_search/v3/search/searchAll")
            let args = Self.params(request)
            XCTAssertEqual(args["text"], "C++ & 海#?")
            XCTAssertEqual(args["pageNo"], "2")
            XCTAssertEqual(args["pageSize"], "30")
            XCTAssertEqual(args["isCorrect"], "0")
            XCTAssertEqual(args["isCopyright"], "1")
            XCTAssertEqual(args["sid"], "USS")
            XCTAssertEqual(args["sort"], "0")
            XCTAssertEqual(args["searchSwitch"], #"{"song":1,"album":0,"singer":0,"tagSong":1,"mvSong":0,"bestShow":1,"songlist":0,"lyricSong":0}"#)
            let stamp = try XCTUnwrap(request.value(forHTTPHeaderField: "timestamp"))
            let headers = NativeCatalog.miguSearchHeaders("C++ & 海#?", timestamp: stamp)
            for (key, value) in headers { XCTAssertEqual(request.value(forHTTPHeaderField: key), value) }
            let song: CatalogRow = ["songId": "31", "name": "Song", "copyrightId": "c31", "contentId": "content31",
                                    "albumId": "a31", "duration": 61, "lrcUrl": "https://example.test/lrc", "mrcurl": "mrc",
                                    "trcUrl": "trc", "singerList": [["name": "Singer"]],
                                    "audioFormats": [["formatType": "ZQ24", "asize": "2097152"]]]
            return ["code": "000000", "songResultData": ["totalCount": "33", "resultList": [[song], [song], [["songId": "bad"]]]]]
        }
        let page = try await api.migu(.search(.song, "C++ & 海#?"), query: CatalogQuery(page: 2))
        XCTAssertEqual(page.rows.count, 1)
        XCTAssertEqual(page.total, 33)
        XCTAssertFalse(page.hasMore, "Use consumed result groups, not the deduplicated song count")
        let item = NativeCatalog.miguItem(try XCTUnwrap(page.rows.first), .song)
        for (key, value) in ["songmid": "31", "copyrightId": "c31", "contentId": "content31", "albumId": "a31",
                             "duration": "61", "lrcUrl": "https://example.test/lrc", "mrcUrl": "mrc", "trcUrl": "trc"] {
            XCTAssertEqual(item.fields[key], value)
        }
        XCTAssertEqual(item.subtitle, "Singer")
        XCTAssertTrue(item.fields["_types"]?.contains("flac24bit") == true)
    }

    func testMiguAlbumAndArtistSearchAlsoUseV3AndRequestedPageSize() async throws {
        for kind in [CatalogKind.album, .artist] {
            let api = fixture { request in
                XCTAssertEqual(request.url?.host, "jadeite.migu.cn")
                XCTAssertEqual(request.url?.path, "/music_search/v3/search/searchAll")
                let args = Self.params(request)
                XCTAssertEqual(args["pageNo"], "2")
                XCTAssertEqual(args["pageSize"], "30")
                let type = kind == .artist ? "singer" : "album"
                let flags = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(args["searchSwitch"]).utf8)) as? [String: Int])
                XCTAssertEqual(flags[type], 1)
                XCTAssertEqual(flags.values.reduce(0, +), 1)
                XCTAssertNotNil(request.value(forHTTPHeaderField: "sign"))
                return ["code": "000000", type + "ResultData": ["totalCount": "31", "result": [["id": "31", "name": "Result"]]]]
            }
            let page = try await api.migu(.search(kind, "Love"), query: CatalogQuery(page: 2))
            XCTAssertEqual(page.rows.first?.text("id"), "31")
            XCTAssertFalse(page.hasMore)
        }
    }

    func testMiguAlbumPageTwoCombinesFixedFiftyRowPages() async throws {
        let api = fixture { request in
            XCTAssertEqual(request.url?.path, "/MIGUM2.0/v1.0/content/queryAlbumSong")
            let args = Self.params(request)
            XCTAssertEqual(args["albumId"], "album")
            XCTAssertNil(args["pageSize"], "The upstream ignores pageSize")
            let page = try XCTUnwrap(Int(args["pageNo"] ?? ""))
            XCTAssertTrue([1, 2].contains(page))
            let ids = page == 1 ? Array(1...50) : Array(51...62)
            return ["code": "000000", "data": ["songList": ids.map { ["songId": String($0), "songName": "Song"] }, "totalCount": 62]]
        }
        let item = CatalogItem(site: .mg, kind: .album, key: "album", title: "Album")
        let second = try await api.migu(.tracks(item), query: CatalogQuery(page: 2))
        XCTAssertEqual(second.rows.map { $0.text("songId") }, (31...60).map(String.init))
        XCTAssertEqual(second.total, 62)
        XCTAssertTrue(second.hasMore)
        let last = try await api.migu(.tracks(item), query: CatalogQuery(page: 3))
        XCTAssertEqual(last.rows.map { $0.text("songId") }, ["61", "62"])
        XCTAssertFalse(last.hasMore)
    }

    func testMiguPlaylistAndArtistTracksSendPageAndSizeAndUseTotals() async throws {
        for kind in [CatalogKind.playlist, .artist] {
            let api = fixture { request in
                let args = Self.params(request)
                XCTAssertEqual(args["pageNo"], "2")
                XCTAssertEqual(args["pageSize"], "30")
                XCTAssertEqual(args[kind == .playlist ? "playlistId" : "singerId"], "77")
                if kind == .playlist {
                    XCTAssertEqual(request.url?.path, "/MIGUM3.0/resource/playlist/song/v2.0")
                    return ["code": "000000", "data": ["songList": [["songId": "31"]], "totalCount": 31]]
                }
                XCTAssertEqual(request.url?.path, "/MIGUM2.0/v1.0/content/singer_songs.do")
                XCTAssertEqual(args["resourceType"], "2")
                return ["code": "000000", "songlist": [["songId": "31"]], "songNum": "31"]
            }
            let page = try await api.migu(.tracks(CatalogItem(site: .mg, kind: kind, key: "77", title: "Item")), query: CatalogQuery(page: 2))
            XCTAssertEqual(page.rows.first?.text("songId"), "31")
            XCTAssertEqual(page.total, 31)
            XCTAssertFalse(page.hasMore)
        }
    }

    func testMiguTaggedPlaylistsNormalizeFixedThirtyRowsAndStopAtContinuationEnd() async throws {
        let api = fixture { request in
            XCTAssertEqual(request.url?.path, "/pc/v1.0/template/musiclistplaza-listbytag/release")
            let args = Self.params(request)
            XCTAssertEqual(args["tagId"], "rock")
            XCTAssertEqual(args["templateVersion"], "2")
            XCTAssertNil(args["sort"])
            XCTAssertNil(args["pageNo"])
            let page = try XCTUnwrap(Int(args["pageNumber"] ?? ""))
            XCTAssertTrue([1, 2].contains(page))
            let ids = page == 1 ? Array(1...30) : Array(31...35)
            let rows: [CatalogRow] = ids.map { ["title": "List \($0)", "logEvent": ["contentId": String($0), "contentType": "2021"]] }
            return ["code": "000000", "data": ["contentItemList": [["template": "blank"], ["itemList": rows]],
                                                  "nextPageUrl": page == 1 ? "http://app.c.nf.migu.cn/list?pageNumber=2" : ""]]
        }
        let second = try await api.migu(.collections(.playlist), query: CatalogQuery(page: 2, pageSize: 20, category: "rock", sort: "new"))
        XCTAssertEqual(second.rows.map { NativeCatalog.miguItem($0, .playlist).key }, (21...35).map(String.init))
        XCTAssertNil(second.total, "Do not use the JS SDK's placeholder total of 99999")
        XCTAssertFalse(second.hasMore)
        let first = try await api.migu(.collections(.playlist), query: CatalogQuery(pageSize: 20, category: "rock"))
        XCTAssertEqual(first.rows.count, 20)
        XCTAssertTrue(first.hasMore)
    }

    func testMiguDefaultThirtyRowTaggedPageTwoUsesUpstreamPageTwo() async throws {
        let api = fixture { request in
            XCTAssertEqual(Self.params(request)["pageNumber"], "2")
            XCTAssertEqual(Self.params(request)["tagId"], "rock")
            return ["code": "000000", "data": ["contents": [["resType": "2021", "resId": "31", "txt": "Last"]], "nextPageUrl": ""]]
        }
        let page = try await api.migu(.collections(.playlist), query: CatalogQuery(page: 2, category: "rock"))
        XCTAssertEqual(page.rows.first?.text("resId"), "31")
        XCTAssertFalse(page.hasMore)
    }

    func testMiguRecommendationDashboardIsFiniteAndSliced() async throws {
        let api = fixture { request in
            XCTAssertEqual(request.url?.path, "/pc/bmw/page-data/playlist-square-recommend/v1.0")
            XCTAssertEqual(Self.params(request)["pageNo"], "1")
            let lists: [CatalogRow] = (1...35).map { ["resId": String($0), "resType": "2021", "txt": "List \($0)"] }
            return ["code": "000000", "data": ["contents": [["contents": lists + [lists[0], ["resType": "2006", "resId": "skip"]]]],
                                                  "header": ["nextPageNo": 1]]]
        }
        let second = try await api.migu(.collections(.playlist), query: CatalogQuery(page: 2))
        XCTAssertEqual(second.rows.map { $0.text("resId") }, (31...35).map(String.init))
        XCTAssertEqual(second.total, 35)
        XCTAssertFalse(second.hasMore)
        let third = try await api.migu(.collections(.playlist), query: CatalogQuery(page: 3))
        XCTAssertTrue(third.rows.isEmpty)
        XCTAssertFalse(third.hasMore)
    }

    func testMiguCategoriesComeFromTagAndBoardTaxonomies() async throws {
        let api = fixture { request in
            if request.url?.path == "/pc/v1.0/template/musiclistplaza-taglist/release" {
                return ["code": "000000", "data": [
                    ["header": ["title": "热门"], "content": [["texts": ["流行", "pop", "extra"]]]],
                    ["header": ["title": "风格"], "content": [["texts": ["流行", "pop"]], ["texts": ["摇滚", "rock"]]]]
                ]]
            }
            XCTAssertEqual(request.url?.path, "/pc/bmw/rank/rank-index/v1.0")
            return ["code": "000000", "data": ["contents": [
                ["view": "special", "style": "咪咕特色榜", "contents": [["rankId": "1", "rankName": "热门榜"]]],
                ["view": "normal", "style": "咪咕尖叫榜", "contents": [["rankId": "2", "rankName": "新歌榜"], ["rankId": "3", "rankName": "原创榜"]]]
            ]]]
        }
        let tags = try await api.miguCategories(.playlist)
        XCTAssertEqual(tags, [CatalogCategory(id: "pop", name: "流行", group: "热门"), CatalogCategory(id: "rock", name: "摇滚", group: "风格")])
        let boards = try await api.miguCategories(.board)
        XCTAssertEqual(boards, [CatalogCategory(id: "special", name: "咪咕特色榜"), CatalogCategory(id: "normal", name: "咪咕尖叫榜")])
        let selected = try await api.migu(.collections(.board), query: CatalogQuery(page: 2, pageSize: 1, category: "normal"))
        XCTAssertEqual(selected.rows.map { $0.text("rankId") }, ["3"])
        XCTAssertEqual(selected.total, 2)
        XCTAssertFalse(selected.hasMore)
    }

    func testMiguBoardTracksAreUnpagedAndKeepObjectInfo() async throws {
        let api = fixture { request in
            XCTAssertEqual(Self.params(request), ["columnId": "board", "needAll": "0"])
            let songs: [CatalogRow] = (1...4).map { ["objectInfo": ["songId": String($0), "songName": "Song", "copyrightId": "c\($0)"]] }
            return ["code": "000000", "columnInfo": ["contents": songs, "contentsCount": 4]]
        }
        let page = try await api.migu(.tracks(CatalogItem(site: .mg, kind: .board, key: "board", title: "Board")), query: CatalogQuery(page: 2, pageSize: 3))
        let item = NativeCatalog.miguItem(try XCTUnwrap(page.rows.first), .song)
        XCTAssertEqual(item.key, "4")
        XCTAssertEqual(item.fields["copyrightId"], "c4")
        XCTAssertFalse(page.hasMore)
    }

    func testEmptyEasternSearchPagesStop() async throws {
        let wy = fixture { _ in ["code": 200, "data": ["resources": [], "totalCount": 0, "hasMore": false]] }
        let mg = fixture { _ in ["code": "000000", "songResultData": ["resultList": [], "totalCount": "0"]] }
        let netease = try await wy.netease(.search(.song, "missing"), query: CatalogQuery(page: 2))
        let migu = try await mg.migu(.search(.song, "missing"), query: CatalogQuery(page: 2))
        XCTAssertTrue(netease.rows.isEmpty)
        XCTAssertFalse(netease.hasMore)
        XCTAssertTrue(migu.rows.isEmpty)
        XCTAssertFalse(migu.hasMore)
    }

    func testInvalidEasternPagesAreRejectedBeforeTransport() async throws {
        let api = NativeCatalog { _ in XCTFail("Invalid pagination must not send requests"); throw NativeCatalogError.unavailable }
        for query in [CatalogQuery(page: 0), CatalogQuery(pageSize: 0)] {
            do {
                _ = try await api.netease(.search(.song, "q"), query: query)
                XCTFail("Expected malformed query")
            } catch { XCTAssertEqual(error as? NativeCatalogError, .malformed) }
            do {
                _ = try await api.migu(.search(.song, "q"), query: query)
                XCTFail("Expected malformed query")
            } catch { XCTAssertEqual(error as? NativeCatalogError, .malformed) }
        }
    }
}
