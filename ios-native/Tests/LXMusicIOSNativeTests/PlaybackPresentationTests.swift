import XCTest
@testable import LXMusicIOSNative

final class PlaybackPresentationTests: XCTestCase {
    func testAccessibilitySummaryIncludesTrackAndState() {
        let snapshot = PlaybackSnapshot(
            track: TrackPresentation(title: "Snowfall", artist: "LX Music", album: "Winter"),
            state: .playing,
            position: 30,
            duration: 120
        )

        XCTAssertEqual(snapshot.accessibilitySummary, "Snowfall，LX Music，专辑：Winter，播放中")
        XCTAssertEqual(
            snapshot.accessibilitySummary(language: .simplifiedChinese),
            "Snowfall，LX Music，专辑：Winter，播放中")
        XCTAssertEqual(
            snapshot.accessibilitySummary(language: .traditionalChinese),
            "Snowfall，LX Music，專輯：Winter，播放中")
        XCTAssertEqual(
            snapshot.accessibilitySummary(language: .english),
            "Snowfall, LX Music, Album: Winter, Playing")
        XCTAssertEqual(snapshot.progressValue, 0.25, accuracy: 0.001)
    }

    func testSnapshotClampsSeekAndVolumeInputs() {
        let snapshot = PlaybackSnapshot(position: -4, duration: -1, volume: 2, rate: 8)

        XCTAssertEqual(snapshot.position, 0)
        XCTAssertEqual(snapshot.duration, 0)
        XCTAssertEqual(snapshot.volume, 1)
        XCTAssertEqual(snapshot.rate, 3)
    }

    // MARK: 倍速落写决策（T2 回归：setRate 必达引擎且任何播放状态生效）

    /// AVPlayer.TimeControlStatus 原始值（NS_ENUM 固定序）：paused=0, waitingToPlayAtSpecifiedRate=1, playing=2。
    func testRateWritesToPlayerWhilePlaying() {
        XCTAssertTrue(PlaybackRatePolicy.writesToPlayer(avTimeControlStatusRaw: 2))
    }

    func testRateWritesToPlayerWhileBuffering() {
        // 回归锚点：缓冲（等待播放）态写 rate 被 AVPlayer 尊重，等待结束即按新倍速播；
        // 旧实现仅 .playing 落写，缓冲窗口内的选档被静默丢弃且无人补设。
        XCTAssertTrue(PlaybackRatePolicy.writesToPlayer(avTimeControlStatusRaw: 1))
    }

    func testRateStoresOnlyWhilePaused() {
        // 暂停态写非零 rate 会隐式恢复播放（违背暂停语义）：只存值，待 play/resume 补设。
        XCTAssertFalse(PlaybackRatePolicy.writesToPlayer(avTimeControlStatusRaw: 0))
    }

    func testRateClampMatchesEngineContract() {
        XCTAssertEqual(PlaybackRatePolicy.clamped(1.5), 1.5)
        XCTAssertEqual(PlaybackRatePolicy.clamped(0.25), 0.5)
        XCTAssertEqual(PlaybackRatePolicy.clamped(5), 3.0)
        // 非有限输入回退 1.0（与 MusicPreferences.normalizedPlaybackRate 同语义）。
        XCTAssertEqual(PlaybackRatePolicy.clamped(.nan), 1.0)
        XCTAssertEqual(PlaybackRatePolicy.clamped(.infinity), 1.0)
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
