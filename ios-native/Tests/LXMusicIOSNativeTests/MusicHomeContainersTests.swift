import Foundation
import XCTest
@testable import LXMusicIOSNative

// T2 首页容器加载规则（FR-001／AC-002）：仅显示中的容器发起首次加载；已显示过的容器
// 切走再切回不再加载。计数闭包模拟视图消费规则的路径——容器首次进入显示时挂载内容并
// 触发一次加载，之后再次进入显示不触发。
final class MusicHomeContainersTests: XCTestCase {
    private var containers = MusicHomeContainers()
    private var loads: [MusicHomeTab: Int] = [:]

    override func setUp() {
        containers = MusicHomeContainers()
        loads = [.board: 0, .playlist: 0]
    }

    /// 与 MusicHomeScreen 一致的消费路径：markShown 首次返回 true 时容器内容挂载、加载一次。
    private func appear(_ tab: MusicHomeTab) {
        if containers.markShown(tab) {
            loads[tab, default: 0] += 1
        }
    }

    /// 初始停在排行：显示中的排行加载一次；从未显示的歌单加载计数为零。
    func testAC002UntouchedContainerStaysAtZeroLoads() {
        appear(.board)
        XCTAssertEqual(loads[.board], 1)
        XCTAssertEqual(loads[.playlist], 0)
    }

    /// 上次停留在歌单（持久化 music.homeTab）：歌单加载一次，排行计数保持零。
    func testAC002LaunchingOnPlaylistLeavesBoardAtZeroLoads() {
        appear(.playlist)
        XCTAssertEqual(loads[.playlist], 1)
        XCTAssertEqual(loads[.board], 0)
    }

    /// 排行↔歌单来回切换：各自首次显示时加载一次，此后切走再切回计数不增加。
    func testAC002SwitchingBackDoesNotIncreaseLoadCounts() {
        appear(.board)
        appear(.playlist)
        XCTAssertEqual(loads[.board], 1)
        XCTAssertEqual(loads[.playlist], 1)
        appear(.board)
        appear(.playlist)
        XCTAssertEqual(loads[.board], 1)
        XCTAssertEqual(loads[.playlist], 1)
    }
}
