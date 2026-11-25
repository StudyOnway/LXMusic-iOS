import XCTest
@testable import LXMusicIOSNative

// T11 UI 纯逻辑：专辑进度摘要文案与专辑记录→目录条目重建（Foundation-only，Linux 可测）。
@available(iOS 15, *)
final class MusicAlbumViewsTests: XCTestCase {
    private func track(_ key: String, _ state: MusicAlbumTrackState) -> MusicAlbumTrack {
        MusicAlbumTrack(item: CatalogItem(site: .tx, kind: .song, key: key,
                                          title: "歌\(key)", subtitle: "歌手", album: "Night"),
                        state: state)
    }

    // MARK: MusicAlbumProgress（分区/专辑页共用的统计与读法）

    func testEmptyProgressReportsNoTracksAndIncomplete() {
        let progress = MusicAlbumProgress([])
        XCTAssertEqual(progress.total, 0)
        XCTAssertEqual(progress.downloaded, 0)
        XCTAssertEqual(progress.failed, 0)
        XCTAssertEqual(progress.summary, "还没有曲目")
        XCTAssertFalse(progress.isComplete)
        XCTAssertFalse(progress.needsDownload)
        XCTAssertEqual(progress.fraction, 0)
    }

    func testCompleteProgressSummaryAndFlags() {
        let progress = MusicAlbumProgress([track("a", .downloaded), track("b", .downloaded)])
        XCTAssertEqual(progress.total, 2)
        XCTAssertEqual(progress.downloaded, 2)
        XCTAssertEqual(progress.failed, 0)
        XCTAssertEqual(progress.summary, "已添加 2/2 首")
        XCTAssertTrue(progress.isComplete)
        XCTAssertFalse(progress.needsDownload)
        XCTAssertEqual(progress.fraction, 1)
    }

    func testMixedProgressCountsFailuresSeparately() {
        let progress = MusicAlbumProgress([track("a", .downloaded), track("b", .failed), track("c", .pending)])
        XCTAssertEqual(progress.total, 3)
        XCTAssertEqual(progress.downloaded, 1)
        XCTAssertEqual(progress.failed, 1)
        XCTAssertEqual(progress.summary, "已添加 1/3 首，1 首失败")
        XCTAssertFalse(progress.isComplete)
        XCTAssertTrue(progress.needsDownload)
        XCTAssertEqual(progress.fraction, 1.0 / 3.0, accuracy: 0.0001)
    }

    // MARK: MusicAlbumRecord.catalogItem（资料库专辑页「继续下载」的入参重建）

    func testRecordCatalogItemRebuildKeepsIdentityForResume() {
        let artwork = URL(string: "https://example.invalid/cover.jpg")!
        let record = MusicAlbumRecord(id: "tx:album:100", site: .tx, key: "100",
                                      title: "Night", artist: "Singer", artwork: artwork, coverFile: nil,
                                      tracks: [track("t1", .downloaded)])
        let item = record.catalogItem
        // 续传靠同一 id 对齐既有记录（id 恒等于记录 id）。
        XCTAssertEqual(item.id, record.id)
        XCTAssertEqual(item.kind, .album)
        XCTAssertEqual(item.site, .tx)
        XCTAssertEqual(item.key, "100")
        XCTAssertEqual(item.title, "Night")
        XCTAssertEqual(item.subtitle, "Singer")
        XCTAssertEqual(item.artwork, artwork)
    }

    func testRecordWithoutArtworkRebuildsWithoutArtwork() {
        let record = MusicAlbumRecord(id: "kw:album:1", site: .kw, key: "1",
                                      title: "T", artist: "", artwork: nil, coverFile: nil, tracks: [])
        XCTAssertNil(record.catalogItem.artwork)
        XCTAssertEqual(record.catalogItem.id, record.id)
    }
}
