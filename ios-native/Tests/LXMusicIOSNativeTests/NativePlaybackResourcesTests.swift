#if canImport(UIKit)
import XCTest
import AVFoundation
import Combine
@testable import LXMusicIOSNative

private final class ObserverMarker: @unchecked Sendable {}

private actor SilenceReadCounter {
    var count = 0
    func record() { count += 1 }
}

private actor DeferredSilenceResult {
    private var continuation: CheckedContinuation<MusicSilenceBounds?, Never>?
    private var completed = false
    private var value: MusicSilenceBounds?

    func read() async -> MusicSilenceBounds? {
        if completed { return value }
        return await withCheckedContinuation { continuation = $0 }
    }

    func finish(_ value: MusicSilenceBounds? = nil) {
        completed = true
        self.value = value
        continuation?.resume(returning: value)
        continuation = nil
    }
}

final class NativePlaybackResourcesTests: XCTestCase {
    @MainActor
    func testProxyClockAdvancesWhileFirstFragmentPayloadIsIncomplete() async throws {
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "tone-fragmented", withExtension: "m4a", subdirectory: "Fixtures"))
        let bytes = try Data(contentsOf: fixture)
        var offset = 0
        var mdat: AppleMusicMP4.Box?
        while offset < bytes.count {
            let box = try AppleMusicMP4.box(bytes, offset)
            if box.type == "mdat" { mdat = box; break }
            offset = box.end
        }
        let firstPayload = try XCTUnwrap(mdat)
        // About two seconds of an eight-second fragment; the original mdat length stays intact.
        let withheldAt = firstPayload.body + (firstPayload.end - firstPayload.body) / 4
        let directory = StreamingMediaChannel.controlledCacheRoot().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let growing = directory.appendingPathComponent("incomplete.m4a")
        try Data(bytes.prefix(withheldAt)).write(to: growing)
        let format = PlaybackAudioDiagnostics(codec: "AAC", sampleRate: 44100)
        let proxy = try XCTUnwrap(StreamingMediaChannel.register(file: growing, format: format))
        let engine = NativePlaybackEngine(loadAudioMetadata: { _ in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            return PlaybackAudioDiagnostics()
        })
        defer {
            engine.onEvent = nil
            engine.stop()
            StreamingMediaChannel.unregister(file: growing)
            try? FileManager.default.removeItem(at: directory)
        }
        let progressed = expectation(description: "Player clock advances before the first mdat is complete")
        engine.onFailure = { XCTFail($0) }
        engine.onEvent = { state, position in
            guard state == .playing, position > 0.1 else { return }
            engine.onEvent = nil
            XCTAssertEqual(engine.audioDiagnostics.sampleRate, format.sampleRate)
            progressed.fulfill()
        }
        engine.playQueue([.init(id: "partial-fragment", title: "Synthetic tone", url: proxy)])
        await fulfillment(of: [progressed], timeout: 6)
        XCTAssertEqual(try Data(contentsOf: growing).count, withheldAt)
        XCTAssertLessThan(withheldAt, firstPayload.end)
        let output = try FileHandle(forWritingTo: growing)
        defer { try? output.close() }
        try output.seekToEnd()
        try output.write(contentsOf: bytes.dropFirst(withheldAt))
        StreamingMediaChannel.complete(file: growing)
    }

    @MainActor
    func testSlowNextSilenceInspectionStillPrerollsAndCrossfadesWithoutLateSeek() async throws {
        let current = try syntheticAudio(seconds: 8)
        let next = try syntheticAudio(seconds: 8)
        let delayed = DeferredSilenceResult()
        defer {
            Task { await delayed.finish() }
            try? FileManager.default.removeItem(at: current)
            try? FileManager.default.removeItem(at: next)
        }
        let inspecting = expectation(description: "Next silence inspection suspended")
        let prerolled = expectation(description: "Preroll proceeds without inspection result")
        var incoming: AVPlayer?
        var prerolls = 0
        let engine = NativePlaybackEngine(loadSilenceBounds: { url in
            guard url == next else { return nil }
            inspecting.fulfill()
            return await delayed.read()
        }, preroll: { player, completion in
            prerolls += 1
            incoming = player
            player.preroll(atRate: 1) { success in
                completion(success)
                prerolled.fulfill()
            }
        })
        defer { engine.stop() }
        engine.configureTransitions(skipSilence: true, crossfadeDuration: 4)
        engine.canTransition = { $0 == "next" }
        engine.playQueue([.init(id: "current", title: "Current", url: current)])
        try await waitUntil { engine.state == .playing }
        engine.prepareNext(.init(id: "next", title: "Next", url: next))
        await fulfillment(of: [inspecting, prerolled], timeout: 3.5, enforceOrder: true)
        try await waitUntil { engine.hasPrepared(id: "next", url: next) }
        XCTAssertEqual(incoming?.currentTime().seconds ?? -1, 0, accuracy: 0.01)
        try await waitUntil({
            guard let incoming else { return false }
            return incoming.timeControlStatus == .playing && incoming.volume > 0.1 && incoming.volume < 0.9
        }, seconds: 6)
        let audible = try XCTUnwrap(incoming)
        XCTAssertEqual(engine.queue.first?.id, "current")
        XCTAssertGreaterThan(audible.volume, 0)
        XCTAssertLessThan(audible.volume, 1)
        let positionBefore = audible.currentTime().seconds
        await delayed.finish(MusicSilenceBounds(start: 6, end: 7.5))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(prerolls, 1)
        XCTAssertLessThan(audible.currentTime().seconds - positionBefore, 0.5)
        XCTAssertGreaterThanOrEqual(audible.currentTime().seconds, positionBefore)
        engine.pause()
        XCTAssertEqual(audible.rate, 0)
        XCTAssertEqual(engine.queue.first?.id, "current")
    }

    @MainActor
    func testReplacedSilenceInspectionCannotSeekOrPrerollTheNewPreparation() async throws {
        let old = try syntheticAudio(seconds: 5)
        let next = try syntheticAudio(seconds: 5)
        let delayed = DeferredSilenceResult()
        defer {
            Task { await delayed.finish() }
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.removeItem(at: next)
        }
        let inspecting = expectation(description: "Old inspection suspended")
        var incoming: AVPlayer?
        var prerolls = 0
        let engine = NativePlaybackEngine(loadSilenceBounds: { url in
            guard url == old else { return nil }
            inspecting.fulfill()
            return await delayed.read()
        }, preroll: { player, completion in
            incoming = player
            prerolls += 1
            completion(true)
        })
        defer { engine.stop() }
        engine.configureTransitions(skipSilence: true, crossfadeDuration: 3)
        engine.prepareNext(.init(id: "old", title: "Old", url: old))
        await fulfillment(of: [inspecting], timeout: 3)
        engine.prepareNext(.init(id: "next", title: "Next", url: next))
        try await waitUntil { engine.hasPrepared(id: "next", url: next) }
        await delayed.finish(MusicSilenceBounds(start: 2, end: 4))
        try await Task.sleep(nanoseconds: 1_700_000_000)
        XCTAssertEqual(prerolls, 1)
        XCTAssertEqual(incoming?.currentTime().seconds ?? -1, 0, accuracy: 0.01)
        XCTAssertEqual(incoming?.rate, 0)
        XCTAssertTrue(engine.hasPrepared(id: "next", url: next))
        XCTAssertFalse(engine.hasPrepared(id: "old", url: old))
    }

    @MainActor
    func testMetadataArrivingAfterHandoffDoesNotResumePauseOrChangeOutputClock() async throws {
        let current = try syntheticAudio(seconds: 5)
        let next = try syntheticAudio(seconds: 5)
        defer {
            try? FileManager.default.removeItem(at: current)
            try? FileManager.default.removeItem(at: next)
        }
        let engine = NativePlaybackEngine(loadAudioMetadata: { asset in
            if (asset as? AVURLAsset)?.url == next {
                try? await Task.sleep(nanoseconds: 1_800_000_000)
                return .init(codec: "FLAC", sampleRate: 96_000, bitDepth: 24)
            }
            return .init(codec: "PCM", sampleRate: 8_000)
        }, loadSilenceBounds: { url in
            MusicSilenceBounds(start: 0, end: url == current ? 1 : 4)
        })
        defer { engine.stop() }
        engine.configureTransitions(skipSilence: true, crossfadeDuration: 0)
        engine.canTransition = { $0 == "next" }
        let transitioned = expectation(description: "Handoff before metadata")
        let metadata = expectation(description: "Late incoming metadata")
        var outputBefore: Double?
        engine.onTransition = { _ in
            XCTAssertNil(engine.audioDiagnostics.sampleRate)
            outputBefore = engine.audioDiagnostics.outputSampleRate
            engine.pause()
            transitioned.fulfill()
        }
        let subscription = engine.$audioDiagnostics.first(where: { $0.sampleRate == 96_000 }).sink { info in
            XCTAssertEqual(engine.state, .paused)
            XCTAssertEqual(info.outputSampleRate, outputBefore)
            metadata.fulfill()
        }
        defer { subscription.cancel() }
        engine.playQueue([.init(id: "current", title: "Current", url: current)])
        try await waitUntil { engine.state == .playing }
        engine.prepareNext(.init(id: "next", title: "Next", url: next))
        await fulfillment(of: [transitioned, metadata], timeout: 6, enforceOrder: true)
    }

    @MainActor
    func testChangingFadeDurationDoesNotRestartCurrentSilenceInspection() async throws {
        let url = try syntheticAudio(seconds: 5)
        defer { try? FileManager.default.removeItem(at: url) }
        let reads = SilenceReadCounter()
        let engine = NativePlaybackEngine(loadSilenceBounds: { _ in await reads.record(); return nil })
        defer { engine.stop() }
        engine.configureTransitions(skipSilence: true, crossfadeDuration: 2)
        engine.playQueue([.init(id: "current", title: "Current", url: url)])
        try await waitUntil { engine.state == .playing }
        let initial = await reads.count
        XCTAssertEqual(initial, 1)
        engine.configureTransitions(skipSilence: true, crossfadeDuration: 4)
        try await Task.sleep(nanoseconds: 50_000_000)
        let afterChange = await reads.count
        XCTAssertEqual(afterChange, 1)
    }

    @MainActor
    func testDisablingSilenceRejectsLateInspectionWithoutSkipping() async throws {
        let url = try syntheticAudio(seconds: 5)
        defer { try? FileManager.default.removeItem(at: url) }
        let inspecting = expectation(description: "Inspection started")
        let engine = NativePlaybackEngine(loadSilenceBounds: { _ in
            inspecting.fulfill()
            try? await Task.sleep(nanoseconds: 500_000_000)
            return MusicSilenceBounds(start: 2, end: 4)
        })
        defer { engine.stop() }
        engine.configureTransitions(skipSilence: true, crossfadeDuration: 0)
        engine.playQueue([.init(id: "current", title: "Current", url: url)])
        await fulfillment(of: [inspecting], timeout: 2)
        engine.configureTransitions(skipSilence: false, crossfadeDuration: 0)
        try await waitUntil { engine.state == .playing }
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertLessThan(engine.position, 1.5)
    }

    private func syntheticAudio(seconds: Double) throws -> URL {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * 8_000)))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for frame in 0..<Int(buffer.frameLength) { samples[frame] = 0 }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }

    @MainActor
    private func waitUntil(_ condition: @MainActor () -> Bool, seconds: Double = 5) async throws {
        for _ in 0..<Int(seconds * 50) {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Playback condition was not reached within \(seconds) seconds")
    }

    @MainActor
    func testUnfinishedPrerollDoesNotCutCurrentTrackAtSilenceBoundary() async throws {
        let url = try syntheticAudio(seconds: 5)
        defer { try? FileManager.default.removeItem(at: url) }
        var complete: (@Sendable (Bool) -> Void)?
        let engine = NativePlaybackEngine(loadSilenceBounds: { _ in MusicSilenceBounds(start: 0, end: 0.5) },
                                          preroll: { _, callback in complete = callback })
        defer { engine.stop() }
        engine.configureTransitions(skipSilence: true, crossfadeDuration: 0)
        engine.canTransition = { $0 == "next" }
        engine.playQueue([.init(id: "current", title: "Current", url: url)])
        try await waitUntil { engine.state == .playing }
        engine.prepareNext(.init(id: "next", title: "Next", url: url))
        try await waitUntil { complete != nil && engine.position > 1 }
        XCTAssertEqual(engine.queue.first?.id, "current")
        XCTAssertEqual(engine.state, .playing)
        XCTAssertFalse(engine.hasPrepared(id: "next", url: url))
    }

    @MainActor
    func testTransitionPreservesIncomingClockAndNotifiesBeforePublishingProgress() async throws {
        let current = try syntheticAudio(seconds: 5)
        let next = try syntheticAudio(seconds: 5)
        defer {
            try? FileManager.default.removeItem(at: current)
            try? FileManager.default.removeItem(at: next)
        }
        let engine = NativePlaybackEngine(loadSilenceBounds: { url in
            url == current ? MusicSilenceBounds(start: 0, end: 1) : MusicSilenceBounds(start: 0.5, end: 4)
        })
        defer { engine.onEvent = nil; engine.stop() }
        engine.configureTransitions(skipSilence: true, crossfadeDuration: 0)
        engine.canTransition = { $0 == "next" }
        let transitioned = expectation(description: "Prepared player handed over")
        var notified = false
        engine.onTransition = { id in
            XCTAssertEqual(id, "next")
            XCTAssertEqual(engine.queue.first?.id, "next")
            XCTAssertGreaterThanOrEqual(engine.position, 0.49)
            notified = true
            transitioned.fulfill()
        }
        engine.onEvent = { _, _ in
            if engine.queue.first?.id == "next" { XCTAssertTrue(notified) }
        }
        engine.playQueue([.init(id: "current", title: "Current", url: current)])
        try await waitUntil { engine.state == .playing }
        engine.prepareNext(.init(id: "next", title: "Next", url: next))
        await fulfillment(of: [transitioned], timeout: 5)
    }

    @MainActor
    func testPauseDuringCrossfadeStopsIncomingAndKeepsCurrentTrack() async throws {
        let url = try syntheticAudio(seconds: 5)
        defer { try? FileManager.default.removeItem(at: url) }
        var incoming: AVPlayer?
        let engine = NativePlaybackEngine(preroll: { player, complete in
            incoming = player
            player.preroll(atRate: 1, completionHandler: complete)
        })
        defer { engine.stop() }
        engine.configureTransitions(skipSilence: false, crossfadeDuration: 2)
        engine.canTransition = { $0 == "next" }
        engine.playQueue([.init(id: "current", title: "Current", url: url)])
        try await waitUntil { engine.state == .playing }
        engine.prepareNext(.init(id: "next", title: "Next", url: url))
        try await waitUntil({ incoming?.timeControlStatus == .playing && (incoming?.volume ?? 0) > 0 }, seconds: 6)
        engine.pause()
        XCTAssertEqual(engine.state, .paused)
        XCTAssertEqual(engine.queue.first?.id, "current")
        XCTAssertEqual(incoming?.rate, 0)
        XCTAssertFalse(engine.hasPrepared(id: "next", url: url))
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(incoming?.rate, 0)
        XCTAssertEqual(engine.state, .paused)
    }

    @MainActor
    func testInterruptionDuringPreparationAndUserPausePreventAutomaticResume() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let engine = NativePlaybackEngine(loadAudioMetadata: { _ in
            try? await Task.sleep(nanoseconds: 100_000_000)
            return .init(codec: "MP3", sampleRate: 44_100)
        })
        defer { engine.onEvent = nil; engine.stop() }
        let paused = expectation(description: "Interruption pauses")
        engine.onInterruptionBegan = { paused.fulfill() }
        engine.playQueue([.init(id: "tone", title: "Tone", url: url)])
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
                                        userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        await fulfillment(of: [paused], timeout: 2)
        engine.pause()
        let latePlayback = expectation(description: "User pause is not overridden")
        latePlayback.isInverted = true
        engine.onEvent = { state, _ in if state == .playing { latePlayback.fulfill() } }
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
                                        userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                                                   AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue])
        await fulfillment(of: [latePlayback], timeout: 0.5)
        XCTAssertEqual(engine.state, .paused)
    }

    @MainActor
    func testMediaResetDiscardsPlayersAndPreservesPendingPositionWithoutAutoplay() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let engine = NativePlaybackEngine()
        defer { engine.stop() }
        engine.playQueue([.init(id: "tone", title: "Tone", url: url)])
        engine.pause()
        engine.pendingSeek = 1
        engine.prepareNext(.init(id: "next", title: "Next", url: url))
        let reset = expectation(description: "Reset paused")
        engine.onSystemPause = { reset.fulfill() }
        NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        await fulfillment(of: [reset], timeout: 2)
        XCTAssertEqual(engine.state, .paused)
        XCTAssertEqual(engine.pendingSeek, 1)
        XCTAssertTrue(engine.needsReload)
        XCTAssertFalse(engine.hasPrepared(id: "next", url: url))
    }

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
        for _ in 0..<100 {
            if engine.hasPrepared(id: item.id, url: url) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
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
        XCTAssertFalse(engine.hasPrepared(id: "next", url: url))
        engine.stop()
        XCTAssertFalse(engine.hasPrepared(id: "next", url: url))
        XCTAssertEqual(engine.state, .stopped)
    }

    @MainActor
    func testPreparedReadinessRequiresSuccessfulPrerollAndRejectsCancelledCallback() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let requested = expectation(description: "Preroll requested")
        var complete: (@Sendable (Bool) -> Void)?
        let engine = NativePlaybackEngine(preroll: { _, completion in
            complete = completion
            requested.fulfill()
        })
        defer { engine.stop() }
        engine.prepareNext(.init(id: "next", title: "Next", url: url))
        await fulfillment(of: [requested], timeout: 5)
        XCTAssertFalse(engine.hasPrepared(id: "next", url: url))
        complete?(true)
        await Task.yield()
        for _ in 0..<20 {
            if engine.hasPrepared(id: "next", url: url) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(engine.hasPrepared(id: "next", url: url))
        engine.cancelPrepared()
        complete?(true)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(engine.hasPrepared(id: "next", url: url))
        XCTAssertEqual(engine.state, .stopped)
    }

    @MainActor
    func testFailedPrerollCannotBecomeReady() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let requested = expectation(description: "Failed preroll")
        let engine = NativePlaybackEngine(preroll: { _, completion in
            completion(false)
            requested.fulfill()
        })
        defer { engine.stop() }
        engine.prepareNext(.init(id: "next", title: "Next", url: url))
        await fulfillment(of: [requested], timeout: 5)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(engine.hasPrepared(id: "next", url: url))
        XCTAssertEqual(engine.state, .stopped)
    }

    @MainActor
    func testCancelledOldPrerollCannotInvalidateNewPreparation() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        var completions: [@Sendable (Bool) -> Void] = []
        let engine = NativePlaybackEngine(preroll: { _, completion in completions.append(completion) })
        defer { engine.stop() }
        engine.prepareNext(.init(id: "first", title: "First", url: url))
        for _ in 0..<250 {
            if completions.count == 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(completions.count, 1)
        engine.prepareNext(.init(id: "second", title: "Second", url: url))
        for _ in 0..<250 {
            if completions.count == 2 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        guard completions.count == 2 else { return XCTFail("New preroll was not requested") }
        completions[0](false)
        completions[1](true)
        for _ in 0..<20 {
            if engine.hasPrepared(id: "second", url: url) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(engine.hasPrepared(id: "first", url: url))
        XCTAssertTrue(engine.hasPrepared(id: "second", url: url))
    }

    @MainActor
    func testSlowSilenceInspectionCannotBlockPlaybackOrSeekAfterStartup() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let engine = NativePlaybackEngine(loadAudioMetadata: { _ in .init(codec: "MP3", sampleRate: 44_100) },
                                          loadSilenceBounds: { _ in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            return MusicSilenceBounds(start: 1, end: 2)
        })
        engine.configureTransitions(skipSilence: true, crossfadeDuration: 0)
        defer { engine.onEvent = nil; engine.stop() }
        let started = expectation(description: "Starts without waiting for slow silence inspection")
        engine.onEvent = { state, _ in
            if state == .playing {
                engine.onEvent = nil
                engine.pause()
                started.fulfill()
            }
        }
        engine.playQueue([.init(id: "tone", title: "Tone", url: url)])
        await fulfillment(of: [started], timeout: 2.5)
        let pausedPosition = engine.position
        try await Task.sleep(nanoseconds: 1_700_000_000)
        XCTAssertEqual(engine.state, .paused)
        XCTAssertEqual(engine.position, pausedPosition, accuracy: 0.1)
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
