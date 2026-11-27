import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LXMusicIOSNative

private actor SilenceLoads {
    var calls = 0
    func read() -> MusicSilenceBounds { calls += 1; return .init(start: 0.92, end: 9.08) }
}

final class MusicSilenceTests: XCTestCase {
    private func window(_ samples: [Float], channels: Int = 1, rate: Double = 1000) -> MusicSilenceWindow {
        var result = MusicSilenceWindow(sampleRate: rate, channels: channels)
        result.append(samples)
        return result
    }

    func testEdgesAreTrimmedWithPaddingAndOriginalTimeline() throws {
        let head = window(Array(repeating: 0, count: 1000) + Array(repeating: 0.2, count: 5000))
        let tail = window(Array(repeating: 0.2, count: 4000) + Array(repeating: 0, count: 2000))
        let result = try XCTUnwrap(MusicSilenceWindow.bounds(head: head, tail: tail, duration: 100))
        XCTAssertEqual(result.start, 0.5, accuracy: 0.0001)
        XCTAssertEqual(result.end, 98.5, accuracy: 0.0001)
    }

    func testHalfSecondPaddingPreservesQuietReverbAfterLastDetectedSound() throws {
        let head = window(Array(repeating: 0.2, count: 6000))
        let tail = window(Array(repeating: 0.2, count: 4000)
            + (0..<400).map { Float(0.00002 * exp(-Double($0) / 80)) }
            + Array(repeating: 0, count: 1600))
        let result = try XCTUnwrap(MusicSilenceWindow.bounds(head: head, tail: tail, duration: 100))
        XCTAssertEqual(result.end, 98.5, accuracy: 0.0001)
        XCTAssertGreaterThan(result.end, 98.4)
    }

    func testEdgesShorterThanPaddingAreNotTrimmedOrExtended() {
        for milliseconds in [350, 400, 499, 500] {
            let full = window(Array(repeating: 0, count: milliseconds)
                + Array(repeating: 0.2, count: 1000)
                + Array(repeating: 0, count: milliseconds))
            let duration = Double(1000 + 2 * milliseconds) / 1000
            XCTAssertEqual(MusicSilenceWindow.bounds(head: full, tail: full, duration: duration), .init(start: 0, end: duration))
        }
    }

    func testMiddlePauseAndWeakEdgesRemainAudible() throws {
        let samples = Array(repeating: Float(0.0001), count: 1000) + Array(repeating: Float(0), count: 4000) + Array(repeating: Float(0.0001), count: 1000)
        let full = window(samples)
        XCTAssertEqual(MusicSilenceWindow.bounds(head: full, tail: full, duration: 6), .init(start: 0, end: 6))
        let short = window(Array(repeating: 0, count: 200) + Array(repeating: 0.2, count: 600) + Array(repeating: 0, count: 200))
        XCTAssertEqual(MusicSilenceWindow.bounds(head: short, tail: short, duration: 1), .init(start: 0, end: 1))
    }

    func testAnyAudibleChannelProtectsAudioAndChunkBoundariesDoNotChangeResult() {
        var full = [Float]()
        for _ in 0..<1000 { full.append(contentsOf: [0, 0.001]) }
        let direct = window(full, channels: 2)
        var chunks = MusicSilenceWindow(sampleRate: 1000, channels: 2)
        chunks.append(Array(full.prefix(1000)))
        chunks.append(Array(full.suffix(1000)))
        XCTAssertEqual(chunks.firstAudible, direct.firstAudible)
        XCTAssertEqual(chunks.lastAudible, direct.lastAudible)
        XCTAssertEqual(chunks.leadingTrim, 0)
        XCTAssertEqual(chunks.trailingTrim, 0)
    }

