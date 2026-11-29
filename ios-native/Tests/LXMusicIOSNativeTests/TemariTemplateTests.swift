import Foundation
import LXTemari
import XCTest
@testable import LXMusicIOSNative

final class TemariTemplateTests: XCTestCase {
    private func templateJSON() throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "ctx": Data(repeating: 0, count: 0x8000).base64EncodedString(),
            "state": Data(repeating: 0, count: 0x2000).base64EncodedString(),
        ])
    }

    func testRejectsMalformedAndTruncatedTemplates() throws {
        for json in [Data(), Data("{}".utf8), Data("[]".utf8), Data("{\"ctx\":\"AA==\",\"state\":\"AA==\"}".utf8)] {
            XCTAssertThrowsError(try TemariTemplate(json: json)) {
                XCTAssertEqual($0 as? TemariError, .invalidTemplate)
            }
        }
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: templateJSON()) as? [String: Any])
        for bad in [true, "not-hex", ["nested": "object"], "0x10000000000000000"] as [Any] {
            fields["rdx"] = bad
            XCTAssertThrowsError(try TemariTemplate(json: JSONSerialization.data(withJSONObject: fields)))
        }
    }

    func testNativeHandleLifecycleAndUnalignedTail() throws {
        for _ in 0..<32 {
            let template = try TemariTemplate(json: templateJSON())
            XCTAssertEqual(try template.decrypt(Data()), Data())
            let tail = Data(0..<15)
            XCTAssertEqual(try template.decrypt(tail), tail)
            let sample = Data(repeating: 0x42, count: 33)
            let plain = try template.decrypt(sample)
            XCTAssertEqual(plain.count, sample.count)
            XCTAssertEqual(plain.last, sample.last)
            XCTAssertEqual(plain, try template.decrypt(sample), "State must reset for each sample")
        }
    }

    func testCBridgeRejectsMissingPointersAndSmallOutput() throws {
        XCTAssertNil(lx_temari_create(nil, 0))
        XCTAssertEqual(lx_temari_decrypt(nil, nil, 16, nil, 0), 0)
        lx_temari_destroy(nil)
        let json = try templateJSON()
        let handle = try XCTUnwrap(json.withUnsafeBytes {
            lx_temari_create($0.bindMemory(to: UInt8.self).baseAddress, $0.count)
        })
        defer { lx_temari_destroy(handle) }
        let input = [UInt8](repeating: 0, count: 16)
        var output = [UInt8](repeating: 0xAB, count: 15)
        XCTAssertEqual(lx_temari_decrypt(handle, input, input.count, &output, output.count), 0)
        XCTAssertEqual(output, [UInt8](repeating: 0xAB, count: 15))
    }
}
