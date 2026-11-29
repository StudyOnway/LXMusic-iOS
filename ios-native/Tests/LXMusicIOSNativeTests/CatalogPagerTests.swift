import XCTest
@testable import LXMusicIOSNative

@MainActor final class CatalogPagerTests: XCTestCase {
    private func song(_ id: String) -> CatalogItem { .init(site: .kw, kind: .song, key: id, title: id) }

    func testNextPageKeepsOrderDeduplicatesAndRetriesFailedPage() async {
        let pager = CatalogPager()
        pager.reset(for: "one")
        await pager.loadNext { page in
            XCTAssertEqual(page, 1)
            return CatalogPage(items: [self.song("b"), self.song("a")], total: 3, hasMore: true)
        }
        await pager.loadNext { page in
            XCTAssertEqual(page, 2)
            throw NativeCatalogError.offline
        }
        XCTAssertEqual(pager.items.map(\.key), ["b", "a"])
        XCTAssertEqual(pager.nextPage, 2)
        XCTAssertNotNil(pager.failure)
        await pager.loadNext { page in
            XCTAssertEqual(page, 2)
            return CatalogPage(items: [self.song("a"), self.song("c")], total: 3, hasMore: false)
        }
        XCTAssertEqual(pager.items.map(\.key), ["b", "a", "c"])
        XCTAssertFalse(pager.hasMore)
        XCTAssertNil(pager.failure)
        await pager.loadNext { _ in XCTFail("No page after exhaustion"); throw NativeCatalogError.unavailable }
    }

    func testSwitchingQueryRejectsLatePageAndResetsPagination() async {
        let pager = CatalogPager()
        pager.reset(for: "old")
        await pager.loadNext { _ in
            pager.reset(for: "new")
            return CatalogPage(items: [self.song("old")], total: 1, hasMore: false)
        }
        XCTAssertTrue(pager.items.isEmpty)
        XCTAssertEqual(pager.nextPage, 1)
        XCTAssertTrue(pager.hasMore)
        XCTAssertFalse(pager.busy)
    }

    func testRepeatedServerPageDoesNotAppendOrAdvance() async {
        let pager = CatalogPager()
        let page = CatalogPage(items: [song("a")], total: 100, hasMore: true)
        await pager.loadNext { _ in page }
        await pager.loadNext { _ in page }
        XCTAssertEqual(pager.items.count, 1)
        XCTAssertEqual(pager.nextPage, 2)
        XCTAssertNotNil(pager.failure)
    }

    func testResetAllowsPreviouslySeenIDsAndDeduplicatesWithinNewPage() async {
        let pager = CatalogPager()
        let item = song("same")
        await pager.loadNext { _ in CatalogPage(items: [item], total: 1, hasMore: false) }
        pager.reset(for: "new query")
        await pager.loadNext { _ in CatalogPage(items: [item, item], total: 1, hasMore: false) }
        XCTAssertEqual(pager.items, [item])
        XCTAssertNil(pager.failure)
    }

    func testUnavailableTrackDetailsDoNotHideLaterPages() async {
        let pager = CatalogPager()
        await pager.loadNext { _ in CatalogPage(items: [], total: 31, hasMore: true) }
        XCTAssertTrue(pager.hasMore)
        await pager.loadNext { page in
            XCTAssertEqual(page, 2)
            return CatalogPage(items: [self.song("last")], total: 31, hasMore: false)
        }
        XCTAssertEqual(pager.items.map(\.key), ["last"])
    }

    /// 滚动到底自动翻页的触发语义：busy 进行中的重复触发（快速滚动反复命中哨兵）必须被忽略，
    /// 不产生第二次请求；busy 结束后原位仍可继续加载下一页。
    func testDuplicateTriggerWhileBusyIsIgnored() async {
        let pager = CatalogPager()
        pager.reset(for: "one")
        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        let firstPage = CatalogPage(items: [song("a")], total: 9, hasMore: true)
        let duplicatePage = CatalogPage(items: [song("b")], total: 9, hasMore: true)
        async let first: Void = pager.loadNext { _ in
            enteredContinuation.yield()
            for await _ in release { break }
            return firstPage
        }
        for await _ in entered { break }
        // 第一个请求仍挂起（busy）时的重复触发：不应发起第二次请求。
        await pager.loadNext { _ in duplicatePage }
        releaseContinuation.yield()
        await first
        XCTAssertEqual(pager.items.map(\.key), ["a"])
        XCTAssertEqual(pager.nextPage, 2)
        XCTAssertTrue(pager.hasMore)
        XCTAssertFalse(pager.busy)
        XCTAssertNil(pager.failure)
        // 被忽略的触发不消耗页码：原位仍可继续加载下一页。
        await pager.loadNext { _ in
            CatalogPage(items: [self.song("c")], total: 9, hasMore: false)
        }
        XCTAssertEqual(pager.items.map(\.key), ["a", "c"])
        XCTAssertFalse(pager.hasMore)
    }

    func testRefreshReplacesFirstPageAndKeepsOldItemsWhenRefreshFails() async {
        let pager = CatalogPager()
        await pager.loadNext { _ in CatalogPage(items: [self.song("old")], total: 2, hasMore: true) }
        await pager.refresh { _ in CatalogPage(items: [self.song("new")], total: 1, hasMore: false) }
        XCTAssertEqual(pager.items.map(\.key), ["new"])
        XCTAssertEqual(pager.nextPage, 2)
        XCTAssertFalse(pager.hasMore)

        await pager.refresh { _ in throw NativeCatalogError.offline }
        XCTAssertEqual(pager.items.map(\.key), ["new"])
        XCTAssertEqual(pager.failure as? String, NativeCatalogError.offline.localizedDescription)
    }
}
