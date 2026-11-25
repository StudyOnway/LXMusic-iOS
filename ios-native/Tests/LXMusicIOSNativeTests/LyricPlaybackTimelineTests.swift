import XCTest
@testable import LXMusicIOSNative

final class LyricPlaybackTimelineTests: XCTestCase {
    func testMatchesExistingHighlightSemanticsAcrossLongLyricsAndBackwardSeeks() {
        let lines = (0..<2000).map { BuiltinLyrics.LyricLine(time: Double($0) * 1.5, text: "Line \($0)") }
            + [BuiltinLyrics.LyricLine(time: nil, text: "Credits")]
        let timeline = LyricPlaybackTimeline(lines)
        for position in stride(from: 3200.0, through: -10, by: -0.7) {
            XCTAssertEqual(timeline.index(at: position), BuiltinLyrics.currentLineIndex(in: lines, at: position))
        }
    }

    func testRepeatedTimestampsStaticRowsAndLeadBoundary() {
        let lines: [BuiltinLyrics.LyricLine] = [
            .init(time: nil, text: "Title"), .init(time: 10, text: "Original"),
            .init(time: 10, text: "Translation"), .init(time: 20, text: "Next")
        ]
        let timeline = LyricPlaybackTimeline(lines)
        XCTAssertEqual(timeline.index(at: -1), 1)
        XCTAssertEqual(timeline.index(at: 9.8), 2)
        XCTAssertEqual(timeline.index(at: 19.6), 2)
        XCTAssertEqual(timeline.index(at: 19.8), 3)
        XCTAssertEqual(timeline.index(at: 300), 3)
        XCTAssertEqual(timeline.index(at: .nan), 1)
        XCTAssertNil(LyricPlaybackTimeline([]).index(at: 0))
        XCTAssertNil(LyricPlaybackTimeline([.init(time: nil, text: "Static")]).index(at: 0))
    }
}
