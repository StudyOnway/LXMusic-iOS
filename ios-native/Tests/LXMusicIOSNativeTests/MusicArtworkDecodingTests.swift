#if canImport(UIKit)
import XCTest
import UIKit
@testable import LXMusicIOSNative

@MainActor
final class MusicArtworkDecodingTests: XCTestCase {
    func testLargeArtworkIsDownsampledBeforeCaching() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        let context = try XCTUnwrap(CGContext(data: nil, width: 4096, height: 64, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = UIImage(cgImage: try XCTUnwrap(context.makeImage()))
        let bytes = try XCTUnwrap(image.pngData())
        try bytes.write(to: file)
        let decoded = try XCTUnwrap(MusicDecodedArtwork.decode(file, maxPixelSize: 4096))
        let thumbnail = try XCTUnwrap(decoded.image.cgImage)
        XCTAssertLessThanOrEqual(thumbnail.width, 1024)
        XCTAssertLessThanOrEqual(thumbnail.height, 1024)
        XCTAssertEqual(decoded.cost, thumbnail.bytesPerRow * thumbnail.height)
        XCTAssertLessThan(decoded.cost, 4096 * 64 * 4)
        let downloaded = try XCTUnwrap(MusicDecodedArtwork.decode(bytes, maxPixelSize: 1024))
        XCTAssertEqual(downloaded.image.size, decoded.image.size)
    }

    func testInvalidArtworkIsNotDecoded() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("not an image".utf8).write(to: file)
        XCTAssertNil(MusicDecodedArtwork.decode(file, maxPixelSize: 256))
    }
}
#endif
