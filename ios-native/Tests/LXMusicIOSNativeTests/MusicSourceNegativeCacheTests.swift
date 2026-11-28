import XCTest
@testable import LXMusicIOSNative

/// FR-005/BR-003（am-crosssite-play T3）：播放会话级（条目, 音源）失败负缓存——
/// 内存态、不落盘；一次播放链路内已失败组合不再重复请求；显式新播放重置。
/// 键作用域与跳过决策的纯组件单测（store 侧请求计数断言见 MusicScriptStoreTests）。
@MainActor
final class MusicSourceNegativeCacheTests: XCTestCase {
    func testRecordedFailureIsScopedToExactItemAndSourcePair() {
        let cache = MusicSourceNegativeCache()
        let source = UUID(), other = UUID()
        let item = CatalogItem(site: .kg, kind: .song, key: "a", title: "A")
        let otherItem = CatalogItem(site: .kg, kind: .song, key: "b", title: "B")
        cache.record(itemID: item.id, sourceID: source)
        XCTAssertTrue(cache.hasFailed(itemID: item.id, sourceID: source))
        XCTAssertFalse(cache.hasFailed(itemID: item.id, sourceID: other)) // 同条目异源不误伤
        XCTAssertFalse(cache.hasFailed(itemID: otherItem.id, sourceID: source)) // 异条目同源不误伤
    }

    func testResetRepresentsExplicitNewPlayback() {
        let cache = MusicSourceNegativeCache()
        let source = UUID()
        cache.record(itemID: "kg:song:a", sourceID: source)
        XCTAssertTrue(cache.hasFailed(itemID: "kg:song:a", sourceID: source))
        cache.reset()
        XCTAssertFalse(cache.hasFailed(itemID: "kg:song:a", sourceID: source))
    }
}
