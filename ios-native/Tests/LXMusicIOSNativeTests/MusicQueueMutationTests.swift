import XCTest
@testable import LXMusicIOSNative

/// 待播队列编辑纯逻辑（T4）：移除/重排/清空永远保留活跃曲目（当前/载入中），
/// 保证当前播放不中断、推进语义（MusicPlayMode.nextIndex）在编辑后仍然成立。
final class MusicQueueMutationTests: XCTestCase {
    private func item(_ key: String) -> CatalogItem {
        CatalogItem(site: .wy, kind: .song, key: key, title: key)
    }

    private func queue(_ count: Int) -> [CatalogItem] {
        (0..<count).map { item("s\($0)") }
    }

    // MARK: 移除

    func testRemovingBeforeActiveKeepsActiveAndShiftsUpcoming() {
        let list = queue(4) // [s0, s1, s2, s3]，活跃 = s2
        let updated = MusicQueueMutation.removing(list, at: 0, activeID: list[2].id)
        XCTAssertEqual(updated, [item("s1"), item("s2"), item("s3")])
        XCTAssertEqual(updated?.firstIndex(where: { $0.id == list[2].id }), 1)
    }

    func testRemovingAfterActiveKeepsActivePosition() {
        let list = queue(4) // 活跃 = s1
        let updated = MusicQueueMutation.removing(list, at: 3, activeID: list[1].id)
        XCTAssertEqual(updated, [item("s0"), item("s1"), item("s2")])
        XCTAssertEqual(updated?.firstIndex(where: { $0.id == list[1].id }), 1)
    }

    func testRemovingActiveIsRefused() {
        let list = queue(3)
        XCTAssertNil(MusicQueueMutation.removing(list, at: 1, activeID: list[1].id))
    }

    func testRemovingOutOfBoundsIsRefused() {
        let list = queue(3)
        XCTAssertNil(MusicQueueMutation.removing(list, at: 3, activeID: nil))
        XCTAssertNil(MusicQueueMutation.removing(list, at: -1, activeID: nil))
    }

    func testRemovingWithoutActiveJustRemoves() {
        let list = queue(3)
        XCTAssertEqual(MusicQueueMutation.removing(list, at: 1, activeID: nil), [item("s0"), item("s2")])
    }

    // MARK: 重排（SwiftUI onMove 语义）

    func testReorderingWithinUpcomingPreservesActive() {
        let list = queue(4) // 活跃 = s0，行区 = [s1, s2, s3]
        // 行区坐标「s1 拖到末尾」（行 to=3）映射整表坐标 1 → 4（移除前坐标语义）。
        let updated = MusicQueueMutation.reordered(list, from: IndexSet(integer: 1), to: 4, activeID: list[0].id)
        XCTAssertEqual(updated, [item("s0"), item("s2"), item("s3"), item("s1")])
        XCTAssertEqual(updated?.first, list[0])
    }

    func testReorderingAcrossActivePositionKeepsActivePlaying() {
        let list = queue(4) // 活跃 = s1；把 s0（播放位之前）拖到末尾（整表 0 → 4），跨过播放位
        let updated = MusicQueueMutation.reordered(list, from: IndexSet(integer: 0), to: 4, activeID: list[1].id)
        XCTAssertEqual(updated, [item("s1"), item("s2"), item("s3"), item("s0")])
        // 活跃曲目仍在队列中且可定位（播放按 item 身份连续，不依赖固定下标）。
        XCTAssertEqual(updated?.firstIndex(where: { $0.id == list[1].id }), 0)
    }

    func testReorderingActiveItselfIsAllowedAndHarmless() {
        let list = queue(3) // 活跃 = s1 自身被拖到末尾（整表 1 → 3）
        let updated = MusicQueueMutation.reordered(list, from: IndexSet(integer: 1), to: 3, activeID: list[1].id)
        XCTAssertEqual(updated, [item("s0"), item("s2"), item("s1")])
        XCTAssertEqual(updated?.firstIndex(where: { $0.id == list[1].id }), 2)
    }

    func testReorderingInvalidIndicesIsRefused() {
        let list = queue(3)
        XCTAssertNil(MusicQueueMutation.reordered(list, from: IndexSet(integer: 3), to: 0, activeID: nil))
        XCTAssertNil(MusicQueueMutation.reordered(list, from: IndexSet(integer: 0), to: 4, activeID: nil))
        XCTAssertNil(MusicQueueMutation.reordered(list, from: IndexSet(), to: 0, activeID: nil))
    }

    // MARK: 清空

    func testClearingKeepsOnlyActive() {
        let list = queue(4) // 活跃 = s2（含播放位之前的历史）
        XCTAssertEqual(MusicQueueMutation.cleared(list, activeID: list[2].id), [item("s2")])
    }

    func testClearingWithoutActiveEmptiesQueue() {
        XCTAssertEqual(MusicQueueMutation.cleared(queue(2), activeID: nil), [])
    }

