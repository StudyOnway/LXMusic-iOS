import XCTest
@testable import LXMusicIOSNative

final class AppleMusicPreparationTests: XCTestCase, @unchecked Sendable {
    private static func u32(_ value: Int) -> Data { Data((0..<4).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
    private static func box(_ type: String, _ body: Data) -> Data { u32(body.count + 8) + Data(type.utf8) + body }
    private static func full(_ type: String, _ body: Data, flags: Int = 0) -> Data { box(type, u32(flags) + body) }
    private static func fields(_ size: Int, _ fields: [Int: Int]) -> Data {
        var data = Data(repeating: 0, count: size)
        for (offset, value) in fields { data.replaceSubrange(offset..<(offset + 4), with: u32(value)) }
        return data
    }
    static func fixture() -> (manifest: Data, media: Data, payload: Data) {
        let mvhd = box("mvhd", fields(100, [12: 1000]))
        let tkhd = box("tkhd", fields(84, [12: 1]))
        let mdhd = box("mdhd", fields(24, [12: 48000]))
        let hdlr = box("hdlr", fields(8, [:]) + Data("soun".utf8) + fields(12, [:]))
        let sinf = box("sinf", box("frma", Data("mp4a".utf8)) + box("schi", box("tenc", fields(8, [:]))))
        let enca = box("enca", fields(28, [16: (2 << 16) | 16, 24: 48000 << 16]) + sinf)
        let stsd = full("stsd", u32(1) + enca)
        let minf = box("minf", box("stbl", stsd))
        let trex = full("trex", u32(1) + u32(1) + u32(1024) + u32(16) + u32(0))
        let moov = box("moov", mvhd + box("trak", tkhd + box("mdia", mdhd + hdlr + minf)) + box("mvex", trex))
        let initialization = box("ftyp", Data("M4A ".utf8) + u32(0) + Data("M4A isom".utf8)) + moov
        let tfhd = full("tfhd", u32(1), flags: 0x020000)
        func moof(_ offset: Int) -> Data {
            box("moof", full("mfhd", u32(1)) + box("traf", tfhd + full("trun", u32(1) + u32(offset) + u32(1024) + u32(16), flags: 0x301)))
        }
        let payload = Data(0..<16), fragment = moof(moof(0).count + 8) + box("mdat", payload)
        let manifest = """
        #EXTM3U
        #EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://itunes.apple.com/test",KEYFORMAT="com.apple.streamingkeydelivery"
        #EXT-X-MAP:URI="audio.mp4",BYTERANGE="\(initialization.count)@0"
        #EXTINF:1,
        #EXT-X-BYTERANGE:\(fragment.count)@\(initialization.count)
        audio.mp4
        #EXT-X-ENDLIST
        """
        return (Data(manifest.utf8), initialization + fragment, payload)
    }

    func testPreparationBuildsFlatMP4WithCorrectOffsetsAndPayload() async throws {
        let fixture = Self.fixture(), destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        try await AppleMusicPreparation.prepare(url: URL(string: "https://media.example/list.m3u8")!, quality: "320k", destination: destination,
            load: { _, range, _ in range.map { Data(fixture.media[$0]) } ?? fixture.manifest },
            makeDecryptor: { _ in { Data($0.map { $0 ^ 0xff }) } })
        let data = try Data(contentsOf: destination)
        let top = AppleMusicMP4.Box(type: "root", start: 0, body: 0, end: data.count)
        let boxes = try AppleMusicMP4.children(data, top)
        XCTAssertEqual(boxes.map(\.type), ["ftyp", "moov", "mdat"])
        let mdat = try XCTUnwrap(boxes.last)
        XCTAssertEqual(Data(data[mdat.body..<mdat.end]), Data(fixture.payload.map { $0 ^ 0xff }))
        let stco = try XCTUnwrap(AppleMusicMP4.find(data, boxes[1], "stco").first)
        XCTAssertEqual(try AppleMusicMP4.integer(data, stco.body + 8), mdat.body)
        XCTAssertTrue(try AppleMusicMP4.find(data, boxes[1], "enca").isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathExtension("samples").path))
    }

    func testTemplateFailureLeavesNoOutputOrSamples() async throws {
        let fixture = Self.fixture(), destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try await AppleMusicPreparation.prepare(url: URL(string: "https://media.example/list.m3u8")!, quality: "320k", destination: destination,
                load: { _, range, _ in range.map { Data(fixture.media[$0]) } ?? fixture.manifest },
                makeDecryptor: { _ in throw TemariError.invalidTemplate })
            XCTFail()
        } catch { XCTAssertEqual(error as? TemariError, .invalidTemplate) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathExtension("samples").path))
    }

    func testMalformedRangesAndBoxesAreRejected() throws {
        for input in ["1@9223372036854775807", "-1@0", "1@-1", "0@0", "100@", "1@2@3"] {
            XCTAssertThrowsError(try AppleMusicHLS.byteRange(input, next: nil, limit: 100))
        }
        XCTAssertThrowsError(try AppleMusicMP4.box(Data([0,0,0,1,109,100,97,116]), 0))
        XCTAssertThrowsError(try AppleMusicMP4.box(Self.u32(100) + Data("mdat".utf8), 0))
        let fixture = Self.fixture(), url = URL(string: "https://media.example/list.m3u8")!
        let manifest = String(decoding: fixture.manifest, as: UTF8.self)
        XCTAssertThrowsError(try AppleMusicHLS(text: manifest.replacingOccurrences(of: "#EXT-X-ENDLIST", with: ""), url: url))
        XCTAssertThrowsError(try AppleMusicHLS(text: manifest.replacingOccurrences(of: "METHOD=SAMPLE-AES", with: "METHOD=AES-128"), url: url))
        XCTAssertThrowsError(try AppleMusicHLS(text: manifest.replacingOccurrences(of: "URI=\"audio.mp4\"", with: "URI=\"other.mp4\""), url: url))
    }

    func testMasterVariantUsesCodecAndSubsamplesKeepClearBytes() throws {
        let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=99999,CODECS=\"mp4a.40.2\"\naac.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=100,CODECS=\"alac\"\nalac.m3u8"
        XCTAssertEqual(try AppleMusicHLS.variant(master, url: URL(string: "https://media.example/master")!, quality: "flac")?.lastPathComponent, "alac.m3u8")
        let sample = AppleMusicMP4.Sample(offset: 0, size: 6, duration: 1, description: 1, subsamples: [(2, 2)])
        let result = try AppleMusicMP4.decrypt(Data([0,1,2,3,4,5]), sample: sample, using: { Data($0.map { $0 + 10 }) })
        XCTAssertEqual(result, Data([0,1,12,13,4,5]))
        XCTAssertThrowsError(try AppleMusicMP4.decrypt(Data([0,1,2,3,4,5]), sample: sample, using: { _ in Data() }))
    }
}
