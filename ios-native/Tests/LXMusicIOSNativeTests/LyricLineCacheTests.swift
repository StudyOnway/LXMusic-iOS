import XCTest
@testable import LXMusicIOSNative

final class LyricLineCacheTests: XCTestCase {
    func testOldestLyricsAreEvictedOnlyByUsableLyrics() {
        var cache = LyricLineCache()
        let lines = LyricLineCache.Entry("[00:01.00]Song")
        for index in 0..<LyricLineCache.capacity { cache["\(index)"] = lines }
        cache["missing"] = LyricLineCache.Entry("")
        XCTAssertNil(cache["missing"])
        XCTAssertEqual(cache["0"], lines)
        cache["0"] = lines
        cache["new"] = lines
        XCTAssertNil(cache["0"])
        XCTAssertEqual(cache["1"], lines)
    }

    func testEmptyResultCanBeRetriedAndSuccessfulEntryRemoved() {
        var cache = LyricLineCache()
        cache["song"] = LyricLineCache.Entry("")
        XCTAssertNil(cache["song"])
        let lines = LyricLineCache.Entry("[00:01.00]Song")
        cache["song"] = lines
        XCTAssertEqual(cache["song"], lines)
        cache["song"] = nil
        XCTAssertNil(cache["song"])
    }
}