    func testClearingWithMissingActiveEmptiesQueue() {
        XCTAssertEqual(MusicQueueMutation.cleared(queue(2), activeID: "missing"), [])
    }

    // MARK: 编辑后的跨模式推进（nextIndex 兼容）

    func testAdvancementAfterRemovingBeforeActiveAcrossModes() {
        var list = queue(4) // 活跃 = s2
        list = MusicQueueMutation.removing(list, at: 0, activeID: item("s2").id)! // [s1, s2, s3]
        let index = list.firstIndex(where: { $0.id == item("s2").id })!
        // 顺序：s2 之后还有 s3，播完（列表尾）即停。
        XCTAssertEqual(MusicPlayMode.list.nextIndex(from: index, count: list.count), 2)
        XCTAssertNil(MusicPlayMode.list.nextIndex(from: 2, count: list.count, finished: true))
        // 列表循环：s3 播完回绕到 s1（移除后的队首）。
        XCTAssertEqual(MusicPlayMode.listLoop.nextIndex(from: 2, count: list.count, finished: true), 0)
        // 单曲循环：播完停留当前。
        XCTAssertEqual(MusicPlayMode.singleLoop.nextIndex(from: index, count: list.count, finished: true), index)
        // 播完停止：播完即停。
        XCTAssertNil(MusicPlayMode.none.nextIndex(from: index, count: list.count, finished: true))
        // 随机：落点必为合法且异于当前的下标。
        for _ in 0..<20 {
            let next = MusicPlayMode.random.nextIndex(from: index, count: list.count)!
            XCTAssertTrue(next != index && list.indices.contains(next))
        }
    }

    func testAdvancementAfterReorderAcrossActivePosition() {
        var list = queue(4) // 活跃 = s1
        list = MusicQueueMutation.reordered(list, from: IndexSet(integer: 0), to: 4, activeID: list[1].id)!
        let index = list.firstIndex(where: { $0.id == item("s1").id })!
        XCTAssertEqual(index, 0)
        XCTAssertEqual(MusicPlayMode.list.nextIndex(from: index, count: list.count), 1)
        // 列表循环在队尾 s0 播完后回绕到队首 s1（新下标 2 → 3 → 回绕 0）。
        XCTAssertEqual(MusicPlayMode.listLoop.nextIndex(from: 2, count: list.count), 3)
        XCTAssertEqual(MusicPlayMode.listLoop.nextIndex(from: 3, count: list.count, finished: true), 0)
    }

    func testAdvancementAfterClearingAcrossModes() {
        let cleared = MusicQueueMutation.cleared(queue(4), activeID: item("s1").id) // [s1]
        // 剩单曲：单曲循环原地续播；列表循环回绕自身；顺序/随机（非播完）/播完停止无下一首。
        XCTAssertEqual(MusicPlayMode.singleLoop.nextIndex(from: 0, count: 1, finished: true), 0)
        XCTAssertEqual(MusicPlayMode.listLoop.nextIndex(from: 0, count: 1, finished: true), 0)
        XCTAssertNil(MusicPlayMode.list.nextIndex(from: 0, count: 1, finished: true))
        XCTAssertNil(MusicPlayMode.none.nextIndex(from: 0, count: 1, finished: true))
        XCTAssertNil(MusicPlayMode.random.nextIndex(from: 0, count: cleared.count, direction: 1))
        XCTAssertEqual(MusicPlayMode.random.nextIndex(from: 0, count: cleared.count, finished: true), 0)
    }

    // MARK: 模式药丸映射（T4）

    func testRepeatPillCycleAmongNonRandomModes() {
        XCTAssertEqual(MusicPlayMode.list.repeatCycleNext(), .listLoop)
        XCTAssertEqual(MusicPlayMode.listLoop.repeatCycleNext(), .singleLoop)
        XCTAssertEqual(MusicPlayMode.singleLoop.repeatCycleNext(), .list)
    }

    func testRepeatPillFromRandomAndStopAfterEntersListLoop() {
        XCTAssertEqual(MusicPlayMode.random.repeatCycleNext(), .listLoop)
        XCTAssertEqual(MusicPlayMode.none.repeatCycleNext(), .listLoop)
    }

    func testShuffleOffRestoresRememberedNonRandomMode() {
        XCTAssertEqual(MusicPlayMode.restoredNonRandom(from: nil), .list)
        XCTAssertEqual(MusicPlayMode.restoredNonRandom(from: ""), .list)
        XCTAssertEqual(MusicPlayMode.restoredNonRandom(from: "listLoop"), .listLoop)
        XCTAssertEqual(MusicPlayMode.restoredNonRandom(from: "singleLoop"), .singleLoop)
        XCTAssertEqual(MusicPlayMode.restoredNonRandom(from: "none"), .none)
        // 记忆损坏为 random 时不回环随机，回退顺序播放。
        XCTAssertEqual(MusicPlayMode.restoredNonRandom(from: "random"), .list)
        XCTAssertEqual(MusicPlayMode.restoredNonRandom(from: "bogus"), .list)
    }
}
