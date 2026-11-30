import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LXMusicIOSNative

private func flacHeader(last: Bool = true, sampleRate: UInt64 = 96_000, bits: UInt64 = 24,
                        samples: UInt64 = 960_000) -> Data {
    var bytes = Array("fLaC".utf8) + [UInt8(last ? 0x80 : 0), 0, 0, 34]
    bytes += [0, 16, 16, 0, 0, 0, 0, 0, 0, 0]
    let packed = (sampleRate << 44) | (1 << 41) | ((bits - 1) << 36) | samples
    bytes += (0..<8).reversed().map { UInt8(truncatingIfNeeded: packed >> ($0 * 8)) }
    bytes += Array(repeating: 0, count: 16)
    return Data(bytes)
}

private final class StreamingMetadataProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=0-65535")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
        XCTAssertLessThanOrEqual(request.timeoutInterval, 8)
        let path = request.url!.path
        if path == "/waiting" { return }
        var body = flacHeader()
        var headers = ["Content-Length": "2000042"]
        var status = 200
        if path == "/partial" {
            status = 206
            headers = ["Content-Range": "bytes 0-41/2000042", "Content-Length": "42"]
        } else if path == "/wrong-range" {
            status = 206
            headers = ["Content-Range": "bytes 10-51/2000042", "Content-Length": "42"]
        } else if path == "/html" {
            body = Data("<html>expired URL</html>".utf8)
            headers = ["Content-Length": String(body.count)]
        } else if path == "/error" {
            status = 403
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if path == "/ignored-range" {
            body.append(Data(repeating: 0, count: 128 * 1024))
            client?.urlProtocol(self, didLoad: body)
            // Deliberately never finish: prefixOnly must return and cancel at its limit.
        } else {
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

final class StreamingAudioMetadataTests: XCTestCase {
    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StreamingMetadataProtocol.self]
        return URLSession(configuration: config)
    }

    func testFLACReadsExactParametersAndAudioAverageWithoutContainerOverhead() {
        let info = StreamingAudioMetadata.parse(flacHeader(), totalBytes: 2_000_042)
        XCTAssertEqual(info.codec, "FLAC")
        XCTAssertEqual(info.fileBytes, 2_000_042)
        XCTAssertEqual(info.sampleRate, 96_000)
        XCTAssertEqual(info.bitDepth, 24)
        XCTAssertEqual(info.channels, 2)
        XCTAssertEqual(info.estimatedBitRate, 1_600_000)
        XCTAssertEqual(info.bitDepthSource, "FLAC STREAMINFO 流头")
        XCTAssertEqual(info.bitRateSource, "FLAC 音频区大小 ÷ STREAMINFO 时长")
        var padded = flacHeader(last: false)
        padded.append(contentsOf: [0x81, 0, 0, 10] + Array(repeating: 0, count: 10))
        XCTAssertEqual(StreamingAudioMetadata.parse(padded, totalBytes: 2_000_056).estimatedBitRate, 1_600_000)
    }

    func testFLACLargeMetadataAndUnknownDurationDoNotInventAudioAverage() {
        var largeCover = flacHeader(last: false)
        largeCover.append(contentsOf: [0x86, 1, 0, 0])
        let info = StreamingAudioMetadata.parse(largeCover, totalBytes: 2_000_000)
        XCTAssertEqual(info.bitDepth, 24)
        XCTAssertEqual(info.estimatedBitRate, 1_600_000)
        XCTAssertTrue(info.bitRateSource?.contains("含容器元数据") == true)
        let noDuration = StreamingAudioMetadata.parse(flacHeader(samples: 0), totalBytes: 2_000_000)
        XCTAssertEqual(noDuration.bitDepth, 24)
        XCTAssertNil(noDuration.estimatedBitRate)
        XCTAssertNil(StreamingAudioMetadata.parse(flacHeader(), totalBytes: nil).estimatedBitRate)
        XCTAssertNil(StreamingAudioMetadata.parse(flacHeader(), totalBytes: nil).fileBytes)
        XCTAssertNil(StreamingAudioMetadata.parse(flacHeader(), totalBytes: 42).estimatedBitRate)
        let playerDuration = StreamingAudioMetadata.parse(flacHeader(samples: 0), totalBytes: 2_000_042, duration: 10)
        XCTAssertEqual(playerDuration.estimatedBitRate, 1_600_000)
        XCTAssertEqual(playerDuration.bitRateSource, "FLAC 音频区大小 ÷ 播放器时长")
        for type: UInt8 in [0xff, 0x80] {
            var malformed = flacHeader(last: false)
            malformed.append(contentsOf: [type, 0, 0, 0])
            let parsed = StreamingAudioMetadata.parse(malformed, totalBytes: 2_000_000)
            XCTAssertEqual(parsed.bitDepth, 24)
            XCTAssertNil(parsed.estimatedBitRate)
        }
    }

    func testTruncatedInvalidAndHostileHeadersNeverYieldBitDepth() {
        let valid = flacHeader()
        for count in 0..<valid.count {
            XCTAssertNil(StreamingAudioMetadata.parse(valid.prefix(count), totalBytes: 2_000_000).bitDepth)
        }
        XCTAssertNil(StreamingAudioMetadata.parse(flacHeader(sampleRate: 0), totalBytes: nil).sampleRate)
        XCTAssertNil(StreamingAudioMetadata.parse(flacHeader(bits: 2), totalBytes: nil).bitDepth)
        for text in ["<html>expired</html>", "{\"error\":\"expired\"}", "#EXTM3U\n#EXTINF:10\na.ts"] {
            XCTAssertEqual(StreamingAudioMetadata.parse(Data(text.utf8), totalBytes: 1000, duration: 10), .init())
        }
        let hugeID3 = Data([73, 68, 51, 4, 0, 0, 127, 127, 127, 127])
        XCTAssertNil(StreamingAudioMetadata.parse(hugeID3, totalBytes: nil).bitDepth)
    }

    func testCompressedFallbackOnlyEstimatesFileAverageAndNeverBitDepth() {
        let info = StreamingAudioMetadata.parse(Data("ID31234567".utf8), totalBytes: 4_000_000, duration: 100)
        XCTAssertEqual(info.estimatedBitRate, 320_000)
        XCTAssertEqual(info.bitRateSource, "文件大小 ÷ 时长（含容器元数据）")
        XCTAssertNil(info.bitDepth)
        for duration in [0.0, -1, .nan, .infinity] {
            XCTAssertNil(StreamingAudioMetadata.parse(Data("ID3".utf8), totalBytes: 1000, duration: duration).estimatedBitRate)
        }
    }

    func testHTTPRangeTotalIsNotThePartialContentLength() throws {
        func response(_ headers: [String: String], status: Int = 206) -> HTTPURLResponse {
            HTTPURLResponse(url: URL(string: "https://audio.example/song")!, statusCode: status,
                            httpVersion: nil, headerFields: headers)!
        }
        XCTAssertEqual(try StreamingAudioMetadata.totalBytes(response(["Content-Range": "bytes 0-41/2000042", "Content-Length": "42"]), received: 42), 2_000_042)
        XCTAssertNil(try StreamingAudioMetadata.totalBytes(response(["Content-Range": "bytes 0-41/*"]), received: 42))
        for headers in [["Content-Length": "42"], ["Content-Range": "bytes 1-42/1000"],
                        ["Content-Range": "bytes 0-42/42"], ["Content-Range": "bytes 0-41/1000", "Content-Length": "41"],
                        ["Content-Range": "bytes 0-100/1000"], ["Content-Range": "bytes 0-41/1000", "Content-Encoding": "gzip"]] {
            XCTAssertThrowsError(try StreamingAudioMetadata.totalBytes(response(headers), received: 42))
        }
        XCTAssertEqual(try StreamingAudioMetadata.totalBytes(response(["Content-Length": "1000"], status: 200), received: 42), 1000)
        XCTAssertNil(try StreamingAudioMetadata.totalBytes(response([:], status: 200), received: 42))
    }

    func testProbeSupportsPartialResponseAndServerIgnoringRangeWithoutWaitingForEOF() async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        for path in ["partial", "ignored-range"] {
            let info = try await StreamingAudioMetadata.inspect(url: URL(string: "https://audio.example/\(path)")!, session: session)
            XCTAssertEqual(info.sampleRate, 96_000)
            XCTAssertEqual(info.bitDepth, 24)
            XCTAssertEqual(info.estimatedBitRate, 1_600_000)
            XCTAssertEqual(info.fileBytes, 2_000_042)
        }
        let html = try await StreamingAudioMetadata.inspect(url: URL(string: "https://audio.example/html")!, duration: 10, session: session)
        XCTAssertEqual(html, .init())
        for path in ["wrong-range", "error"] {
            do { _ = try await StreamingAudioMetadata.inspect(url: URL(string: "https://audio.example/\(path)")!, session: session); XCTFail() }
            catch { XCTAssertTrue(error is MusicScriptError) }
        }
    }

    func testProbeCancellationDoesNotWaitForTimeout() async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        let task = Task { try await StreamingAudioMetadata.inspect(url: URL(string: "https://audio.example/waiting")!, session: session) }
        try await Task.sleep(nanoseconds: 30_000_000)
        task.cancel()
        do { _ = try await task.value; XCTFail() }
        catch { XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled) }
    }

    func testWAVPCMAndExtensibleValidBitsAndFloatStorageAreDistinguished() {
        func wave(tag: UInt16, bits: UInt16, validBits: UInt16? = nil, subtype: UInt32 = 1) -> Data {
            func little<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
                (0..<MemoryLayout<T>.size).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
            }
            let align = UInt16(2 * ((Int(bits) + 7) / 8)), size: UInt32 = validBits == nil ? 16 : 40
            var bytes = Array("RIFF".utf8) + little(UInt32(4 + 8 + size + 8 + 100_000)) + Array("WAVEfmt ".utf8) + little(size)
            bytes += little(tag) + little(UInt16(2)) + little(UInt32(48_000)) + little(UInt32(48_000) * UInt32(align))
            bytes += little(align) + little(bits)
            if let validBits {
                bytes += little(UInt16(22)) + little(validBits) + little(UInt32(3)) + little(subtype)
                bytes += [0, 0, 16, 0, 128, 0, 0, 170, 0, 56, 155, 113]
            }
            bytes += Array("data".utf8) + little(UInt32(100_000))
            return Data(bytes)
        }
        let pcm = StreamingAudioMetadata.parse(wave(tag: 1, bits: 24), totalBytes: nil)
        XCTAssertEqual(pcm.bitDepth, 24)
        XCTAssertEqual(pcm.estimatedBitRate, 2_304_000)
        let extensible = StreamingAudioMetadata.parse(wave(tag: 0xfffe, bits: 32, validBits: 24), totalBytes: nil)
        XCTAssertEqual(extensible.bitDepth, 24)
        XCTAssertEqual(extensible.estimatedBitRate, 3_072_000)
        let floating = StreamingAudioMetadata.parse(wave(tag: 3, bits: 32), totalBytes: nil)
        XCTAssertEqual(floating.bitDepth, 32)
        XCTAssertTrue(floating.bitDepthSource?.contains("存储精度") == true)
        XCTAssertNil(StreamingAudioMetadata.parse(wave(tag: 6, bits: 8), totalBytes: nil).bitDepth)
        XCTAssertNil(StreamingAudioMetadata.parse(wave(tag: 0xfffe, bits: 16, validBits: 24), totalBytes: nil).bitDepth)
        XCTAssertNil(StreamingAudioMetadata.parse(wave(tag: 0xfffe, bits: 32, validBits: 24, subtype: 6), totalBytes: nil).bitDepth)
    }

    // MARK: - T9 守卫分流：文件头启发式适用于完整来源（本地文件、远程直链），
    // 流式通道代理 URL（lx-stream://）指向持续增长中的文件 → 跳过。

    func testHeaderInspectionRoutingDistinguishesFileHTTPSAndChannelProxyURLs() {
        XCTAssertTrue(StreamingAudioMetadata.headerInspectionApplies(to: URL(fileURLWithPath: "/tmp/song.flac")))
        XCTAssertTrue(StreamingAudioMetadata.headerInspectionApplies(to: URL(string: "https://audio.example/song.flac")!))
        XCTAssertFalse(StreamingAudioMetadata.headerInspectionApplies(
            to: URL(string: "lx-stream://1F3A9C2E-1111-2222-3333-444455556666/media")!))
    }
}
