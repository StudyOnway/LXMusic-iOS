import XCTest
@testable import LXMusicIOSNative

// T8 专辑页 Apple Music 重设计：艺人跳转决策（FR-020/AC-023）、••• 菜单条目映射
// （FR-019/AC-022）、信息行占位渲染（FR-018）、状态徽标新词（FR-016）、共享专辑
// 口令接线（FR-011/AC-016）。全部 Foundation-only，Linux 可测。
@available(iOS 15, *)
final class ArtistNavigationDecisionTests: XCTestCase {
    // MARK: 艺人跳转决策（FR-020：fields 有歌手 ID 直达，只有名字走搜索）

    func testDecideBuildsDirectArtistItemFromArtistIDField() {
        let item = MusicAlbumArtistRoute.decide(fields: ["artistId": "12345"], site: .wy, artistName: "周杰伦")
        XCTAssertEqual(item, CatalogItem(site: .wy, kind: .artist, key: "12345", title: "周杰伦"))
    }

    func testDecideAcceptsSingerIDFieldConvention() {
        let item = MusicAlbumArtistRoute.decide(fields: ["singerId": "abc"], site: .kg, artistName: "歌手")
        XCTAssertEqual(item?.key, "abc")
        XCTAssertEqual(item?.kind, .artist)
        XCTAssertEqual(item?.site, .kg)
    }

    func testAppleArtistNavigationKeepsCatalogStorefront() {
        let item = MusicAlbumArtistRoute.decide(fields: ["artistId": "123", "storefront": "jp", "songmid": "456"],
                                               site: .am, artistName: "Artist")
        XCTAssertEqual(item?.fields, ["storefront": "jp"])
        XCTAssertEqual(item?.key, "123")
    }

    func testAppleShareLinksRoundTripStorefront() throws {
        let song = CatalogItem(site: .am, kind: .song, key: "1", title: "Song", fields: ["storefront": "jp"])
        let songURL = try XCTUnwrap(SongTokenLink(item: song)?.url)
        XCTAssertEqual(SongTokenLink(url: songURL)?.fields["storefront"], "jp")
        let album = CatalogItem(site: .am, kind: .album, key: "2", title: "Album", fields: ["storefront": "gb"])
        let albumURL = try XCTUnwrap(AlbumTokenLink(item: album)?.url)
        XCTAssertEqual(AlbumTokenLink(url: albumURL)?.storefront, "gb")
    }

    func testDecideReturnsNilForNameOnlyPlatforms() {
        // 现状五站曲目 fields 均未携带歌手 ID（只有 songmid/hash/albumId 等解析参数）。
        let fields = ["songmid": "1", "hash": "h", "albumId": "9"]
        XCTAssertNil(MusicAlbumArtistRoute.decide(fields: fields, site: .tx, artistName: "歌手"))
        XCTAssertNil(MusicAlbumArtistRoute.decide(fields: [:], site: .kw, artistName: "歌手"))
    }

    func testDecideIgnoresBlankIDValuesAndBlankNames() {
        XCTAssertNil(MusicAlbumArtistRoute.decide(fields: ["artistId": ""], site: .mg, artistName: "歌手"))
        XCTAssertNil(MusicAlbumArtistRoute.decide(fields: ["artistId": "1"], site: .mg, artistName: ""))
        // 空白 ID 回退到后续键。
        XCTAssertEqual(MusicAlbumArtistRoute.decide(fields: ["artistId": "", "singerId": "7"], site: .mg, artistName: "歌手")?.key, "7")
    }

    // MARK: ••• 菜单条目映射（FR-019：添加/继续添加/共享/移除按状态出现）

    func testMenuActionsForNotAddedAlbum() {
        XCTAssertEqual(MusicAlbumMenuAction.menuActions(hasRecord: false, isComplete: false, downloading: false),
                       [.add, .share])
    }

    func testMenuActionsForIncompleteAlbumOffersResumeAndRemove() {
        XCTAssertEqual(MusicAlbumMenuAction.menuActions(hasRecord: true, isComplete: false, downloading: false),
                       [.resume, .share, .remove])
    }

    func testMenuActionsForCompleteAlbumHidesAddEntry() {
        XCTAssertEqual(MusicAlbumMenuAction.menuActions(hasRecord: true, isComplete: true, downloading: false),
                       [.share, .remove])
    }

