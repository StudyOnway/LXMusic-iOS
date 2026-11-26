import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LXMusicIOSNative

// T7 公开歌单导入（FR-025..029，BR-005，AC-025..029）：
// 链接解析样本表走离线 fixture，导入管线走注入传输/注入短链解析器 + 沙盒仓库，全部离线可跑。
@available(iOS 15, *)
@MainActor
final class MusicPlaylistImportTests: XCTestCase {

    func testCloneCollectsEveryPageAndDeduplicatesInOrder() async throws {
        let a = CatalogItem(site: .kw, kind: .song, key: "a", title: "A")
        let b = CatalogItem(site: .kw, kind: .song, key: "b", title: "B")
        var requested: [Int] = []
        let songs = try await MusicPlaylistImportModel.collectTracks { page in
            requested.append(page)
            return CatalogPage(items: page == 1 ? [a] : [a, b], hasMore: page == 1)
        }
        XCTAssertEqual(songs, [a, b])
        XCTAssertEqual(requested, [1, 2])
    }

    func testCloneDoesNotTreatRepeatingPagesOrFailuresAsComplete() async {
        let song = CatalogItem(site: .kw, kind: .song, key: "a", title: "A")
        do {
            _ = try await MusicPlaylistImportModel.collectTracks { _ in CatalogPage(items: [song], hasMore: true) }
            XCTFail("Repeated page must fail")
        } catch { }
        do {
            _ = try await MusicPlaylistImportModel.collectTracks { page in
                if page == 2 { throw URLError(.timedOut) }
                return CatalogPage(items: [song], hasMore: true)
            }
            XCTFail("Partial clone must fail")
        } catch { }
    }

    // MARK: 链接样本表 fixture（AC-026/027）

    private func linkSamples() throws -> [String: Any] {
        let url = Bundle.module.bundleURL.appendingPathComponent("Fixtures/playlistimport/link-samples.json")
        return try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    }

    private func assertSamples(_ samples: [[String: Any]], expect site: PlaylistShareLinkMatcher) throws {
        XCTAssertGreaterThanOrEqual(samples.count, 5)
        for sample in samples {
            let input = sample["input"] as! String
            let parsed = try XCTUnwrap(MusicPlaylistLinkParser.parse(input), "解析失败：\(input)")
            if sample["short"] != nil {
                let linkURL = try XCTUnwrap(URL(string: (sample["url"] as? String) ?? input))
                XCTAssertEqual(parsed, .short(linkURL), "样本不符：\(input)")
                let resolved = try XCTUnwrap(URL(string: sample["resolved"] as! String))
                let expected = site == .tx ? PlaylistShareLink.qq(sample["id"] as! String) : .netease(sample["id"] as! String)
                XCTAssertEqual(MusicPlaylistLinkParser.parse(url: resolved), expected, "落地形态不符：\(resolved)")
            } else {
                let expected = site == .tx ? PlaylistShareLink.qq(sample["id"] as! String) : .netease(sample["id"] as! String)
                XCTAssertEqual(parsed, expected, "样本不符：\(input)")
            }
        }
    }

    private enum PlaylistShareLinkMatcher { case tx, wy }

    func testLinkSampleTableQQFormsResolvePlaylistID() throws {  // AC-026
        try assertSamples(try linkSamples()["qq"] as! [[String: Any]], expect: .tx)
    }

    func testLinkSampleTableNetEaseFormsResolvePlaylistID() throws {  // AC-027
        try assertSamples(try linkSamples()["netease"] as! [[String: Any]], expect: .wy)
    }

    func testLinkSampleTableInvalidInputsReject() throws {
        let samples = try linkSamples()["invalid"] as! [[String: Any]]
        XCTAssertGreaterThanOrEqual(samples.count, 4)
        for sample in samples {
            XCTAssertNil(MusicPlaylistLinkParser.parse(sample["input"] as! String), "应拒绝：\(sample)")
        }
    }

    // MARK: 沙盒与请求记录

