import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LXMusicIOSNative

final class CatalogKuwoArtworkTests: XCTestCase, @unchecked Sendable {
    func testBoardFeedUsesDedicatedCoverFromRecordedResponse() async throws {
        let catalog = fixture(#"""
        {"child":[{"child":[{"source":"2","sourceid":"16","name":"酷我热歌榜",
        "pic":"https://kwimg3.kuwo.cn/star/upload/ecom/1684642476266.png",
        "pic2":"https://zimg.kuwo.cn/bang/0/3/1795499401051_489927.png",
        "pic5":"https://zimg.kuwo.cn/bang/0/3/1795499401051_489927_pc.png","child":[]}]}]}
        """#)
        let boards = try await catalog.collections(.kw, kind: .board)
        XCTAssertEqual(boards.count, 1)
        XCTAssertEqual(boards.first?.artwork?.absoluteString,
                       "https://zimg.kuwo.cn/bang/0/3/1795499401051_489927.png")
    }

    func testPlaylistFeedMapsImageFromRecordedResponse() async throws {
        let catalog = fixture(#"""
        {"code":200,"data":{"total":1,"data":[{"id":"3676839501","name":"停止联系，是我们做过最默契的事",
        "img":"https://img1.kuwo.cn/star/userpl2015/40/22/1766734437016_224578440_500.jpg","uname":"艾米"}]}}
        """#)
        let lists = try await catalog.collections(.kw, kind: .playlist)
        XCTAssertEqual(lists.count, 1)
        XCTAssertEqual(lists.first?.artwork?.absoluteString,
                       "https://img1.kuwo.cn/star/userpl2015/40/22/1766734437016_224578440_500.jpg")
    }

    func testInvalidPreferredFieldsDoNotMaskValidFallbacks() {
        let cases: [(CatalogKind, CatalogRow)] = [
            (.board, ["pic2": "null", "pic": "   ", "pic5": "//image.test/cover.jpg"]),
            (.board, ["pic2": "/relative.png", "pic": "http://image.test/cover.jpg"]),
            (.playlist, ["img": "null", "pic": "https://image.test/cover.jpg"]),
            (.song, ["hts_img": "null", "hts_PICPATH": "https://image.test/cover.jpg"]),
        ]
        for (kind, row) in cases {
            XCTAssertEqual(NativeCatalog.kuwoItem(row, kind).artwork?.absoluteString,
                           "https://image.test/cover.jpg", kind.rawValue)
        }
    }

    func testSongArtworkKeepsExistingFieldPriority() {
        let row: CatalogRow = ["hts_img": "https://image.test/primary.jpg",
                               "hts_PICPATH": "https://image.test/secondary.jpg",
                               "pic": "https://image.test/other.jpg"]
        XCTAssertEqual(NativeCatalog.kuwoItem(row, .song).artwork?.lastPathComponent, "primary.jpg")
    }

    func testRelativeAlbumAndArtistPicturesFromRecordedResponses() {
        XCTAssertEqual(NativeCatalog.kuwoItem(["pic": "120/s4s55/27/258803629.jpg"], .album).artwork?.absoluteString,
                       "https://img1.kuwo.cn/star/albumcover/120/s4s55/27/258803629.jpg")
        XCTAssertEqual(NativeCatalog.kuwoItem(["PICPATH": "240/s4s56/58/291211030.jpg"], .artist).artwork?.absoluteString,
                       "https://img1.kuwo.cn/star/starheads/240/s4s56/58/291211030.jpg")
        XCTAssertNil(NativeCatalog.kuwoItem(["pic": "120/../../secret.jpg"], .album).artwork)
    }

    func testCollectionsStillAcceptLegacyArtworkFields() {
        for kind in [CatalogKind.board, .playlist] {
            for key in ["hts_img", "hts_PICPATH", "pic120"] {
                XCTAssertEqual(NativeCatalog.kuwoItem([key: "https://image.test/legacy.jpg"], kind).artwork?.lastPathComponent,
                               "legacy.jpg", "\(kind): \(key)")
            }
        }
    }

    func testMissingAndInvalidArtworkProducesPlaceholder() {
        let invalid: CatalogRow = ["pic2": "null", "pic": "file:///tmp/cover.png", "pic5": "/relative.png",
                                   "img": " ", "hts_img": "data:image/png;base64,AA==",
                                   "hts_PICPATH": "not-a-url", "pic120": NSNull()]
        for kind in CatalogKind.allCases {
            XCTAssertNil(NativeCatalog.kuwoItem([:], kind).artwork)
            XCTAssertNil(NativeCatalog.kuwoItem(invalid, kind).artwork)
        }
    }

    private func fixture(_ json: String) -> NativeCatalog {
        NativeCatalog { request in
            (Data(json.utf8), HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200,
                                            httpVersion: nil, headerFields: nil)!)
        }
    }
}
