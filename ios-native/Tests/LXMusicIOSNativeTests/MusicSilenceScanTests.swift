#if canImport(AVFoundation)
import XCTest
@testable import LXMusicIOSNative

final class MusicSilenceScanTests: XCTestCase {
    private func wave() throws -> URL {
        let rate = 16_000, frames = rate * 10
        var data = Data()
        func text(_ value: String) { data.append(contentsOf: value.utf8) }
        func little(_ value: UInt32, bytes: Int) {
            for shift in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (shift * 8))) }
        }
        text("RIFF"); little(UInt32(36 + frames * 2), bytes: 4); text("WAVEfmt ")
        little(16, bytes: 4); little(1, bytes: 2); little(1, bytes: 2)
        little(UInt32(rate), bytes: 4); little(UInt32(rate * 2), bytes: 4)
        little(2, bytes: 2); little(16, bytes: 2); text("data"); little(UInt32(frames * 2), bytes: 4)
        for frame in 0..<frames {
            // One-second head and two-second tail; the middle pause is retained.
            let audible = frame >= rate && frame < rate * 8 && !(rate * 4..<rate * 5).contains(frame)
            let sample = audible ? Int16(sin(Double(frame) * 2 * .pi * 440 / Double(rate)) * 6000) : 0
            little(UInt32(UInt16(bitPattern: sample)), bytes: 2)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try data.write(to: url)
        return url
    }

    func testReadsBoundedWindowsAndKeepsOriginalFile() async throws {
        let url = try wave()
        defer { try? FileManager.default.removeItem(at: url) }
        let original = try Data(contentsOf: url)
        let scanned = await MusicSilenceScan.read(url)
        let bounds = try XCTUnwrap(scanned)
        XCTAssertEqual(bounds.start, 0.5, accuracy: 0.01)
        XCTAssertEqual(bounds.end, 8.5, accuracy: 0.01)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testRejectedResourceKindsDoNotStartUnboundedRemoteReads() async {
        for text in ["https://example.test/stream.m3u8", "file:///not-remote", "ftp://example.test/song", "https://user:password@example.test/song"] {
            XCTAssertNil(MusicSilenceRangeLoader.assetURL(URL(string: text)!))
        }
        let playlist = await MusicSilenceScan.read(URL(string: "https://example.test/stream.m3u8")!)
        XCTAssertNil(playlist)
    }

    func testCancellationBeforeReadingReturnsNoBounds() async throws {
        let url = try wave()
        defer { try? FileManager.default.removeItem(at: url) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await MusicSilenceScan.read(url)
        }
        let bounds = await task.value
        XCTAssertNil(bounds)
    }
}
#endif
