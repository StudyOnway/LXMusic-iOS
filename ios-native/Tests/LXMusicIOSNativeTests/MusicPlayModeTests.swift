import XCTest
@testable import LXMusicIOSNative

final class MusicPlayModeTests: XCTestCase {
    func testModesRespectManualSkippingAndCompletion() {
        XCTAssertNil(MusicPlayMode.list.nextIndex(from: 2, count: 3, finished: true))
        XCTAssertEqual(MusicPlayMode.listLoop.nextIndex(from: 2, count: 3, finished: true), 0)
        XCTAssertEqual(MusicPlayMode.listLoop.nextIndex(from: 0, count: 3, direction: -1), 2)
        XCTAssertEqual(MusicPlayMode.singleLoop.nextIndex(from: 1, count: 3, finished: true), 1)
        XCTAssertEqual(MusicPlayMode.singleLoop.nextIndex(from: 1, count: 3), 2)
        XCTAssertNil(MusicPlayMode.none.nextIndex(from: 1, count: 3, finished: true))
        XCTAssertEqual(MusicPlayMode.none.nextIndex(from: 1, count: 3), 2)
        XCTAssertNil(MusicPlayMode.listLoop.nextIndex(from: 0, count: 0))
        for _ in 0..<20 {
            let next = MusicPlayMode.random.nextIndex(from: 1, count: 3)!
            XCTAssertTrue(next == 0 || next == 2)
        }
    }
}
