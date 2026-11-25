import XCTest
import Foundation
import LXUserApiEngine
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
@testable import LXMusicIOSNative

/// T1 utils.zlib 计算核心向量锁定：语义 = 桌面版 node zlib.inflate/deflate（带 zlib 头的 zlib 流）。
/// 向量文件 zlib-vector.json 由 node zlib.deflateSync 生成（桌面版同语义源），inflate 方向跨实现锁定；
/// LXUserApiEngine.mm 桥与 preload 包装共用这里的同一 C 实现（Linux host 单测可直接驱动）。
final class UserApiZlibTests: XCTestCase {
    private struct Vector {
        let text: String
        let deflateHex: String
    }

    private func vector() throws -> Vector {
        let url = try fixture("Fixtures/userapi/zlib-vector.json")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: String]
        return Vector(text: object["text"]!, deflateHex: object["deflateHex"]!)
    }

    private func fixture(_ relative: String) throws -> URL {
        let url = Bundle.module.bundleURL.appendingPathComponent(relative)
        return try XCTUnwrap(FileManager.default.fileExists(atPath: url.path) ? url : nil, "missing fixture \(relative)")
    }

    private func data(hex: String) -> Data {
        var bytes = [UInt8]()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return Data(bytes)
    }

    private static func zlibInflate(_ input: Data) throws -> Data {
        var out: UnsafeMutablePointer<UInt8>?
        var outLength: Int64 = 0
        let status = input.withUnsafeBytes { buffer in
            LXUserApiZlibInflate(buffer.baseAddress?.assumingMemoryBound(to: UInt8.self), Int64(buffer.count), &out, &outLength)
        }
        guard status == 0, let pointer = out else { throw MusicScriptError("inflate failed: status \(status)") }
        defer { free(pointer) }
        return Data(bytes: pointer, count: Int(outLength))
    }

    private static func zlibDeflate(_ input: Data) throws -> Data {
        var out: UnsafeMutablePointer<UInt8>?
        var outLength: Int64 = 0
        let status = input.withUnsafeBytes { buffer in
            LXUserApiZlibDeflate(buffer.baseAddress?.assumingMemoryBound(to: UInt8.self), Int64(buffer.count), &out, &outLength)
        }
        guard status == 0, let pointer = out else { throw MusicScriptError("deflate failed: status \(status)") }
        defer { free(pointer) }
        return Data(bytes: pointer, count: Int(outLength))
    }

    // 桌面版向量：node zlib.deflateSync 的产物可被本实现 inflate 还原（跨实现语义一致）。
    func testInflateDesktopVectorMatchesText() throws {
        let vector = try vector()
        let restored = try Self.zlibInflate(data(hex: vector.deflateHex))
        XCTAssertEqual(String(decoding: restored, as: UTF8.self), vector.text)
    }

    // deflate→inflate round-trip；deflate 输出带 zlib 包裹头（0x78，raw 变体没有）。
    func testDeflateRoundTripAndZlibHeader() throws {
        let payload = Data("round trip 中文 — \(Array(repeating: "abc", count: 500).joined()).".utf8)
        let compressed = try Self.zlibDeflate(payload)
        XCTAssertEqual(compressed.first, 0x78)
        XCTAssertEqual(try Self.zlibInflate(compressed), payload)
    }

    // 空输入 deflate 合法流；空 Uint8Array 输出与失败 null 可区分。
    func testDeflateEmptyProducesValidStream() throws {
        let empty = try Self.zlibDeflate(Data())
        XCTAssertFalse(empty.isEmpty) // zlib 头 + adler32：至少 8 字节
        XCTAssertTrue(try Self.zlibInflate(empty).isEmpty)
    }

    // 非法流按失败处理（桥回 null，preload 转 Promise reject）。
    func testInflateRejectsGarbage() throws {
        var out: UnsafeMutablePointer<UInt8>?
        var outLength: Int64 = 0
        XCTAssertNotEqual(LXUserApiZlibInflate([0x00, 0x01, 0x02], 3, &out, &outLength), 0)
        XCTAssertNil(out)
    }

    func testInflateRejectsOutputAboveLimit() throws {
        let compressed = try Self.zlibDeflate(Data(repeating: 0, count: 64 * 1024 * 1024 + 1))
        var out: UnsafeMutablePointer<UInt8>?
        var outLength: Int64 = 0
        let status = compressed.withUnsafeBytes { buffer in
            LXUserApiZlibInflate(buffer.baseAddress?.assumingMemoryBound(to: UInt8.self), Int64(buffer.count), &out, &outLength)
        }
        XCTAssertEqual(status, -3)
        XCTAssertNil(out)
        XCTAssertEqual(outLength, 0)
    }
}
