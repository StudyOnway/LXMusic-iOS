#if canImport(UIKit)
import XCTest
@testable import LXMusicIOSNative

@MainActor
final class MusicPlaylistPlaybackTests: XCTestCase {
    func testSequentialPlayReplacesShuffleWithFullOrderedQueueAndEmptyIsNoOp() async {
        let defaults = UserDefaults.standard
        let previousMode = defaults.object(forKey: MusicSession.playModeKey)
        defer { defaults.set(previousMode, forKey: MusicSession.playModeKey) }
        let session = MusicSession()
        defer { session.pausePlayback() }
        defaults.set(MusicPlayMode.random.rawValue, forKey: MusicSession.playModeKey)
        let originalQueue = session.activeQueue
        let originalPending = session.pending
        session.playInOrder([])
        XCTAssertEqual(defaults.string(forKey: MusicSession.playModeKey), MusicPlayMode.random.rawValue)
        XCTAssertEqual(session.activeQueue, originalQueue)
        XCTAssertEqual(session.pending, originalPending)

        let tracks = ["third", "first", "second"].map {
            CatalogItem(site: .kw, kind: .song, key: "local:test-\($0)", title: $0)
        }
        session.playInOrder(tracks)
        XCTAssertEqual(defaults.string(forKey: MusicSession.playModeKey), MusicPlayMode.list.rawValue)
        XCTAssertEqual(session.pending, tracks.first)
        XCTAssertEqual(session.activeQueue, tracks)
        XCTAssertEqual(session.adjacent(1), tracks[1])
        // No suspension before pausePlayback: the pending audio task is cancelled before it can resolve.
    }
}
#endif
