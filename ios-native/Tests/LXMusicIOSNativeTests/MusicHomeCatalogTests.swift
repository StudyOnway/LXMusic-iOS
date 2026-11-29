import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import LXMusicIOSNative

@MainActor final class MusicHomeCatalogTests: XCTestCase {
    func testInitialStateIsVisibleBeforeFirstTaskAndLoadedPageIsKept() async {
        let model = MusicHomeCatalog()
        XCTAssertTrue(model.showsInitialLoading)
        let contents = MusicHomeContents.categories([.init(id: "rock", name: "摇滚")])
        var requests = 0
        await model.load { requests += 1; return contents }
        await model.load { requests += 1; return .categories([]) }
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(model.contents, contents)
        XCTAssertFalse(model.showsInitialLoading)
    }

    func testRefreshFailureKeepsContentAndExplicitRetryReplacesIt() async {
        let model = MusicHomeCatalog()
        let old = MusicHomeContents.categories([.init(id: "old", name: "旧分类")])
        await model.load { old }
        await model.load(refresh: true) { throw NativeCatalogError.offline }
        XCTAssertEqual(model.contents, old)
        XCTAssertNotNil(model.failure)
        await model.load(refresh: true) { .categories([]) }
        XCTAssertEqual(model.contents, .categories([]))
        XCTAssertNil(model.failure)
        XCTAssertFalse(model.showsInitialLoading)
    }

    func testInitialFailureIsRetryableAndCancellationDoesNotBecomeError() async {
        let model = MusicHomeCatalog()
        await model.load { throw NativeCatalogError.unavailable }
        XCTAssertFalse(model.showsInitialLoading)
        XCTAssertNotNil(model.failure)
        await model.load(refresh: true) { throw CancellationError() }
        XCTAssertNil(model.failure)
        XCTAssertFalse(model.busy)
        await model.load { .categories([]) }
        XCTAssertEqual(model.contents, .categories([]))
    }

    func testConcurrentRefreshDoesNotStartAnotherRequest() async {
        let model = MusicHomeCatalog()
        await model.load {
            XCTAssertTrue(model.busy)
            await model.load(refresh: true) { XCTFail("duplicate request"); return .categories([]) }
            return .categories([])
        }
        XCTAssertFalse(model.busy)
    }
}

