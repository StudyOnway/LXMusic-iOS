#if canImport(UIKit)
import XCTest
import MusicKit
@testable import LXMusicIOSNative

@MainActor
final class MusicSessionPlaybackTests: XCTestCase {
    private func defaults() throws -> UserDefaults {
        let suite = "MusicSessionPlaybackTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func song(_ key: String) -> CatalogItem {
        CatalogItem(site: .tx, kind: .song, key: key, title: key)
    }

    func testLateOfficialLookupCannotReportAnErrorOverNewTrack() async throws {
        let defaults = try defaults()
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let started = expectation(description: "Official lookup started")
        var wait: CheckedContinuation<Song, any Error>?
        let session = MusicSession(resumeDefaults: defaults, preferencesDefaults: defaults, loadOfficialSong: { _ in
            try await withCheckedThrowingContinuation { wait = $0; started.fulfill() }
        }, loadPlaybackResource: { _, _ in .init(url: url) })
        defer { session.pausePlayback(); session.player.stop() }
        let songs = [CatalogItem(site: .am, kind: .song, key: "123", title: "A"), song("B")]
        session.play(songs[0], in: songs)
        await fulfillment(of: [started], timeout: 2)
        session.play(songs[1], in: songs)
        wait?.resume(throwing: AppleMusicCatalogError.subscriptionRequired)
        for _ in 0..<100 where session.pending != nil { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(session.playing?.id, songs[1].id)
        XCTAssertNil(session.playbackError)
    }

    func testOfficialFailureDoesNotTryScriptsAndManualSelectionUsesScript() async throws {
        let defaults = try defaults()
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        var officialRequests = 0, sourceRequests = 0
        let session = MusicSession(resumeDefaults: defaults, preferencesDefaults: defaults, loadOfficialSong: { _ in
            officialRequests += 1
            throw AppleMusicCatalogError.subscriptionRequired
        }, loadPlaybackResource: { _, _ in
            sourceRequests += 1
            return .init(url: url)
        })
        defer { session.pausePlayback(); session.player.stop() }
        let item = CatalogItem(site: .am, kind: .song, key: "123", title: "A")
        session.play(item, in: [item])
        for _ in 0..<100 where session.pending != nil { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(officialRequests, 1)
        XCTAssertEqual(sourceRequests, 0)
        XCTAssertTrue(session.playbackError?.contains("播放权限") == true)
        session.preferences.officialAppleMusic = false
        session.play(item, in: [item])
        for _ in 0..<100 where session.pending != nil { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(officialRequests, 1)
        XCTAssertEqual(sourceRequests, 1)
        XCTAssertEqual(session.playing?.id, item.id)
    }

    func testCrossfadeWithoutNaturalTransitionKeepsQueueAndIncomingClock() async throws {
        let defaults = try defaults()
        defaults.set(false, forKey: "music.naturalTransition")
        defaults.set(true, forKey: "music.crossfade")
        defaults.set(1.0, forKey: "music.crossfadeDuration")
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        var loads: [String: Int] = [:]
        let session = MusicSession(resumeDefaults: defaults, preferencesDefaults: defaults, loadPlaybackResource: { item, _ in
            loads[item.key, default: 0] += 1
            return .init(url: url, quality: "320k")
        })
        let oldMode = UserDefaults.standard.object(forKey: MusicSession.playModeKey)
        defer {
            session.pausePlayback(); session.player.stop()
            if let oldMode { UserDefaults.standard.set(oldMode, forKey: MusicSession.playModeKey) }
            else { UserDefaults.standard.removeObject(forKey: MusicSession.playModeKey) }
        }
        let songs = [song("fade-a"), song("fade-b")]
        let transitioned = expectation(description: "Session adopts already playing next track")
        let original = session.player.onTransition
        session.player.onTransition = { id in
            original?(id)
            XCTAssertEqual(session.playing?.id, songs[1].id)
            XCTAssertEqual(session.queue, songs)
            XCTAssertEqual(session.playingQuality, "320k")
            XCTAssertGreaterThan(session.player.position, 0.1)
            XCTAssertEqual(MusicPlaybackResume.load(defaults: defaults)?.position ?? -1, session.player.position, accuracy: 0.1)
            session.pausePlayback()
            transitioned.fulfill()
        }
        session.playInOrder(songs)
        await fulfillment(of: [transitioned], timeout: 12)
        XCTAssertEqual(loads["fade-a"], 1)
        XCTAssertEqual(loads["fade-b"], 1)
        XCTAssertFalse(session.player.canTransition?(songs[1].id) ?? true)
    }

    func testPendingQueueEditsSurviveResolutionAndPausePersistsThem() async throws {
        let defaults = try defaults()
        let started = expectation(description: "Resolving")
        var continuation: CheckedContinuation<MusicPlaybackResource, Error>?
        let session = MusicSession(resumeDefaults: defaults, loadPlaybackResource: { _, _ in
            try await withCheckedThrowingContinuation { continuation = $0; started.fulfill() }
        })
        defer { session.pausePlayback(); session.player.stop() }
        let songs = [song("a"), song("b"), song("c")]
        session.play(songs[0], in: songs)
        await fulfillment(of: [started], timeout: 2)
        session.removeQueueItem(at: 1)
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        continuation?.resume(returning: .init(url: url))
        for _ in 0..<100 where session.pending != nil { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(session.queue.map(\.id), [songs[0].id, songs[2].id])
        session.pausePlayback()
        session.clearQueue()
        XCTAssertEqual(MusicPlaybackResume.load(defaults: defaults)?.items, [songs[0]])
    }

    func testCancelledResolutionCannotClearNewPendingOrStartPlaybackAfterPause() async throws {
        let defaults = try defaults()
        var continuations: [String: CheckedContinuation<MusicPlaybackResource, Error>] = [:]
        let first = expectation(description: "First resolving")
        let second = expectation(description: "Second resolving")
        let session = MusicSession(resumeDefaults: defaults, loadPlaybackResource: { item, _ in
            try await withCheckedThrowingContinuation {
                continuations[item.key] = $0
                (item.key == "a" ? first : second).fulfill()
            }
        })
        defer { session.pausePlayback(); session.player.stop() }
        let songs = [song("a"), song("b")]
        session.play(songs[0], in: songs)
        await fulfillment(of: [first], timeout: 2)
        session.play(songs[1], in: songs)
        await fulfillment(of: [second], timeout: 2)
        continuations["a"]?.resume(throwing: URLError(.timedOut))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(session.pending?.id, songs[1].id)
        session.pausePlayback()
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        continuations["b"]?.resume(returning: .init(url: url))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertNil(session.pending)
        XCTAssertNil(session.playing)
        XCTAssertEqual(session.player.state, .paused)
    }

    func testReloadPreservesUnconsumedResumePosition() async throws {
        let defaults = try defaults()
        let item = song("a")
        MusicPlaybackResume.save(.init(items: [item], index: 0, position: 90, savedAt: Date()), defaults: defaults)
        let resolved = expectation(description: "Reloaded")
        resolved.expectedFulfillmentCount = 2
        let session = MusicSession(resumeDefaults: defaults, loadPlaybackResource: { _, _ in
            resolved.fulfill()
            return .init(url: URL(string: "https://media.invalid/a.mp3")!)
        })
        defer { session.pausePlayback(); session.player.stop() }
        session.play(item, in: [item])
        for _ in 0..<100 where session.pending != nil { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(MusicPlaybackResume.load(defaults: defaults)?.position, 90)
        session.player.onFailure?("Connection lost")
        await fulfillment(of: [resolved], timeout: 2)
        for _ in 0..<100 where session.pending != nil { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(session.player.pendingSeek, 90)
        XCTAssertEqual(MusicPlaybackResume.load(defaults: defaults)?.position, 90)
    }

    func testQueueEditDuringInterruptionCancelsAutomaticResumeAndKeepsEditedArchive() async throws {
        let defaults = try defaults()
        let songs = [song("a"), song("b")]
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        var loads = 0
        let session = MusicSession(resumeDefaults: defaults, loadPlaybackResource: { _, _ in
            loads += 1
            return .init(url: url)
        })
        defer { session.pausePlayback(); session.player.stop() }
        session.play(songs[0], in: songs)
        for _ in 0..<100 where session.pending != nil { try await Task.sleep(nanoseconds: 1_000_000) }
        session.player.onInterruptionBegan?()
        session.clearQueue()
        session.player.onInterruptionEnded?(true)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(loads, 1)
        XCTAssertEqual(session.queue, [songs[0]])
        XCTAssertEqual(session.player.state, .paused)
        XCTAssertEqual(MusicPlaybackResume.load(defaults: defaults)?.items, [songs[0]])
    }

    func testReplayAfterFinishingSameQueueCreatesNewFullArchive() async throws {
        let defaults = try defaults()
        let item = song("a")
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let session = MusicSession(resumeDefaults: defaults, loadPlaybackResource: { _, _ in .init(url: url) })
        defer { session.pausePlayback(); session.player.stop() }
        session.playInOrder([item])
        for _ in 0..<100 where session.pending != nil { try await Task.sleep(nanoseconds: 1_000_000) }
        session.player.stop()
        session.player.onFinish?()
        XCTAssertNil(MusicPlaybackResume.load(defaults: defaults))
        session.play(item, in: [item])
        for _ in 0..<100 where session.pending != nil { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(MusicPlaybackResume.load(defaults: defaults)?.items, [item])
    }
}
#endif
