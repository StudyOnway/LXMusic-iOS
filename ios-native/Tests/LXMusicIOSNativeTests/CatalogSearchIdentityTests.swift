import XCTest
@testable import LXMusicIOSNative

final class CatalogSearchIdentityTests: XCTestCase {
    private func item(_ site: MusicSite = .kw, kind: CatalogKind = .song,
                      title: String = "Song", artist: String = "Singer",
                      fields: [String: String] = [:]) -> CatalogItem {
        CatalogItem(site: site, kind: kind, key: "1", title: title, subtitle: artist, fields: fields)
    }

    func testSongAndAlbumNormalizeCaseWidthAndWhitespaceAcrossSites() {
        for kind in [CatalogKind.song, .album] {
            let first = item(kind: kind, title: " ＳＯＮＧ  Name ", artist: "Singer\nName")
            let second = item(.am, kind: kind, title: "song name", artist: "singer name")
            XCTAssertEqual(CatalogSearchIdentity(first), CatalogSearchIdentity(second))
        }
    }

    func testVersionsPunctuationAndDifferentArtistsStayDistinct() {
        let original = CatalogSearchIdentity(item())
        for other in [item(.tx, title: "Song (Live)"), item(.tx, title: "Song (Remix)"),
                      item(.tx, title: "Song!"), item(.tx, artist: "Another Singer"),
                      item(.tx, fields: ["version": "Live"]), item(.tx, fields: ["contentRating": "clean"]),
                      item(.tx, kind: .album)] {
            XCTAssertNotEqual(original, CatalogSearchIdentity(other))
        }
    }

    func testMissingArtistsAndSameNamedArtistsDoNotMergeAcrossSites() {
        for artist in ["", "Unknown Artist", "未知歌手", "群星"] {
            XCTAssertNotEqual(CatalogSearchIdentity(item(artist: artist)), CatalogSearchIdentity(item(.tx, artist: artist)))
        }
        XCTAssertNotEqual(CatalogSearchIdentity(item(kind: .artist)), CatalogSearchIdentity(item(.tx, kind: .artist)))
        XCTAssertEqual(CatalogSearchIdentity(item(kind: .artist)), CatalogSearchIdentity(item(kind: .artist)))
    }
}
