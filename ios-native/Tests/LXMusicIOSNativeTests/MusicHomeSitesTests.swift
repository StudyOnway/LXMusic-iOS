import Foundation
import XCTest
@testable import LXMusicIOSNative

// T3 站点层收口（FR-002／FR-005／AC-003／AC-007）：一次只加载显示中的站点，未显示过的
// 站点不发请求；已显示过的站点切走再切回不再加载；排行与歌单的站点选择互不影响。
// 计数闭包模拟视图消费规则的路径——select 首次返回 true 时该站点容器首次挂载、加载一次，
// 之后再次进入显示不触发（与 MusicHomeContainersTests 同构）。
final class MusicHomeSitesTests: XCTestCase {
    private var sites = MusicHomeSites()
    private var loads: [String: Int] = [:]

    override func setUp() {
        sites = MusicHomeSites()
        loads = [:]
    }

    private func key(_ tab: MusicHomeTab, _ site: MusicSite) -> String {
        "\(tab.rawValue):\(site.rawValue)"
    }

    private func loadCount(_ tab: MusicHomeTab, _ site: MusicSite) -> Int {
        loads[key(tab, site), default: 0]
    }

    /// 与 MusicHomeScreen 一致的消费路径：进入标签恢复上次站点与点标题切站都走 select，
    /// 首次返回 true 时站点容器挂载、加载一次；切回已显示过的站点返回 false、不触发。
    private func appear(_ site: MusicSite, for tab: MusicHomeTab) {
        if sites.select(site, for: tab) {
            loads[key(tab, site), default: 0] += 1
        }
    }

    /// 冷启动（无记录回落酷我）：只有所选酷我加载一次，其余站点与未进入的歌单计数全为零。
    func testAC003ColdStartLoadsOnlySelectedSite() {
        appear(.kw, for: .board)
        XCTAssertEqual(sites.selectedSite(for: .board), .kw)
        XCTAssertEqual(loadCount(.board, .kw), 1)
        for site in MusicSite.allCases where site != .kw {
            XCTAssertEqual(loadCount(.board, site), 0, "\(site.rawValue) 未显示过不应加载")
            XCTAssertEqual(loadCount(.playlist, site), 0)
        }
    }

    /// 上次停留在咪咕的排行冷启动：只恢复并加载咪咕一次，默认酷我与其余站点计数为零。
    func testAC003ColdStartRestoresPersistedSiteAsOnlyLoad() {
        appear(.mg, for: .board)
        XCTAssertEqual(sites.selectedSite(for: .board), .mg)
        XCTAssertEqual(loadCount(.board, .mg), 1)
        XCTAssertEqual(loadCount(.board, .kw), 0)
    }

    /// 排行内酷我→网易→酷我：每次切站只新增目标站的一次加载，切回已显示过的站不新增。
    func testAC003SwitchingSiteAddsOnlyNewSiteLoadAndBackAddsNone() {
        appear(.kw, for: .board)
        appear(.wy, for: .board)
        XCTAssertEqual(sites.selectedSite(for: .board), .wy)
        XCTAssertEqual(loadCount(.board, .kw), 1)
        XCTAssertEqual(loadCount(.board, .wy), 1)
        appear(.kw, for: .board)
        XCTAssertEqual(sites.selectedSite(for: .board), .kw)
        XCTAssertEqual(loadCount(.board, .kw), 1)
        XCTAssertEqual(loadCount(.board, .wy), 1)
        XCTAssertEqual(loadCount(.board, .tx), 0)
    }

    /// 排行与歌单各自选站互不影响（AC-007）：排行停咪咕、歌单停网易，各自只加载各自的站；
    /// 歌单内再切站不牵动排行的选中与计数。
    func testAC007BoardAndPlaylistSiteSelectionsStayIndependent() {
        appear(.kw, for: .board)
        appear(.kw, for: .playlist)
        appear(.mg, for: .board)
        appear(.wy, for: .playlist)
        XCTAssertEqual(sites.selectedSite(for: .board), .mg)
        XCTAssertEqual(sites.selectedSite(for: .playlist), .wy)
        XCTAssertEqual(loadCount(.board, .mg), 1)
        XCTAssertEqual(loadCount(.playlist, .wy), 1)
        XCTAssertEqual(loadCount(.playlist, .mg), 0)
        XCTAssertEqual(loadCount(.board, .wy), 0)
        appear(.kg, for: .playlist)
        XCTAssertEqual(sites.selectedSite(for: .board), .mg)
        XCTAssertEqual(loadCount(.playlist, .kg), 1)
        XCTAssertEqual(loadCount(.board, .kg), 0)
        XCTAssertEqual(loadCount(.board, .mg), 1)
    }

    /// 未进入过的标签选中站点为酷我且无任何站点被标记显示（与 MusicHomeSelection 首次回落一致）。
    func testFreshTabDefaultsToKuwoWithoutAnyShownSite() {
        XCTAssertEqual(sites.selectedSite(for: .board), .kw)
        XCTAssertEqual(sites.selectedSite(for: .playlist), .kw)
        for site in MusicSite.allCases {
            XCTAssertFalse(sites.hasShown(site, for: .board))
            XCTAssertFalse(sites.hasShown(site, for: .playlist))
        }
    }
}
