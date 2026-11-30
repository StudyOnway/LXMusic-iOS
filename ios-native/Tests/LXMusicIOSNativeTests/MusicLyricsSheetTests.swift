import XCTest
@testable import LXMusicIOSNative

/// 独立歌词页（T7）可测逻辑（Linux host 编译）：行复制语义（整行文本、无时间戳 + 播报）、
/// 歌曲行「歌词」入口是否需先起播的决策、随播放自动滚动的跟随决策（VoiceOver 降级不自动滚动）。
@MainActor
final class MusicLyricsSheetTests: XCTestCase {
    // MARK: 行复制（FR-303/AC-303 复制项）

    func testCopyLineWritesWholeLineTextWithoutTimestampAndAnnounces() {
        var written: [String] = []
        var announced: [String] = []
        let copier = LyricLineCopier(write: { written.append($0) }, announce: { announced.append($0) })

        copier.copyLine(BuiltinLyrics.LyricLine(time: 61.5, text: "从前从前有个人爱你很久"))

        // 单行整行文本进剪贴板，时间戳不落文本；结果经 SystemAccessibilityAnnouncer 播报。
        XCTAssertEqual(written, ["从前从前有个人爱你很久"])
        XCTAssertEqual(announced, ["已复制歌词"])
    }

    func testCopyStaticLineCopiesTextVerbatim() {
        var written: [String] = []
        let copier = LyricLineCopier(write: { written.append($0) }, announce: { _ in })

        copier.copyLine(BuiltinLyrics.LyricLine(time: nil, text: "作词：方文山"))

        XCTAssertEqual(written, ["作词：方文山"])
    }

    func testRowKeepsItsLyricsWithoutAPlaybackURLOrAfterResolutionFails() {
        let a = CatalogItem(site: .am, kind: .song, key: "1", title: "A")
        let b = CatalogItem(site: .am, kind: .song, key: "2", title: "B")
        for (pending, playing) in [(nil, nil), (a.id, nil), (a.id, b.id), (b.id, a.id)] as [(String?, String?)] {
            let entry = LyricsEntry(item: a, pendingID: pending, playingID: playing)
            XCTAssertEqual(entry.displayedItem(playing: nil), a)
            XCTAssertEqual(entry.displayedItem(playing: b), a)
        }
        let current = LyricsEntry(item: a, pendingID: nil, playingID: a.id)
        XCTAssertEqual(current.displayedItem(playing: b), b)
    }

    // MARK: 滚动决策：用户拖动暂停跟随、VoiceOver 不自动滚动定位（焦点跟行）

    func testAutoScrollTargetFollowsCurrentLineOnlyWhenNotInVoiceOverAndStillFollowing() {
        XCTAssertEqual(LyricsScrollPolicy.autoScrollTarget(followsPlayback: true, voiceOver: false, currentIndex: 7), 7)
        XCTAssertNil(LyricsScrollPolicy.autoScrollTarget(followsPlayback: true, voiceOver: true, currentIndex: 7))
        XCTAssertNil(LyricsScrollPolicy.autoScrollTarget(followsPlayback: false, voiceOver: false, currentIndex: 7))
        XCTAssertNil(LyricsScrollPolicy.autoScrollTarget(followsPlayback: true, voiceOver: false, currentIndex: nil))
    }

    // MARK: 校准当前值与归零（FR-103/AC-103）

    func testCalibrationDisplayTextShowsSignedValueWithThreeStates() {
        // 三态参数文案：正带 +、负自带 -、零为 0.0s（参数名「校准」+ 参数值）。
        XCTAssertEqual(LyricCalibration.displayText(1.5), "校准 +1.5s")
        XCTAssertEqual(LyricCalibration.displayText(-2.5), "校准 -2.5s")
        XCTAssertEqual(LyricCalibration.displayText(0), "校准 0.0s")
    }

    func testCalibrationResetReturnsZeroOffsetFromAnyState() {
        // 归零动作的目标偏移恒为 0（写入 session.lyricOffsetSeconds 即持久化）。
        XCTAssertEqual(LyricCalibration.reset(1.5), 0)
        XCTAssertEqual(LyricCalibration.reset(-10), 0)
        XCTAssertEqual(LyricCalibration.reset(0), 0)
    }

    func testCalibrationResetChangesAssemblyIdentifierSoLyricsReassemble() {
        // 重装配沿用既有 task(id:) 机制：标识 =「item#偏移」，归零写入后标识必变 → 立即重装配；
        // 同曲同偏移标识稳定，不误触发。
        let calibrated = LyricCalibration.assemblyIdentifier(itemID: "song-1", offset: 1.5)
        let resetIdentifier = LyricCalibration.assemblyIdentifier(
            itemID: "song-1", offset: LyricCalibration.reset(1.5))
        XCTAssertNotEqual(calibrated, resetIdentifier)
        XCTAssertEqual(resetIdentifier, "song-1#0.0")
        XCTAssertEqual(resetIdentifier, LyricCalibration.assemblyIdentifier(itemID: "song-1", offset: 0))
    }
}
