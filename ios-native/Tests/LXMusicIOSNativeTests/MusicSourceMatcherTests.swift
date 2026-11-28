import XCTest
@testable import LXMusicIOSNative

// 自动换源匹配器为纯函数（版本括注剥离 + 类别/时长守卫 + 歌手拆分重叠优先），Linux 可跑。
final class MusicSourceMatcherTests: XCTestCase {
    private func song(_ title: String, _ subtitle: String, site: MusicSite = .kg, duration: Int? = nil) -> CatalogItem {
        var item = CatalogItem(site: site, kind: .song, key: "k-\(title)-\(subtitle)-\(site.rawValue)", title: title, subtitle: subtitle)
        if let duration { item.fields["duration"] = String(duration) }
        return item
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

    // MARK: - AC-001 版本括注剥离

    func testStripsFeatAnnotationSoStudioVersionMatchesAcrossSites() {
        let item = song("雨下整夜 (feat. 周杰伦)", "周杰伦", site: .am)
        let candidate = song("雨下整夜", "周杰伦")
        XCTAssertEqual(MusicSourceMatcher.match([candidate], for: item)?.id, candidate.id)
    }

    func testStripsFullWidthBracketsAndCaseFoldedMarkers() {
        let item = song("晴天（FEAT. 費玉清）", "周杰伦", site: .am)
        let candidate = song("晴天", "周杰伦")
        XCTAssertEqual(MusicSourceMatcher.match([candidate], for: item)?.id, candidate.id)
    }

    func testExplicitIsStrippedWithoutCategorySemantics() {
        let item = song("歌 (Explicit)", "歌手", site: .am)
        let candidate = song("歌", "歌手")
        XCTAssertEqual(MusicSourceMatcher.match([candidate], for: item)?.id, candidate.id)
    }

    func testDeluxeAndInstrumentalAnnotationsAreStripped() {
        let deluxeItem = song("歌 (Deluxe)", "歌手", site: .am)
        let studio = song("歌", "歌手")
        XCTAssertEqual(MusicSourceMatcher.match([studio], for: deluxeItem)?.id, studio.id)
        let instrumentalItem = song("歌（伴奏）", "歌手", site: .am)
        XCTAssertEqual(MusicSourceMatcher.match([studio], for: instrumentalItem)?.id, studio.id)
    }

    func testNonVersionBracketsAreStillPartOfTheTitle() {
        let item = song("歌", "歌手", site: .am)
        XCTAssertNil(MusicSourceMatcher.match([song("歌 (2011)", "歌手")], for: item))
    }

    // MARK: - AC-002 版本类别守卫

    func testStudioVersionDoesNotMatchLiveOrRemixVersions() {
        let item = song("晴天", "周杰伦", site: .am)
        XCTAssertNil(MusicSourceMatcher.match([song("晴天 (Live)", "周杰伦")], for: item))
        XCTAssertNil(MusicSourceMatcher.match([song("晴天 (Remix)", "周杰伦")], for: item))
    }

    func testLiveVersionsMatchEachOtherAcrossWording() {
        let item = song("晴天 (Live)", "周杰伦", site: .am)
        let candidate = song("晴天 (现场版)", "周杰伦")
        XCTAssertEqual(MusicSourceMatcher.match([candidate], for: item)?.id, candidate.id)
    }

    func testRemixVersionsMatchEachOtherButNotStudio() {
        let item = song("晴天 (Remix)", "周杰伦", site: .am)
        let candidate = song("晴天 (混音版)", "周杰伦")
        XCTAssertEqual(MusicSourceMatcher.match([candidate], for: item)?.id, candidate.id)
        let studio = song("晴天", "周杰伦")
        XCTAssertNil(MusicSourceMatcher.match([studio], for: item))
    }

    // MARK: - AC-003 时长守卫

    func testDurationGapBeyondToleranceBlocksMatch() {
        let item = song("晴天", "周杰伦", duration: 240)
        XCTAssertNil(MusicSourceMatcher.match([song("晴天", "周杰伦", duration: 300)], for: item))
    }

    func testDurationWithinThreeSecondsMatches() {
        let item = song("晴天", "周杰伦", duration: 240)
        let candidate = song("晴天", "周杰伦", duration: 243)
        XCTAssertEqual(MusicSourceMatcher.match([candidate], for: item)?.id, candidate.id)
    }

    func testMissingDurationOnEitherSideSkipsGuard() {
        let item = song("晴天", "周杰伦", duration: 240)
        let noDuration = song("晴天", "周杰伦")
        XCTAssertEqual(MusicSourceMatcher.match([noDuration], for: item)?.id, noDuration.id)
        let plainItem = song("歌", "歌手")
        let longCandidate = song("歌", "歌手", duration: 999)
        XCTAssertEqual(MusicSourceMatcher.match([longCandidate], for: plainItem)?.id, longCandidate.id)
    }

    func testClockFormattedDurationIsParsedIntoSeconds() {
        let item = song("晴天", "周杰伦", duration: 240)
        var near = song("晴天", "周杰伦")
        near.fields["interval"] = "04:03"
        XCTAssertEqual(MusicSourceMatcher.match([near], for: item)?.id, near.id)
        var far = song("晴天", "周杰伦")
        far.fields["duration"] = "5:00"
        XCTAssertNil(MusicSourceMatcher.match([far], for: item))
    }

    // MARK: - AC-003 真实形态（鲨鱼一家缺陷 A 复现）：儿歌目录发行各站剪辑时长可差 9–22 秒
    // 实测：am cn 贝乐虎儿歌《鲨鱼一家》122s（music.apple.com/cn 专辑 1764305887 曲目 1764305897）；
    // QQ 原生搜索（musics.fcg DoSearchForQQMusicDesktop，查询词「鲨鱼一家 贝乐虎儿歌」）同名同歌手
    // 候选 100s/103s/113s、伴奏 95s、贝乐虎/喜马拉雅 97s、碰碰狐PINKFONG 86s——±3s 绝对守卫
    // 否决全部正确候选致换站穷尽。同名同歌手（歌手守卫已确认同曲）按较长一方 10% 缩放容差。

    func testSharkFamilyRealFormsMatchNearestSameArtistCandidate() {
        let item = song("鲨鱼一家", "贝乐虎儿歌", site: .am, duration: 122)
        let candidates = [
            song("鲨鱼一家 (早教儿歌)", "贝乐虎儿歌", site: .tx, duration: 100),   // 非版本括注属标题→不同名
            song("鲨鱼一家-幼儿园儿歌", "贝乐虎儿歌", site: .tx, duration: 100),   // 连字符后缀属标题→不同名
            song("Baby Shark（鲨鱼一家）", "贝乐虎儿歌", site: .tx, duration: 119), // 不同名
            song("鲨鱼一家", "贝乐虎儿歌", site: .tx, duration: 103),              // 19s > 缩放容差 12s → 否决
            song("鲨鱼一家", "贝乐虎儿歌", site: .tx, duration: 113),              // 9s ≤ 12s → 命中
            song("鲨鱼一家", "贝乐虎儿歌", site: .tx, duration: 95),               // 伴奏：27s → 否决
            song("鲨鱼一家", "贝乐虎/喜马拉雅", site: .tx, duration: 97),           // 同名他人：±3s → 否决
        ]
        XCTAssertEqual(MusicSourceMatcher.match(candidates, for: item)?.id, candidates[4].id)
    }

    func testSameArtistScaledToleranceStillVetoesLargeGap() {
        // 同歌手大差距（流行曲 240s vs 300s，60s > 30s 缩放容差）仍否决——守卫本职保留。
        let item = song("晴天", "周杰伦", duration: 240)
        XCTAssertNil(MusicSourceMatcher.match([song("晴天", "周杰伦", duration: 300)], for: item))
    }

    func testDifferentArtistKeepsStrictThreeSecondGuard() {
        // 同名他人不享缩放：±3s 原口径（歌手守卫语义为防同名他人），缩放仅限同歌手确认。
        let item = song("鲨鱼一家", "贝乐虎儿歌", site: .am, duration: 122)
        XCTAssertNil(MusicSourceMatcher.match([song("鲨鱼一家", "碰碰狐PINKFONG", site: .tx, duration: 130)], for: item))
        XCTAssertNil(MusicSourceMatcher.match([song("鲨鱼一家", "贝乐虎/喜马拉雅", site: .tx, duration: 97)], for: item))
    }

    // 儿歌宝贝真实形态（对照组）：am 148s 与 QQ 148s 精确一致，首个同歌手录音室版命中
    // （列表含同时长伴奏，按真实响应顺序取首个）。
    func testSharkFamilyErgebaoBeiFormPicksFirstSameArtistStudioCandidate() {
        let item = song("鲨鱼一家", "儿歌宝贝", site: .am, duration: 148)
        let candidates = [
            song("鲨鱼一家", "儿歌宝贝", site: .tx, duration: 148),
            song("鲨鱼一家", "贝乐虎儿歌", site: .tx, duration: 113),
            song("鲨鱼一家 (伴奏)", "儿歌宝贝", site: .tx, duration: 148),
            song("鲨鱼一家", "悠优宝贝", site: .tx, duration: 142),
            song("鲨鱼一家", "儿歌多多", site: .tx, duration: 151),
        ]
        XCTAssertEqual(MusicSourceMatcher.match(candidates, for: item)?.id, candidates[0].id)
    }

    // MARK: - AC-004 歌手分隔符拆分重叠

    func testDelimitedArtistListsOverlapAcrossSeparators() {
        let item = song("歌", "A & B", site: .am)
        let matched = song("歌", "A/B")
        let missed = song("歌", "C")
        XCTAssertEqual(MusicSourceMatcher.match([missed, matched], for: item)?.id, matched.id)
    }

    func testChineseEnumerationCommaDelimitsArtists() {
        let item = song("歌", "A、B", site: .am)
        let matched = song("歌", "A，C")
        let missed = song("歌", "D")
        XCTAssertEqual(MusicSourceMatcher.match([missed, matched], for: item)?.id, matched.id)
    }

    func testFeatWordsActAsDelimitersNotArtistTokens() {
        let item = song("歌", "feat. A", site: .am)
        let wrong = song("歌", "feat")
        let right = song("歌", "A")
        XCTAssertEqual(MusicSourceMatcher.match([wrong, right], for: item)?.id, right.id)
    }

    func testArtistWordsContainingFtAreNotFalseSplit() {
        let item = song("歌", "Daft Punk", site: .am)
        let candidate = song("歌", "Daft Punk")
        XCTAssertEqual(MusicSourceMatcher.match([candidate], for: item)?.id, candidate.id)
        let partial = song("歌", "Daft")
        XCTAssertEqual(MusicSourceMatcher.match([partial], for: item)?.id, partial.id)
    }

    // MARK: - 跨站查询词构造（AC-005）：剥版本括注＋艺人串归一化，与 match 同一口径

    func testSearchQueryStripsVersionBracketFromTitle() {
        let item = song("晴天 (Live版)", "周杰伦")
        XCTAssertEqual(MusicSourceMatcher.searchQuery(for: item), "晴天 周杰伦")
    }

    func testSearchQueryNormalizesFullWidthArtistsAndDropsFeatWords() {
        let item = song("RAIN", "ＪＡＹ feat. ＬＡＬＡ")
        XCTAssertEqual(MusicSourceMatcher.searchQuery(for: item), "rain jay lala")
    }

    func testSearchQuerySplitsDelimitedArtistListIntoSpaceSeparatedTerms() {
        let item = song("歌", "A&B、C/D")
        XCTAssertEqual(MusicSourceMatcher.searchQuery(for: item), "歌 a b c d")
    }

    func testSearchQueryKeepsPlainTitleAndArtistUnchanged() {
        let item = song("晴天", "周杰伦")
        XCTAssertEqual(MusicSourceMatcher.searchQuery(for: item), "晴天 周杰伦")
    }

    func testSearchQueryKeepsNonVersionBracketContent() {
        // 非版本括注是标题的一部分，不剥除（与 strippedTitle 口径一致）。
        let item = song("晴天 (红莓)", "周杰伦")
        XCTAssertEqual(MusicSourceMatcher.searchQuery(for: item), "晴天 (红莓) 周杰伦")
    }
}