    func testUnanchoredSilenceAndInvalidSamplesNeverInventBounds() {
        let silent = window(Array(repeating: 0, count: 6000))
        XCTAssertNil(MusicSilenceWindow.bounds(head: silent, tail: silent, duration: 30))
        let sound = window(Array(repeating: 0.1, count: 6000))
        XCTAssertEqual(MusicSilenceWindow.bounds(head: silent, tail: sound, duration: 30), .init(start: 0, end: 30))
        for rate in [0, -1, Double.nan, .infinity] {
            XCTAssertFalse(window([0.1], rate: rate).valid)
        }
        for samples: [Float] in [[.nan], [.infinity]] {
            XCTAssertFalse(window(samples).valid)
        }
        XCTAssertFalse(window([0.1], channels: 2).valid)
        XCTAssertFalse(window([0.1], channels: 0).valid)
        for duration in [0, -1, Double.nan, .infinity, 1] {
            XCTAssertNil(MusicSilenceWindow.bounds(head: sound, tail: sound, duration: duration))
        }
    }

    func testHTTPRangeMustMatchOffsetsLengthAndTotalWithoutFullResponseFallback() {
        let url = URL(string: "https://example.test/audio")!
        func response(_ range: String, status: Int = 206, extra: [String: String] = [:]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Range": range].merging(extra) { _, new in new })!
        }
        XCTAssertEqual(MusicSilenceRange.total(response: response("bytes 10-19/100"), bytes: 10, start: 10, length: 10), 100)
        XCTAssertEqual(MusicSilenceRange.total(response: response("bytes 90-99/100"), bytes: 10, start: 90, length: 20), 100)
        for range in ["bytes 0-9/100", "bytes 10-20/100", "bytes 10-19/*", "bytes 10-19/19", "bytes -1-9/100", "bytes 10-19/9223372036854775808"] {
            XCTAssertNil(MusicSilenceRange.total(response: response(range), bytes: 10, start: 10, length: 10))
        }
        XCTAssertNil(MusicSilenceRange.total(response: response("bytes 10-19/100", status: 200), bytes: 10, start: 10, length: 10))
        XCTAssertNil(MusicSilenceRange.total(response: response("bytes 10-19/100", extra: ["Content-Encoding": "gzip"]), bytes: 10, start: 10, length: 10))
        XCTAssertNil(MusicSilenceRange.total(response: response("bytes 10-19/100", extra: ["Content-Length": "11"]), bytes: 10, start: 10, length: 10))
    }

    func testCacheUsesActualResourceAndLocalSize() async throws {
        let loads = SilenceLoads()
        let analyzer = MusicSilenceAnalyzer(loader: { _ in await loads.read() })
        let url = URL(string: "https://example.test/audio?version=1")!
        _ = await analyzer.bounds(for: url)
        _ = await analyzer.bounds(for: url)
        _ = await analyzer.bounds(for: URL(string: "https://example.test/audio?version=2")!)
        let count = await loads.calls
        XCTAssertEqual(count, 2)
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: local) }
        try Data([1]).write(to: local)
        _ = await analyzer.bounds(for: local)
        _ = await analyzer.bounds(for: local)
        try Data([1, 2]).write(to: local)
        _ = await analyzer.bounds(for: local)
        let localCount = await loads.calls
        XCTAssertEqual(localCount, 4)
    }

    func testCancelledLoadDoesNotEnterCache() async {
        let loads = SilenceLoads()
        let analyzer = MusicSilenceAnalyzer(loader: { _ in
            try? await Task.sleep(nanoseconds: 100_000_000)
            return await loads.read()
        })
        let url = URL(string: "https://example.test/cancel")!
        let task = Task { await analyzer.bounds(for: url) }
        try? await Task.sleep(nanoseconds: 20_000_000)
        task.cancel()
        let cancelled = await task.value
        XCTAssertNil(cancelled)
        _ = await analyzer.bounds(for: url)
        let count = await loads.calls
        XCTAssertEqual(count, 2)
    }

    func testFileReplacementDuringScanDiscardsOldBounds() async throws {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: local) }
        try Data([1]).write(to: local)
        let analyzer = MusicSilenceAnalyzer(loader: { url in
            try? Data([1, 2]).write(to: url)
            return .init(start: 0.92, end: 9.08)
        })
        let result = await analyzer.bounds(for: local)
        XCTAssertNil(result)
    }
}
