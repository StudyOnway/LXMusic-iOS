import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LXMusicIOSNative

final class MusicArtworkResolverTests: XCTestCase, @unchecked Sendable {
    private let song = NativeCatalog.kuwoItem(["id": "668801544", "name": "慌啥子嘛 (赵本山版)", "albumid": "107468365"], .song)
    private let picture = "http://img1.kwcdn.kuwo.cn/star/albumcover/500/s4s55/27/258803629.jpg"

    func testBoardSongWithoutArtworkIsResolvedAndConcurrentConsumersShareLookup() async throws {
        XCTAssertNil(song.artwork)
        let calls = ArtworkLookupCalls()
        let picture = picture
        let resolver = MusicArtworkResolver(transport: { request in
            await calls.record(request)
            try await Task.sleep(nanoseconds: 50_000_000)
            return (Data((picture + "\r\n").utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let results = await withTaskGroup(of: URL?.self) { group in
            for _ in 0..<20 { group.addTask { await resolver.url(for: self.song) } }
            var results: [URL?] = []
            for await url in group { results.append(url) }
            return results
        }
        XCTAssertEqual(results.count, 20)
        XCTAssertTrue(results.allSatisfy { $0?.absoluteString == "https://img1.kuwo.cn/star/albumcover/500/s4s55/27/258803629.jpg" })
        let cached = await resolver.url(for: song)
        XCTAssertEqual(cached, results[0])
        let requests = await calls.requests
        XCTAssertEqual(requests.count, 1)
        let requestURL = try XCTUnwrap(requests.first?.url)
        XCTAssertEqual(requestURL.scheme, "https")
        XCTAssertEqual(requestURL.host, "artistpicserver.kuwo.cn")
        XCTAssertEqual(URLComponents(url: requestURL, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "rid" }?.value, song.key)
    }

    func testExistingURLsAreRepairedWithoutLookupAndBrokenOnesCanBeRefreshed() async {
        let calls = ArtworkLookupCalls()
        let resolver = MusicArtworkResolver(transport: { request in
            await calls.record(request)
            return (Data("https://img2.kuwo.cn/recovered.jpg".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        var item = song
        item.artwork = URL(string: picture)
        let repaired = await resolver.url(for: item)
        let before = await calls.requests.count
        XCTAssertEqual(repaired?.host, "img1.kuwo.cn")
        XCTAssertEqual(before, 0)
        let refreshed = await resolver.url(for: item, ignoringExisting: true)
        XCTAssertEqual(refreshed?.lastPathComponent, "recovered.jpg")
        let after = await calls.requests.count
        XCTAssertEqual(after, 1)
    }

    func testUnsupportedItemsAndLocalFilesNeverQueryKuwo() async {
        let resolver = MusicArtworkResolver(transport: { _ in XCTFail("Unexpected lookup"); throw URLError(.badURL) })
        let items = [CatalogItem(site: .kw, kind: .song, key: "local:123", title: "Local", fields: ["songmid": "123"]),
                     CatalogItem(site: .kw, kind: .song, key: "123&rid=456", title: "Invalid"),
                     CatalogItem(site: .kw, kind: .song, key: "", title: "Empty"),
                     CatalogItem(site: .kw, kind: .album, key: "123", title: "Album"),
                     CatalogItem(site: .tx, kind: .song, key: "123", title: "QQ")]
        for item in items {
            let result = await resolver.url(for: item)
            XCTAssertNil(result)
        }
    }

    func testInvalidServerResponsesDoNotBecomeImageURLs() async {
        let bodies = ["<html>error</html>", "file:///etc/passwd", "data:image/png;base64,AA==",
                      "https://user:password@image.test/a.jpg", "https://image.test/a.jpg\nhttps://image.test/b.jpg",
                      "https://image.test/" + String(repeating: "a", count: 8192)]
        for body in bodies {
            let resolver = MusicArtworkResolver(transport: { request in
                (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            })
            let result = await resolver.url(for: song)
            XCTAssertNil(result)
        }
        let resolver = MusicArtworkResolver(transport: { request in
            (Data("https://image.test/a.jpg".utf8), HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!)
        })
        let limited = await resolver.url(for: song)
        XCTAssertNil(limited)
    }

    func testOfflineFailureIsCachedBrieflyAndCanRecover() async {
        let clock = ArtworkTestClock()
        let calls = ArtworkLookupCalls()
        let resolver = MusicArtworkResolver(now: { clock.now() }, transport: { request in
            await calls.record(request)
            if await calls.requests.count == 1 { throw URLError(.notConnectedToInternet) }
            return (Data("https://img1.kuwo.cn/recovered.jpg".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let first = await resolver.url(for: song)
        let second = await resolver.url(for: song)
        XCTAssertNil(first)
        XCTAssertNil(second)
        let before = await calls.requests.count
        XCTAssertEqual(before, 1)
        clock.advance(31)
        let recovered = await resolver.url(for: song)
        XCTAssertEqual(recovered?.lastPathComponent, "recovered.jpg")
        clock.advance(3601)
        _ = await resolver.url(for: song)
        let after = await calls.requests.count
        XCTAssertEqual(after, 3)
    }

    func testKuwoAliasesAndOtherProvidersNormalizeSafely() {
        for alias in ["kwcdn", "sycdn"] {
            XCTAssertEqual(catalogArtwork("http://img1.\(alias).kuwo.cn/star/cover.jpg")?.absoluteString,
                           "https://img1.kuwo.cn/star/cover.jpg")
        }
        XCTAssertEqual(catalogArtwork("https://img1.kwcdn.kuwo.cn.example.test/cover.jpg")?.host, "img1.kwcdn.kuwo.cn.example.test")
        XCTAssertEqual(catalogArtwork("http://example.test/{size}/cover.jpg")?.absoluteString, "https://example.test/480/cover.jpg")
    }
}

private actor ArtworkLookupCalls {
    var requests: [URLRequest] = []
    func record(_ request: URLRequest) { requests.append(request) }
}

private final class ArtworkTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date()
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return date }
    func advance(_ seconds: TimeInterval) { lock.lock(); defer { lock.unlock() }; date.addTimeInterval(seconds) }
}
