import Foundation
import XCTest
@testable import LXMusicIOSNative

// Opt in with LX_CATALOG_LIVE=1 swift test --filter CatalogLiveTests from ios-native.
final class CatalogLiveTests: XCTestCase, @unchecked Sendable {
    func testKuwo() async throws { try await probe(.kw) }
    func testKugou() async throws { try await probe(.kg) }
    func testQQ() async throws { try await probe(.tx) }
    func testNetEase() async throws { try await probe(.wy) }
    func testMigu() async throws { try await probe(.mg) }

    private func probe(_ site: MusicSite) async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LX_CATALOG_LIVE"] == "1", "Live network probe is opt-in")
        let catalog = NativeCatalog()
        do {
            let words = try await catalog.hot(site)
            print("CATALOG \(site.rawValue) hot: \(words.count)")
            XCTAssertFalse(words.isEmpty)
        } catch { XCTFail("\(site.rawValue) hot: \(error)") }
        for kind in [CatalogKind.song, .album, .artist, .board, .playlist] {
            do {
                let items: [CatalogItem]
                if kind == .board || kind == .playlist { items = try await catalog.collections(site, kind: kind) }
                else { items = try await catalog.search(kind == .album ? "Love" : "周杰伦", site: site, kind: kind) }
                print("CATALOG \(site.rawValue) \(kind.rawValue): \(items.count)")
                XCTAssertFalse(items.isEmpty, "\(site.rawValue) \(kind.rawValue) unexpectedly empty")
                if kind == .song, let track = items.first { checkResolverFields(track) }
                guard kind != .song, let item = items.first else { continue }
                let tracks = try await catalog.tracks(item)
                print("CATALOG \(site.rawValue) \(kind.rawValue) tracks: \(tracks.count)")
                XCTAssertFalse(tracks.isEmpty, "\(site.rawValue) \(kind.rawValue) \(item.key) unexpectedly empty")
                XCTAssertTrue(tracks.allSatisfy { $0.site == site && $0.kind == .song && !$0.key.isEmpty && !$0.title.isEmpty })
                if let track = tracks.first { checkResolverFields(track) }
            } catch { XCTFail("\(site.rawValue) \(kind.rawValue): \(error)") }
        }
    }

    private func checkResolverFields(_ track: CatalogItem) {
        let extras: [String] = switch track.site {
        case .kg: ["hash"]
        case .tx: ["strMediaMid", "songId"]
        case .mg: ["copyrightId"]
        default: []
        }
        for key in ["songmid"] + extras {
            XCTAssertFalse((track.fields[key] ?? "").isEmpty, "\(track.id) missing resolver field \(key)")
        }
    }
}