    private actor RequestLog {
        var urls: [URL] = []
        func add(_ url: URL) { urls.append(url) }
        func snapshot() -> [URL] { urls }
    }

    /// 请求次序计数（注入闭包按次序变换行为，验证失败重试一次）。
    private actor AttemptCounter {
        private(set) var count = 0
        func tick() -> Int { count += 1; return count }
    }

    private func sandboxStore() throws -> MusicLibraryStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return MusicLibraryStore(directory: directory)
    }

    // MARK: 离线响应体构造（纯静态函数，避免传输闭包捕获测试实例）

    private nonisolated static func qqPageBody(title: String, total: Int, begin: Int, count: Int, brokenRows: Int = 0,
                                   reqCode: Int = 0) throws -> String {
        var rows: [[String: Any]] = []
        for i in begin..<(begin + count) {
            if i - begin < brokenRows {
                rows.append(["name": "", "title": ""])
            } else {
                rows.append(["mid": "M\(i)", "title": "歌曲\(i)", "name": "歌曲\(i)",
                             "singer": [["name": "歌手\(i)"]],
                             "album": ["mid": "AL\(i)", "name": "专辑\(i)"],
                             "interval": 200,
                             "file": ["size_128mp3": 1024]])
            }
        }
        let body: [String: Any] = ["code": 0, "req": [
            "code": reqCode,
            "data": ["dirinfo": ["title": title], "total_song_num": total, "songlist": rows]]]
        return String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
    }

    private nonisolated static func neteaseDetailBody(name: String, ids: [Int]) throws -> String {
        let body: [String: Any] = ["code": 200, "playlist": [
            "name": name, "trackCount": ids.count, "userId": 1, "tracks": [],
            "trackIds": ids.map { ["id": $0] }]]
        return String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
    }

    private nonisolated static func neteaseSongBody(ids: [Int]) throws -> String {
        let body: [String: Any] = ["code": 200, "privileges": [],
                                   "songs": ids.map { id in
                                       ["id": id, "name": "歌曲\(id)",
                                        "ar": [["name": "歌手\(id)"]],
                                        "al": ["name": "专辑\(id)", "picUrl": "https://p.music.126.net/x\(id).jpg"],
                                        "dt": 200000] as [String: Any] }]
        return String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
    }

    private nonisolated static func plainBody(_ body: String) -> String { body }

    private nonisolated static func respond(_ request: URLRequest, body: String) throws -> (Data, URLResponse) {
        let response = HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }

    // MARK: 管线（AC-025）

    func testNeteaseImportCreatesLocalCopySkippingUnavailableTracks() async throws {
        let store = try sandboxStore()
        let detail = try Self.neteaseDetailBody(name: "示例歌单", ids: [1, 2, 3, 4, 5])
        let log = RequestLog()
        let catalog = NativeCatalog { request in
            guard let url = request.url else { throw URLError(.badURL) }
            await log.add(url)
            let path = url.path
            if path.contains("v6/playlist/detail") { return try Self.respond(request, body: detail) }
            if path.contains("v3/song/detail") {
                let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
                let ids = (components.queryItems?.first { $0.name == "ids" }?.value ?? "")
                    .split(separator: ",").compactMap { Int($0) }
                return try Self.respond(request, body: Self.neteaseSongBody(ids: ids.filter { $0 != 5 }))
            }
            throw URLError(.badURL)
        }
        let model = MusicPlaylistImportModel(catalog: catalog, store: store)
        model.linkText = "分享 歌单《示例歌单》 https://music.163.com/#/playlist?id=6671216522 (@网易云音乐)"

        await model.run()

        XCTAssertEqual(model.phase, .done("已导入 4 首，1 首失败"))
        XCTAssertEqual(model.importedCount, 4)
        XCTAssertEqual(model.failedCount, 1)
        XCTAssertEqual(model.totalCount, 5)
        let playlists = store.playlists
        XCTAssertEqual(playlists.count, 1)
        XCTAssertEqual(playlists.first?.name, "示例歌单")
        XCTAssertEqual(playlists.first?.songs.map(\.key), ["1", "2", "3", "4"])
        for song in playlists.first?.songs ?? [] {
            XCTAssertEqual(song.site, .wy)
            XCTAssertEqual(song.kind, .song)
            XCTAssertFalse(song.title.isEmpty)
        }
        let urls = await log.snapshot()
        XCTAssertTrue(urls.allSatisfy { $0.scheme == "https" })  // ATS：接口必须 https
        XCTAssertTrue(urls.allSatisfy { $0.host == "music.163.com" })
    }

    func testQQImportPaginatesSeriallyAndCreatesCopy() async throws {
        let store = try sandboxStore()
        let log = RequestLog()
        let catalog = NativeCatalog { request in
            guard let url = request.url else { throw URLError(.badURL) }
            await log.add(url)
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            let dataParam = try XCTUnwrap(components.queryItems?.first { $0.name == "data" }?.value)
            let payload = try JSONSerialization.jsonObject(with: Data(dataParam.utf8)) as! [String: Any]
            let req = payload["req"] as! [String: Any]
            XCTAssertEqual(req["module"] as? String, "music.srfDissInfo.aiDissInfo")
            XCTAssertEqual(req["method"] as? String, "uniform_get_Dissinfo")
            let param = req["param"] as! [String: Any]
            let begin = (param["song_begin"] as! NSNumber).intValue
            // 模拟服务端每页上限 2 条（请求 song_num=100 也只回 2 条），验证串行翻页。
            let num = min((param["song_num"] as! NSNumber).intValue, 2)
            let end = min(begin + num, 5)
            let body = try Self.qqPageBody(title: "示例合集", total: 5, begin: begin, count: end - begin)
            return try Self.respond(request, body: body)
        }
        let model = MusicPlaylistImportModel(catalog: catalog, store: store)
        model.linkText = "https://y.qq.com/n/ryqq/playlist/9738752316"

        await model.run()

        XCTAssertEqual(model.phase, .done("已导入 5 首"))
        XCTAssertEqual(model.importedCount, 5)
        XCTAssertEqual(model.failedCount, 0)
        XCTAssertEqual(model.totalCount, 5)
        let playlist = try XCTUnwrap(store.playlists.first)
        XCTAssertEqual(playlist.name, "示例合集")
        XCTAssertEqual(playlist.songs.map(\.key), ["M0", "M1", "M2", "M3", "M4"])
        for song in playlist.songs {
            XCTAssertEqual(song.site, .tx)
            XCTAssertEqual(song.kind, .song)
        }
        // 分页串行：song_begin 依次 0/2/4，全部 https
        let urls = await log.snapshot()
        XCTAssertTrue(urls.allSatisfy { $0.scheme == "https" && $0.host == "u.y.qq.com" })
        let begins = try urls.map { url -> Int in
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            let dataParam = try XCTUnwrap(components.queryItems?.first { $0.name == "data" }?.value)
            let payload = try JSONSerialization.jsonObject(with: Data(dataParam.utf8)) as! [String: Any]
            return ((payload["req"] as! [String: Any])["param"] as! [String: Any])["song_begin"] as! Int
        }
        XCTAssertEqual(begins, [0, 2, 4])
    }

    // MARK: 部分失败跳过与重复导入（AC-028）

    func testQQImportSkipsUnmappableRowsAndCountsFailures() async throws {
        let store = try sandboxStore()
        let body = try Self.qqPageBody(title: "示例合集", total: 3, begin: 0, count: 3, brokenRows: 1)
        let catalog = NativeCatalog { request in try Self.respond(request, body: body) }
        let model = MusicPlaylistImportModel(catalog: catalog, store: store)
        model.linkText = "https://y.qq.com/n/ryqq/playlist/9738752316"

        await model.run()

        XCTAssertEqual(model.phase, .done("已导入 2 首，1 首失败"))
        XCTAssertEqual(model.importedCount, 2)
        XCTAssertEqual(model.failedCount, 1)
        XCTAssertEqual(store.playlists.first?.songs.count, 2)
    }

    func testImportWithNoImportableTracksReportsFailureAndCreatesNothing() async throws {
        let store = try sandboxStore()
        let body = try Self.qqPageBody(title: "示例合集", total: 3, begin: 0, count: 3, brokenRows: 3)
        let catalog = NativeCatalog { request in try Self.respond(request, body: body) }
        let model = MusicPlaylistImportModel(catalog: catalog, store: store)
        model.linkText = "https://y.qq.com/n/ryqq/playlist/9738752316"

        await model.run()

        XCTAssertEqual(model.phase, .failed("没有可导入的歌曲"))
        XCTAssertTrue(store.playlists.isEmpty)
    }

    func testDuplicateImportGeneratesSeparateCopyWithoutMerging() async throws {
        let store = try sandboxStore()
        let missingDetail = try Self.neteaseDetailBody(name: "示例歌单", ids: [1, 2, 9])
        let catalog = NativeCatalog { request in
            let path = request.url?.path ?? ""
            if path.contains("v6/playlist/detail") { return try Self.respond(request, body: missingDetail) }
            let components = try XCTUnwrap(URLComponents(url: request.url!, resolvingAgainstBaseURL: false))
            let ids = (components.queryItems?.first { $0.name == "ids" }?.value ?? "")
                .split(separator: ",").compactMap { Int($0) }
            return try Self.respond(request, body: Self.neteaseSongBody(ids: ids.filter { $0 != 9 }))
        }
        let model = MusicPlaylistImportModel(catalog: catalog, store: store)
        model.linkText = "https://music.163.com/#/playlist?id=6671216522"

        await model.run()
        XCTAssertEqual(model.phase, .done("已导入 2 首，1 首失败"))
        await model.run()
        XCTAssertEqual(model.phase, .done("已导入 2 首，1 首失败"))

        let playlists = store.playlists
        XCTAssertEqual(playlists.count, 2)  // 重复导入生成新副本，不合并
        XCTAssertEqual(playlists.map(\.name), ["示例歌单", "示例歌单"])
        XCTAssertNotEqual(playlists[0].id, playlists[1].id)
        XCTAssertEqual(playlists[0].songs.map(\.key), ["1", "2"])
        XCTAssertEqual(playlists[1].songs.map(\.key), ["1", "2"])
    }

    // MARK: 短链解析（AC-027 集成）

    func testNeteaseShortLinkResolvesThroughRedirectAndImports() async throws {
        let store = try sandboxStore()
        let detail = try Self.neteaseDetailBody(name: "示例歌单", ids: [1, 2, 3, 4, 5])
        let log = RequestLog()
        let catalog = NativeCatalog { request in
            let path = request.url?.path ?? ""
            if path.contains("v6/playlist/detail") {
                await log.add(request.url!)
                return try Self.respond(request, body: detail)
            }
            if path.contains("v3/song/detail") {
                let components = try XCTUnwrap(URLComponents(url: request.url!, resolvingAgainstBaseURL: false))
                let ids = (components.queryItems?.first { $0.name == "ids" }?.value ?? "")
                    .split(separator: ",").compactMap { Int($0) }
                return try Self.respond(request, body: Self.neteaseSongBody(ids: ids))
            }
            throw URLError(.badURL)
        }
        let resolver: @Sendable (URL) async throws -> URL = { url in
            URL(string: "https://y.music.163.com/m/playlist?id=6671216522&userid=1&from=\(url.host ?? "")")!
        }
        let model = MusicPlaylistImportModel(catalog: catalog, store: store, resolveRedirect: resolver)
        model.linkText = "分享 歌单《示例歌单》 https://163cn.tv/zoIxm3 (@网易云音乐)"

        await model.run()

        XCTAssertEqual(model.phase, .done("已导入 5 首"))
        XCTAssertEqual(store.playlists.first?.name, "示例歌单")
        let urls = await log.snapshot()
        XCTAssertEqual(urls.count, 1)
        XCTAssertTrue(try XCTUnwrap(urls.first).query?.contains("id=6671216522") ?? false)
    }

    func testShortLinkResolutionFailureRetriesOnceAndSucceeds() async throws {
        // 约束「失败重试一次」覆盖管线全部网络步骤，含短链重定向解析。
        let store = try sandboxStore()
        let detail = try Self.neteaseDetailBody(name: "示例歌单", ids: [1, 2])
        let attempts = AttemptCounter()
        let catalog = NativeCatalog { request in
            let path = request.url?.path ?? ""
            if path.contains("v6/playlist/detail") { return try Self.respond(request, body: detail) }
            if path.contains("v3/song/detail") {
                let components = try XCTUnwrap(URLComponents(url: request.url!, resolvingAgainstBaseURL: false))
                let ids = (components.queryItems?.first { $0.name == "ids" }?.value ?? "")
                    .split(separator: ",").compactMap { Int($0) }
                return try Self.respond(request, body: Self.neteaseSongBody(ids: ids))
            }
            throw URLError(.badURL)
        }
        let resolver: @Sendable (URL) async throws -> URL = { _ in
            if await attempts.tick() == 1 { throw URLError(.timedOut) }
            return URL(string: "https://y.music.163.com/m/playlist?id=6671216522")!
        }
        let model = MusicPlaylistImportModel(catalog: catalog, store: store, resolveRedirect: resolver)
        model.linkText = "https://163cn.tv/zoIxm3"

        await model.run()

        XCTAssertEqual(model.phase, .done("已导入 2 首"))
        XCTAssertEqual(store.playlists.first?.name, "示例歌单")
        let attemptsCount = await attempts.count
        XCTAssertEqual(attemptsCount, 2)  // 1 失败 + 1 重试成功
    }

    // MARK: 错误分类（AC-029）

    func testQQNonZeroRequestCodeReportsLoginRequired() async throws {
        let message = try await importFailureMessage(
            link: "https://y.qq.com/n/ryqq/playlist/9738752316",
            transport: { request in try Self.respond(request, body: Self.qqPageBody(title: "", total: 0, begin: 0, count: 0, reqCode: 5)) })
        XCTAssertEqual(message, MusicPlaylistImportModel.loginRequiredMessage)
        XCTAssertEqual(message, "该歌单需要登录访问")
    }

    func testQQEmptyDirinfoReportsNotFound() async throws {
        let message = try await importFailureMessage(
            link: "https://y.qq.com/n/ryqq/playlist/9738752316",
            transport: { request in try Self.respond(request, body: Self.qqPageBody(title: "", total: 0, begin: 0, count: 0)) })
        XCTAssertEqual(message, MusicPlaylistImportModel.notFoundMessage)
        XCTAssertEqual(message, "歌单不存在或链接无效")
    }

    func testNetEaseCode404ReportsNotFound() async throws {
        let message = try await importFailureMessage(
            link: "https://music.163.com/#/playlist?id=999999999999",
            transport: { request in try Self.respond(request, body: Self.plainBody(#"{"code":404}"#)) })
        XCTAssertEqual(message, "歌单不存在或链接无效")
    }

    func testNetEaseCode301ReportsLoginRequired() async throws {
        let message = try await importFailureMessage(
            link: "https://music.163.com/#/playlist?id=6671216522",
            transport: { request in try Self.respond(request, body: Self.plainBody(#"{"code":301,"message":"需要登录"}"#)) })
        XCTAssertEqual(message, "该歌单需要登录访问")
    }

    func testNetEaseEmptyTrackIDsReportsLoginRequired() async throws {
        // 实测：他人「我喜欢的音乐」占位歌单免登录返回 code 200 + trackCount 0 + trackIds 空
        let message = try await importFailureMessage(
            link: "https://music.163.com/#/playlist?id=9738752316",
            transport: { request in try Self.respond(request, body: Self.neteaseDetailBody(name: "我喜欢的音乐", ids: [])) })
        XCTAssertEqual(message, "该歌单需要登录访问")
    }

    func testUnparseableTextReportsNotFoundMessage() async throws {
        let store = try sandboxStore()
        let model = MusicPlaylistImportModel(catalog: NativeCatalog(), store: store)
        model.linkText = "打开QQ音乐，搜索歌单名字收听"

        await model.run()

        XCTAssertEqual(model.phase, .failed("歌单不存在或链接无效"))
        XCTAssertTrue(store.playlists.isEmpty)
    }

    private func importFailureMessage(link: String, transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) async throws -> String {
        let store = try sandboxStore()
        let model = MusicPlaylistImportModel(catalog: NativeCatalog(transport: transport), store: store)
        model.linkText = link
        await model.run()
        guard case let .failed(message) = model.phase else {
            XCTFail("期望失败阶段，实际：\(model.phase)")
            return ""
        }
        XCTAssertTrue(store.playlists.isEmpty)  // 失败不得产生副本
        return message
    }

    // MARK: 取消与重试（BR-005 分页礼貌：串行 + 失败重试一次）

    func testCancelledImportDiscardsEntireBatch() async throws {
        let store = try sandboxStore()
        let catalog = NativeCatalog { _ in
            try await Task.sleep(nanoseconds: 10_000_000_000)  // 取消即唤醒
            throw URLError(.timedOut)
        }
        let model = MusicPlaylistImportModel(catalog: catalog, store: store)
        model.linkText = "https://music.163.com/#/playlist?id=6671216522"

        model.startImport()
        model.cancel()
        await model.task?.value

        XCTAssertEqual(model.phase, .cancelled)
        XCTAssertTrue(store.playlists.isEmpty)  // 取消整批丢弃，不落库
    }

    func testTransientPageFailureRetriesOnceAndSucceeds() async throws {
        let store = try sandboxStore()
        let log = RequestLog()
        let failedBody = try Self.qqPageBody(title: "示例合集", total: 4, begin: 0, count: 4)
        let catalog = NativeCatalog { request in
            guard let url = request.url else { throw URLError(.badURL) }
            await log.add(url)
            // 第 1 次请求失败（模型层失败重试一次），其后成功
            let count = await log.snapshot().count
            if count == 1 { throw URLError(.timedOut) }
            return try Self.respond(request, body: failedBody)
        }
        let model = MusicPlaylistImportModel(catalog: catalog, store: store)
        model.linkText = "https://y.qq.com/n/ryqq/playlist/9738752316"

        await model.run()

        XCTAssertEqual(model.phase, .done("已导入 4 首"))
        let count = await log.snapshot().count
        XCTAssertEqual(count, 2)  // 1 失败 + 1 重试成功（单页全量）
    }

    func testPersistentFailureReportsImportFailedWithoutCreatingPlaylist() async throws {
        let store = try sandboxStore()
        let catalog = NativeCatalog { _ in throw URLError(.timedOut) }
        let model = MusicPlaylistImportModel(catalog: catalog, store: store)
        model.linkText = "https://music.163.com/#/playlist?id=6671216522"

        await model.run()

        guard case let .failed(message) = model.phase else {
            return XCTFail("期望失败阶段，实际：\(model.phase)")
        }
        XCTAssertTrue(message.hasPrefix("导入失败"))
        XCTAssertTrue(store.playlists.isEmpty)
    }

    // MARK: 仓库副本重名（FR-028 落点）

    func testImportCopyAllowsDuplicateNamesWhileManualCreationStillRejects() throws {
        let store = try sandboxStore()
        let song = CatalogItem(site: .tx, kind: .song, key: "1", title: "A")
        try store.createPlaylist(named: "同名歌单")
        XCTAssertThrowsError(try store.createPlaylist(named: "同名歌单"))  // 手工新建仍拒绝重名
        try store.createPlaylist(named: "同名歌单", adding: [song], allowDuplicateName: true)
        XCTAssertEqual(store.playlists.count, 2)
        XCTAssertEqual(store.playlists.map(\.name), ["同名歌单", "同名歌单"])
    }
}
