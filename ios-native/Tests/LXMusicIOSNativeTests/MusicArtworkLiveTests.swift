import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LXMusicIOSNative

final class MusicArtworkLiveTests: XCTestCase, @unchecked Sendable {
    func testKuwoArtworkFromListsResolvesToActualImages() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LX_ARTWORK_LIVE"] == "1", "Opt-in live artwork probe")
        let catalog = NativeCatalog()
        let query = CatalogQuery(pageSize: 3)
        let board = CatalogItem(site: .kw, kind: .board, key: "16", title: "酷我热歌榜")
        let boardTracks = try await catalog.tracksPage(board, query: query).items
        XCTAssertEqual(boardTracks.count, 3)
        var items = boardTracks
        items += try await catalog.searchPage("周杰伦", site: .kw, kind: .song, query: query).items
        let playlists = try await catalog.collectionsPage(.kw, kind: .playlist, query: query).items
        let playlist = try XCTUnwrap(playlists.first)
        items.append(playlist)
        items += try await catalog.tracksPage(playlist, query: query).items
        for kind in [CatalogKind.album, .artist] {
            let results = try await catalog.searchPage("周杰伦", site: .kw, kind: kind, query: query).items
            items.append(try XCTUnwrap(results.first))
        }
        for item in items {
            let resolved = await MusicArtworkResolver.shared.url(for: item)
            let url = try XCTUnwrap(resolved, "Missing artwork: \(item.id)")
            let (data, response) = try await MusicScriptHTTP.fetch(
                MusicScriptHTTP.defaultRequest(url, timeout: 20), session: .shared, limit: 16 * 1024 * 1024)
            XCTAssertEqual(response.statusCode, 200, item.id)
            let isImage = data.starts(with: [0xff, 0xd8, 0xff]) || data.starts(with: [0x89, 0x50, 0x4e, 0x47]) ||
                (data.starts(with: Data("RIFF".utf8)) && data.dropFirst(8).starts(with: Data("WEBP".utf8))) ||
                data.starts(with: Data("GIF8".utf8))
            XCTAssertTrue(isImage, "Expected image bytes: \(item.id)")
            print("ARTWORK \(item.id) status=\(response.statusCode) bytes=\(data.count) host=\(url.host ?? "")")
        }
    }
}
