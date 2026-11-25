import XCTest
@testable import LXMusicIOSNative

// 自动换源匹配器为纯函数（标题归一化 + 歌手相含优先），Linux 可跑。
final class MusicSourceMatcherTests: XCTestCase {
    private func song(_ title: String, _ subtitle: String, site: MusicSite = .kg) -> CatalogItem {
        CatalogItem(site: site, kind: .song, key: "k-\(title)-\(site.rawValue)", title: title, subtitle: subtitle)
    }

    func testRequiresExactTitleMatchAfterTrimmingAndCollapsingWhitespace() {
        let item = song("晴天", "周杰伦", site: .kw)
        let candidates = [
            song(" 晴天 ", "周杰伦"),
            song("晴天 (Live)", "别人"),
            song("RAIN", "JAY"),
            song("晴天", "另一人"),
        ]
        XCTAssertEqual(MusicSourceMatcher.match(candidates, for: item)?.id, candidates[0].id)
        XCTAssertNil(MusicSourceMatcher.match([candidates[1], candidates[2]], for: item))
    }

    func testPrefersCandidateWhoseSubtitleOverlapsTheOriginalArtist() {
        let item = song("歌", "歌手A")
        let candidates = [song("歌", "歌手B 合唱"), song("歌", "feat. 歌手A"), song("歌", "歌手C")]
        XCTAssertEqual(MusicSourceMatcher.match(candidates, for: item)?.id, candidates[1].id)
    }

    func testFallsBackToFirstTitleMatchWhenNoSubtitleOverlaps() {
        let item = song("歌", "歌手A")
        let candidates = [song("歌", "歌手B"), song("歌", "歌手C")]
        XCTAssertEqual(MusicSourceMatcher.match(candidates, for: item)?.id, candidates[0].id)
    }

    func testLatinTitlesCompareCaseInsensitively() {
        let item = song("Rain", "Jay Chou", site: .kw)
        let candidates = [song("  rain  ", "Jay Chou feat. others")]
        XCTAssertEqual(MusicSourceMatcher.match(candidates, for: item)?.id, candidates[0].id)
    }

    func testEmptyCandidateListAndBlankSubtitlesAreHandled() {
        let item = song("歌", "")
        XCTAssertNil(MusicSourceMatcher.match([], for: item))
        let candidates = [song("歌", ""), song("歌", "  ")]
        XCTAssertEqual(MusicSourceMatcher.match(candidates, for: item)?.id, candidates[0].id)
        let withArtist = song("歌", "歌手")
        XCTAssertEqual(MusicSourceMatcher.match(candidates, for: withArtist)?.id, candidates[0].id)
    }
}
