import XCTest
@testable import LXMusicIOSNative

final class LyricLineCacheTests: XCTestCase {
    func testOldestLyricsAndFailuresAreEvictedAfterCapacityIsReached() throws {
        var cache = LyricLineCache()
        for index in 0..<LyricLineCache.capacity {
            cache["\(index)"] = .success(BuiltinLyrics.timedLines(from: "[00:01.00]Song \(index)"))
        }
        XCTAssertNotNil(cache["0"])
        cache["next"] = .failure(NativeCatalogError.offline)
        XCTAssertNil(cache["0"])
        XCTAssertNotNil(cache["1"])
        XCTAssertThrowsError(try cache["next"]?.get())
        for index in 0..<LyricLineCache.capacity {
            cache["more-\(index)"] = .success([])
        }
        XCTAssertNil(cache["next"])
    }

    func testReplacingAndRemovingAnEntryDoesNotConsumeExtraCapacity() throws {
        var cache = LyricLineCache()
        cache["same"] = .failure(NativeCatalogError.offline)
        cache["same"] = .success([])
        XCTAssertEqual(try cache["same"]?.get().count, 0)
        cache["same"] = nil
        for index in 0..<LyricLineCache.capacity {
            cache["\(index)"] = .success([])
        }
        XCTAssertNil(cache["same"])
        XCTAssertNotNil(cache["0"])
    }
}
