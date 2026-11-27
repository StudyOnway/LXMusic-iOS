import XCTest
@testable import LXMusicIOSNative

final class PlaybackPresentationTests: XCTestCase {
    func testNativePlaybackStatesKeepTheirAccessibilityLabels() {
        XCTAssertEqual(PlaybackState.stopped.accessibilityState, "已停止")
        XCTAssertEqual(PlaybackState.paused.accessibilityState, "已暂停")
        XCTAssertEqual(PlaybackState.playing.accessibilityState, "播放中")
        XCTAssertEqual(PlaybackState.buffering.accessibilityState, "正在缓冲")
        XCTAssertEqual(PlaybackState.failed.accessibilityState, "播放失败")
    }

    // MARK: 品质徽标状态映射（T4：解析中=目标档位、本地=真实格式、解析完成=实际档位、失败/无曲目不显示）

    func testQualityBadgeShowsTargetTierWhileResolving() {
        // T5（用户 2026-11-21 指令）：目标档位经中文名呈现（内部值不变）。
        XCTAssertEqual(PlaybackQualityBadge.label(isResolving: true, targetQuality: "320k", localFormat: nil, resolvedQuality: nil), "极高")
    }

    func testQualityBadgeShowsLocalFormatWithPrecedence() {
        // 本地/下载文件不走解析：格式优先于解析中目标档位与在线实际档位。
        XCTAssertEqual(PlaybackQualityBadge.label(isResolving: true, targetQuality: "flac", localFormat: "mp3", resolvedQuality: nil), "mp3")
        XCTAssertEqual(PlaybackQualityBadge.label(isResolving: false, targetQuality: "flac", localFormat: "flac", resolvedQuality: "320k"), "flac")
    }

    func testQualityBadgeShowsResolvedTypeAfterResolution() {
        // T5（用户 2026-11-21 指令）：在线实际交付档经中文名呈现（内部值不变）。
        XCTAssertEqual(PlaybackQualityBadge.label(isResolving: false, targetQuality: "flac", localFormat: nil, resolvedQuality: "320k"), "极高")
    }

    func testQualityBadgeHiddenOnFailureOrNoTrack() {
        // 载入失败（无本地文件且 resolvedQuality 为 nil）与无曲目输入均不显示。
        XCTAssertNil(PlaybackQualityBadge.label(isResolving: false, targetQuality: "320k", localFormat: nil, resolvedQuality: nil))
        XCTAssertNil(PlaybackQualityBadge.label(isResolving: true, targetQuality: nil, localFormat: nil, resolvedQuality: nil))
    }

    // MARK: 扩档徽标中文名（T5：FR-020/AC-020——交付/目标档经用户可读档名呈现，VoiceOver 同名朗读）

    func testQualityBadgeShowsChineseNamesForExtendedAndOfficialTiers() {
        // 在线实际交付档：新四档中文名 + AC-020 明样（master→母带、flac→无损）。
        XCTAssertEqual(PlaybackQualityBadge.label(isResolving: false, targetQuality: nil, localFormat: nil, resolvedQuality: "master"), "母带")
        XCTAssertEqual(PlaybackQualityBadge.label(isResolving: false, targetQuality: nil, localFormat: nil, resolvedQuality: "atmos_plus"), "全景声+")
        XCTAssertEqual(PlaybackQualityBadge.label(isResolving: false, targetQuality: nil, localFormat: nil, resolvedQuality: "atmos"), "全景声")
        XCTAssertEqual(PlaybackQualityBadge.label(isResolving: false, targetQuality: nil, localFormat: nil, resolvedQuality: "hires"), "Hi-Res")
        XCTAssertEqual(PlaybackQualityBadge.label(isResolving: false, targetQuality: nil, localFormat: nil, resolvedQuality: "flac"), "无损")
        XCTAssertEqual(PlaybackQualityBadge.label(isResolving: false, targetQuality: nil, localFormat: nil, resolvedQuality: "flac24bit"), "高解析度无损")
        XCTAssertEqual(PlaybackQualityBadge.label(isResolving: false, targetQuality: nil, localFormat: nil, resolvedQuality: "320k"), "极高")
        XCTAssertEqual(PlaybackQualityBadge.label(isResolving: false, targetQuality: nil, localFormat: nil, resolvedQuality: "128k"), "标准")
        // 解析中目标档位（播放音质设置）同样走中文名。
        XCTAssertEqual(PlaybackQualityBadge.label(isResolving: true, targetQuality: "master", localFormat: nil, resolvedQuality: nil), "母带")
        XCTAssertEqual(PlaybackQualityBadge.label(isResolving: true, targetQuality: "320k", localFormat: nil, resolvedQuality: nil), "极高")
        // 本地/下载文件仍显示嗅探格式后缀（格式名不是音质档名，不参与档名映射）。
        XCTAssertEqual(PlaybackQualityBadge.label(isResolving: false, targetQuality: "master", localFormat: "flac", resolvedQuality: "320k"), "flac")
        XCTAssertEqual(PlaybackQualityBadge.label(isResolving: true, targetQuality: "hires", localFormat: "mp3", resolvedQuality: nil), "mp3")
    }
}
