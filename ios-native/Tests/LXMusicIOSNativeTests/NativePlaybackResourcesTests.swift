#if canImport(UIKit)
import XCTest
import AVFoundation
import Combine
@testable import LXMusicIOSNative

private final class ObserverMarker: @unchecked Sendable {}

final class NativePlaybackResourcesTests: XCTestCase {
    @MainActor
    func testPreparedPlayerStaysSilentAndTransfersWithoutRepeatingMetadataLoad() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let prepared = expectation(description: "Next track metadata prepared")
        let playing = expectation(description: "Prepared track starts when requested")
        var reads = 0
        let engine = NativePlaybackEngine(loadAudioMetadata: { _ in
            reads += 1
            prepared.fulfill()
            return .init(codec: "MP3", sampleRate: 44_100)
        })
        defer { engine.onEvent = nil; engine.stop() }
        let item = NativePlaybackEngine.QueueItem(id: "next", title: "Next", url: url)
        engine.prepareNext(item)
        await fulfillment(of: [prepared], timeout: 5)
        XCTAssertEqual(engine.state, .stopped)
        XCTAssertEqual(engine.position, 0)
        XCTAssertTrue(engine.hasPrepared(id: item.id, url: url))
        engine.onEvent = { state, _ in
            if state == .playing { engine.onEvent = nil; playing.fulfill() }
        }
        engine.playQueue([item])
        await fulfillment(of: [playing], timeout: 5)
        XCTAssertFalse(engine.hasPrepared(id: item.id, url: url))
        XCTAssertEqual(reads, 1)
    }

    @MainActor
    func testStoppingDiscardsPreparedAudio() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let engine = NativePlaybackEngine()
        engine.prepareNext(.init(id: "next", title: "Next", url: url))
        XCTAssertTrue(engine.hasPrepared(id: "next", url: url))
        engine.stop()
        XCTAssertFalse(engine.hasPrepared(id: "next", url: url))
        XCTAssertEqual(engine.state, .stopped)
    }

    @MainActor
    func testLateMetadataFillsInWithoutResumingPausedPlaybackOrChangingOutput() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let engine = NativePlaybackEngine(loadAudioMetadata: { _ in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            return .init(codec: "FLAC", sampleRate: 96_000, bitDepth: 24, bitDepthSource: "FLAC STREAMINFO")
        })
        defer { engine.onEvent = nil; engine.stop() }
        let started = expectation(description: "Playback starts at bounded preparation deadline")
        let metadata = expectation(description: "Late source parameters arrive after playback was paused")
        var outputBefore: Double?
        engine.onEvent = { state, _ in
            guard state == .playing else { return }
            engine.onEvent = nil
            XCTAssertNil(engine.audioDiagnostics.sampleRate)
            outputBefore = engine.audioDiagnostics.outputSampleRate
            engine.pause()
            started.fulfill()
        }
        let subscription = engine.$audioDiagnostics.first(where: { $0.sampleRate == 96_000 }).sink { info in
            XCTAssertEqual(engine.state, .paused)
            XCTAssertEqual(info.outputSampleRate, outputBefore)
            XCTAssertEqual(info.bitDepth, 24)
            metadata.fulfill()
        }
        defer { subscription.cancel() }
        engine.playQueue([.init(id: "tone", title: "Tone", url: url)])
        await fulfillment(of: [started, metadata], timeout: 7, enforceOrder: true)
        XCTAssertEqual(engine.state, .paused)
    }

    @MainActor
    func testDisconnectingOutputDuringPreparationPausesAndDoesNotStartSpeakerPlayback() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let engine = NativePlaybackEngine(loadAudioMetadata: { _ in
            try? await Task.sleep(nanoseconds: 200_000_000)
            return .init(codec: "MP3", sampleRate: 44_100)
        })
        defer { engine.onEvent = nil; engine.stop() }
        let paused = expectation(description: "Disconnect pauses even before playback starts")
        let latePlayback = expectation(description: "Preparation never starts the speaker")
        latePlayback.isInverted = true
        var sawPause = false
        engine.onEvent = { state, _ in
            if state == .paused && !sawPause {
                sawPause = true
                paused.fulfill()
            }
            if state == .playing { latePlayback.fulfill() }
        }
        engine.playQueue([.init(id: "tone", title: "Tone", url: url)])
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil,
                                        userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        await fulfillment(of: [paused, latePlayback], timeout: 2)
        XCTAssertEqual(engine.state, .paused)
        XCTAssertNil(engine.audioDiagnostics.outputSampleRate)
    }

    @MainActor
    func testUnresponsiveMetadataDoesNotPreventPlaybackOrOverwriteTimeoutFallback() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let engine = NativePlaybackEngine(loadAudioMetadata: { _ in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            return .init(codec: "FLAC", sampleRate: 96_000, bitDepth: 24)
        })
        defer { engine.onEvent = nil; engine.stop() }
        let playing = expectation(description: "Ready audio starts even when metadata does not finish")
        engine.onFailure = { XCTFail($0) }
        engine.onEvent = { state, _ in
            guard state == .playing else { return }
            XCTAssertNil(engine.audioDiagnostics.sampleRate)
            playing.fulfill()
            engine.onEvent = nil
        }
        engine.playQueue([.init(id: "tone", title: "Tone", url: url)])
        await fulfillment(of: [playing], timeout: 5)
        XCTAssertNil(engine.audioDiagnostics.sampleRate)
    }

    @MainActor
    func testAudioMetadataIsReadyBeforePlayingAndStopClearsIt() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let engine = NativePlaybackEngine()
        defer { engine.onEvent = nil; engine.stop() }
        let playing = expectation(description: "Measured metadata before first playback event")
        engine.onFailure = { XCTFail($0) }
        engine.onEvent = { state, _ in
            guard state == .playing else { return }
            XCTAssertEqual(engine.audioDiagnostics.codec, "MP3")
            XCTAssertGreaterThan(engine.audioDiagnostics.sampleRate ?? 0, 0)
            XCTAssertGreaterThan(engine.audioDiagnostics.outputSampleRate ?? 0, 0)
            playing.fulfill()
            engine.onEvent = nil
        }
        engine.playQueue([.init(id: "tone", title: "Tone", url: url)])
        await fulfillment(of: [playing], timeout: 10)
        engine.stop()
        XCTAssertEqual(engine.audioDiagnostics, PlaybackAudioDiagnostics())
    }

    @MainActor
    func testStoppingDuringPreparationPreventsLatePlayback() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let engine = NativePlaybackEngine()
        let latePlayback = expectation(description: "No callbacks start the stopped player")
        latePlayback.isInverted = true
        engine.playQueue([.init(id: "tone", title: "Tone", url: url)])
        engine.stop()
        engine.onEvent = { state, _ in
            if state == .playing || state == .buffering { latePlayback.fulfill() }
        }
        await fulfillment(of: [latePlayback], timeout: 1)
        XCTAssertEqual(engine.state, .stopped)
        XCTAssertEqual(engine.audioDiagnostics, PlaybackAudioDiagnostics())
    }

    @MainActor
    func testLocalAudioCompletionAdvancesQueueAndCallsFinish() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let engine = NativePlaybackEngine()
        defer { engine.stop() }
        let finished = expectation(description: "Both local tracks finish through AVPlayer notifications")
        finished.assertForOverFulfill = true
        engine.onFailure = { XCTFail($0) }
        engine.onFinish = {
            XCTAssertEqual(engine.currentIndex, 1)
            XCTAssertEqual(engine.state, .stopped)
            finished.fulfill()
        }
        engine.playQueue([
            .init(id: "first", title: "First", url: url),
            .init(id: "second", title: "Second", url: url),
        ])
        await fulfillment(of: [finished], timeout: 15)
        engine.onFinish = nil
    }

    func testReleasingObservationsBreaksPlayerCallbackCycleAndRemovesNotifications() {
        var observations: PlaybackObservations? = PlaybackObservations()
        weak var retainedPlayer: AVPlayer?
        weak var retainedMarker: ObserverMarker?
        do {
            let player = AVPlayer()
            let marker = ObserverMarker()
            retainedPlayer = player
            retainedMarker = marker
            observations?.player = player
            observations?.timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 1, preferredTimescale: 600), queue: .main
            ) { _ in withExtendedLifetime(player) {} }
            observations?.endObserver = NotificationCenter.default.addObserver(
                forName: Notification.Name(UUID().uuidString), object: nil, queue: nil
            ) { _ in withExtendedLifetime(marker) {} }
            observations?.routeObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil
            ) { _ in withExtendedLifetime(marker) {} }
        }
        XCTAssertNotNil(retainedPlayer)
        XCTAssertNotNil(retainedMarker)
        observations = nil
        XCTAssertNil(retainedPlayer)
        XCTAssertNil(retainedMarker)
    }
}
#endif