    func testMenuActionsWhileDownloadingOnlyOfferShare() {
        XCTAssertEqual(MusicAlbumMenuAction.menuActions(hasRecord: true, isComplete: false, downloading: true),
                       [.share])
    }

    func testMenuActionTitlesUseDownloadCopyMapNewWords() {
        XCTAssertEqual(MusicAlbumMenuAction.add.title, "添加到资料库")
        XCTAssertEqual(MusicAlbumMenuAction.resume.title, "继续添加")
        XCTAssertEqual(MusicAlbumMenuAction.resume.title, DownloadCopyMap.pairs["继续下载"])
        XCTAssertEqual(MusicAlbumMenuAction.share.title, "共享专辑")
        XCTAssertEqual(MusicAlbumMenuAction.remove.title, "移除")
    }

    // MARK: 信息行占位渲染（FR-018：年份/音质按数据有无拼接，无数据显示为空；T9 供给数据）

    func testInfoLineEmptyWithoutData() {
        XCTAssertEqual(MusicAlbumInfoLine.text(year: nil, quality: nil), "")
        XCTAssertEqual(MusicAlbumInfoLine.text(year: "", quality: ""), "")
    }

    func testInfoLineShowsOnlyPresentData() {
        XCTAssertEqual(MusicAlbumInfoLine.text(year: "1998", quality: nil), "1998")
        XCTAssertEqual(MusicAlbumInfoLine.text(year: nil, quality: "Hi-Res"), "Hi-Res")
        XCTAssertEqual(MusicAlbumInfoLine.text(year: "1998", quality: "Hi-Res"), "1998 • Hi-Res")
    }

    // MARK: 状态徽标新词（FR-016/AC-020：查 DownloadCopyMap，专辑页不再出现「下载」动作词）

    private func track(_ state: MusicAlbumTrackState) -> MusicAlbumTrack {
        MusicAlbumTrack(item: CatalogItem(site: .tx, kind: .song, key: "t", title: "歌", subtitle: "歌手"),
                        state: state)
    }

    func testTrackStateTextUsesAddedWording() {
        XCTAssertEqual(albumTrackStateText(track(.downloaded), downloadingAlbumID: nil,
                                           downloadingTrackID: nil, albumID: "a"), "已添加")
        XCTAssertEqual(albumTrackStateText(track(.pending), downloadingAlbumID: nil,
                                           downloadingTrackID: nil, albumID: "a"), "待添加")
        XCTAssertEqual(albumTrackStateText(track(.failed), downloadingAlbumID: nil,
                                           downloadingTrackID: nil, albumID: "a"), "添加失败")
    }

    func testActiveTrackShowsInProgressWord() {
        // 进行中匹配键是曲目完整身份（item.id），与 store 的 downloadingTrackID 同源。
        let pending = track(.pending)
        let failed = track(.failed)
        XCTAssertEqual(albumTrackStateText(pending, downloadingAlbumID: "a",
                                           downloadingTrackID: pending.item.id, albumID: "a"), "正在添加")
        XCTAssertEqual(albumTrackStateText(failed, downloadingAlbumID: "a",
                                           downloadingTrackID: failed.item.id, albumID: "a"), "正在添加")
    }

    func testFailureSummaryUsesNewWording() {
        XCTAssertTrue(DownloadCopyMap.failureSummary(2).contains("2 首添加失败"))
    }

    // MARK: 共享专辑口令接线（FR-011/AC-016：shareAlbum 消费 AlbumTokenLink 的契约）

    func testAlbumTokenFingerprintMatchesCatalogIdentityForDedupe() {
        let item = CatalogItem(site: .kg, kind: .album, key: "42", title: "Night", subtitle: "Singer")
        guard let token = AlbumTokenLink(item: item) else { return XCTFail("专辑条目应能生成口令") }
        // markGenerated 的免提示键 = CatalogItem.id（site:album:key），与歌曲分享同一去重状态。
        XCTAssertEqual(token.fingerprint, item.id)
        XCTAssertTrue(token.text.contains("lxmusic://album?"))
        XCTAssertTrue(token.text.contains("《Night》"))
    }

    func testNonAlbumItemCannotProduceAlbumToken() {
        XCTAssertNil(AlbumTokenLink(item: CatalogItem(site: .kg, kind: .song, key: "1", title: "歌")))
    }
}
