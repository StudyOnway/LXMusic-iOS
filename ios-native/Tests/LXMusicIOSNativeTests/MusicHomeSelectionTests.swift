import Foundation
import XCTest
@testable import LXMusicIOSNative

// T1 首页标签与站点的选择记忆（FR-004／AC-006）：排行、歌单各自记住上次停留的站点，
// 首次、缺键或记录无效时回落酷我。
final class MusicHomeSelectionTests: XCTestCase {
    private func makeDefaults() throws -> UserDefaults {
        let name = "MusicHomeSelectionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }

    /// 首次进入首页：两个标签都解析为酷我。
    func testAC006FirstLaunchResolvesBothTabsToKuwo() throws {
        let defaults = try makeDefaults()
        XCTAssertEqual(MusicHomeSelection.site(for: .board, in: defaults), .kw)
        XCTAssertEqual(MusicHomeSelection.site(for: .playlist, in: defaults), .kw)
    }

    /// 在排行记入咪咕后重新读取：排行＝咪咕且歌单不受影响；歌单记入网易后排行仍是咪咕。
    func testAC006RecordedSiteIsRestoredPerTabWithoutCrossTalk() throws {
        let defaults = try makeDefaults()
        MusicHomeSelection.setSite(.mg, for: .board, in: defaults)
        XCTAssertEqual(defaults.string(forKey: "music.homeBoardSite"), "mg")
        XCTAssertEqual(MusicHomeSelection.site(for: .board, in: defaults), .mg)
        XCTAssertEqual(MusicHomeSelection.site(for: .playlist, in: defaults), .kw)
        MusicHomeSelection.setSite(.wy, for: .playlist, in: defaults)
        XCTAssertEqual(MusicHomeSelection.site(for: .playlist, in: defaults), .wy)
        XCTAssertEqual(MusicHomeSelection.site(for: .board, in: defaults), .mg)
    }

    /// 写入未知原始值（或非字符串）后回落酷我，且只影响所在标签——歌单的有效记录照常恢复。
    func testAC006InvalidStoredRawValueFallsBackToKuwo() throws {
        let defaults = try makeDefaults()
        defaults.set("aggregate", forKey: "music.homeBoardSite")
        XCTAssertEqual(MusicHomeSelection.site(for: .board, in: defaults), .kw)
        defaults.set(["mg"], forKey: "music.homeBoardSite")
        XCTAssertEqual(MusicHomeSelection.site(for: .board, in: defaults), .kw)
        defaults.set("wy", forKey: "music.homePlaylistSite")
        XCTAssertEqual(MusicHomeSelection.site(for: .playlist, in: defaults), .wy)
        XCTAssertEqual(MusicHomeSelection.site(for: .board, in: defaults), .kw)
    }
}