final class MusicHomeCatalogRoutingTests: XCTestCase, @unchecked Sendable {
    private actor Calls {
        var count = 0
        func next() -> Int { count += 1; return count }
    }
    private static func response(_ body: CatalogRow, _ request: URLRequest) throws -> (Data, URLResponse) {
        (try JSONSerialization.data(withJSONObject: body),
         try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)))
    }

    func testPlaylistHomeRequestsCategoriesWithoutRecommendedPlaylists() async throws {
        let catalog = NativeCatalog { request in
            XCTAssertEqual(request.url?.path, "/api/pc/classify/playlist/getTagList")
            return try Self.response(["code": 200, "data": [["name": "风格", "data": [
                ["id": "rock", "name": "摇滚", "digest": "10000"]]]]], request)
        }
        let result = try await catalog.homeContents(.kw, kind: .playlist)
        XCTAssertEqual(result, .categories([.init(id: "rock-10000", name: "摇滚", group: "风格")]))
    }

    func testBoardHomeFlattensEveryGroupIntoDirectBoardLinks() async throws {
        let catalog = NativeCatalog { request in
            XCTAssertEqual(request.url?.path, "/api/pc/bang/list")
            return try Self.response(["child": [["id": "official", "name": "官方榜", "child": [
                ["source": "2", "sourceid": "16", "name": "新歌榜"]]],
                ["id": "global", "name": "全球榜", "child": [
                    ["source": "2", "sourceid": "17", "name": "欧美榜"]]]]], request)
        }
        let result = try await catalog.homeContents(.kw, kind: .board)
        guard case .boards(let boards) = result else { return XCTFail("Home must show boards, not their groups") }
        XCTAssertEqual(boards.map(\.title), ["新歌榜", "欧美榜"])
        XCTAssertEqual(boards.map(\.key), ["16", "17"])
        XCTAssertTrue(boards.allSatisfy { $0.site == .kw && $0.kind == .board })
    }

    func testUngroupedBoardsStayNavigableAndRefreshBypassesOldResults() async throws {
        for site in [MusicSite.kg, .wy] {
            let calls = Calls()
            let catalog = NativeCatalog { request in
                let name = "榜单\(await calls.next())"
                if site == .kg {
                    return try Self.response(["status": 1, "data": ["info": [
                        ["rankid": "1", "rankname": name, "isvol": 1]]]], request)
                }
                return try Self.response(["code": 200, "list": [["id": "1", "name": name]]], request)
            }
            let result = try await catalog.homeContents(site, kind: .board)
            guard case .boards(let boards) = result else { return XCTFail("No named taxonomy must still expose board links") }
            XCTAssertEqual(boards.map(\.key), ["1"])
            XCTAssertEqual(boards.first?.kind, .board)
            let cached = try await catalog.homeContents(site, kind: .board)
            XCTAssertEqual(cached, result)
            let refreshed = try await catalog.homeContents(site, kind: .board, refresh: true)
            guard case .boards(let fresh) = refreshed else { return XCTFail("Expected boards") }
            XCTAssertEqual(fresh.first?.title, "榜单2")
        }
    }

    func testQQAndMiguBoardHomesIncludeEveryGroup() async throws {
        for site in [MusicSite.tx, .mg] {
            let calls = Calls()
            let catalog = NativeCatalog { request in
                _ = await calls.next()
                if site == .tx {
                    return try Self.response(["code": 0, "req": ["code": 0, "data": ["group": [
                        ["groupId": 10, "groupName": "官方榜", "toplist": [["topId": 1, "title": "热歌榜"]]],
                        ["groupId": 20, "groupName": "全球榜", "toplist": [["topId": 2, "title": "新歌榜"]]]]]]], request)
                }
                return try Self.response(["code": "000000", "data": ["contents": [
                    ["view": "special", "style": "特色榜", "contents": [["rankId": "1", "rankName": "热歌榜"]]],
                    ["view": "normal", "style": "尖叫榜", "contents": [["rankId": "2", "rankName": "新歌榜"]]]]]], request)
            }
            let result = try await catalog.homeContents(site, kind: .board)
            guard case .boards(let boards) = result else { return XCTFail("Expected direct board links for \(site)") }
            XCTAssertEqual(boards.map(\.title), ["热歌榜", "新歌榜"])
            XCTAssertEqual(boards.map(\.key), ["1", "2"])
            XCTAssertTrue(boards.allSatisfy { $0.site == site && $0.kind == .board })
            let count = await calls.count
            XCTAssertEqual(count, 1, "Do not request a separate taxonomy before loading boards")
        }
    }

    func testUngroupedBoardLinksIncludeAllPages() async throws {
        let catalog = NativeCatalog { request in
            let rows = (1...101).map { ["id": String($0), "name": "榜单\($0)"] }
            return try Self.response(["code": 200, "list": rows], request)
        }
        let result = try await catalog.homeContents(.wy, kind: .board)
        guard case .boards(let boards) = result else { return XCTFail("Expected boards") }
        XCTAssertEqual(boards.count, 101)
        XCTAssertEqual(boards.last?.key, "101")
    }

    func testAppleHomeUsesGenresAndFixedChartCategories() async throws {
        let catalog = NativeCatalog(appleMusic: AppleMusicCatalog(transport: { request in
            XCTAssertEqual(request.url?.path, "/v1/catalog/us/genres")
            return try Self.response(["data": [["id": "20", "type": "genres", "attributes": ["name": "另类"]]]], request)
        }, storefront: { "us" }))
        let result = try await catalog.homeContents(.am, kind: .board)
        guard case .categories(let categories) = result else { return XCTFail("Expected chart categories") }
        XCTAssertEqual(categories.map(\.id), ["most-played-songs", "most-played-albums", "daily-global-top-charts", "genre.20"])
    }

    func testLiveHomeEntries() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LX_HOME_LIVE"] == "1", "Opt-in home catalog probe")
        let catalog = NativeCatalog()
        for site in MusicSite.allCases where site != .am {
            for kind in [CatalogKind.board, .playlist] {
                do {
                let result = try await catalog.homeContents(site, kind: kind, refresh: true)
                let count: Int
                switch result {
                case .categories(let categories): count = categories.count
                case .boards(let boards): count = boards.count
                }
                print("HOME \(site.rawValue) \(kind.rawValue): \(count)")
                XCTAssertGreaterThan(count, 0, "\(site.rawValue) \(kind.rawValue)")
                } catch { XCTFail("HOME \(site.rawValue) \(kind.rawValue): \(error)") }
            }
        }
    }
}
