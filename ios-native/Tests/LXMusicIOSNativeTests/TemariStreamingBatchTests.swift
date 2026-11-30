import Foundation
import XCTest
@testable import LXMusicIOSNative

final class TemariStreamingBatchTests: XCTestCase {
    private func syntheticTemplate() throws -> TemariTemplate {
        try TemariTemplate(json: JSONSerialization.data(withJSONObject: [
            "ctx": Data(repeating: 0, count: 0x8000).base64EncodedString(),
            "state": Data(repeating: 0, count: 0x2000).base64EncodedString(),
        ]))
    }

    // Deterministic ciphertext-like samples: aligned, unaligned and empty
    // lengths so every native path (aligned prefix, preserved tail) is hit.
    private func syntheticSamples(count: Int) -> [Data] {
        var seed: UInt64 = 0x5EED_1234_ABCD_0001
        func nextByte() -> UInt8 {
            seed ^= seed << 13
            seed ^= seed >> 7
            seed ^= seed << 17
            return UInt8(truncatingIfNeeded: seed)
        }
        return (0..<count).map { index in
            let size = index == 0 ? 0 : 1 + Int(nextByte() % 48) * 16 + Int(nextByte() % 16)
            return Data((0..<size).map { _ in nextByte() })
        }
    }

    func testStreamAndParallelBatchMatchPerSampleDecryptionByteForByte() throws {
        let template = try syntheticTemplate()
        let samples = syntheticSamples(count: 24)
        let perSample = try samples.map { try template.decrypt($0) }

        let batched = try template.decryptBatch(samples)
        XCTAssertEqual(batched, perSample)

        let stream = try template.makeStream(batchSize: 4)
        for sample in samples { try stream.submit(sample) }
        stream.finish()
        var streamed: [Data] = []
        while let plain = try stream.next() { streamed.append(plain) }
        XCTAssertEqual(streamed, perSample)
        XCTAssertNil(try stream.next(), "Drained stream must report closed")
    }

    func testStreamInterleavedSubmitReceiveKeepsSubmissionOrder() throws {
        let template = try syntheticTemplate()
        let samples = syntheticSamples(count: 8)
        let perSample = try samples.map { try template.decrypt($0) }

        let stream = try template.makeStream(batchSize: 2)
        var streamed: [Data] = []
        for sample in samples {
            try stream.submit(sample)
            if let plain = try stream.next() { streamed.append(plain) }
        }
        stream.finish()
        while let plain = try stream.next() { streamed.append(plain) }
        XCTAssertEqual(streamed, perSample)
    }

    func testBatchAndStreamRejectOversizedSamples() throws {
        let template = try syntheticTemplate()
        let oversized = Data(repeating: 0, count: 31 * 1024 * 1024 + 1)
        XCTAssertThrowsError(try template.decryptBatch([oversized])) {
            XCTAssertEqual($0 as? TemariError, .invalidSample)
        }
        let stream = try template.makeStream(batchSize: 1)
        XCTAssertThrowsError(try stream.submit(oversized)) {
            XCTAssertEqual($0 as? TemariError, .invalidSample)
        }
    }
}
