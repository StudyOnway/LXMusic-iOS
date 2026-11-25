import Foundation
import XCTest
@testable import LXMusicIOSNative

final class CatalogQQSigningTests: XCTestCase {
    func testSignatureMatchesUpstreamAlgorithmVectors() {
        XCTAssertEqual(CatalogQQSigning.sign(Data("".utf8)), "zzcf0e03e5gx4qeiq5cfgdyqwu7sdqfsb5fro3aa45053")
        XCTAssertEqual(CatalogQQSigning.sign(Data("abc".utf8)), "zzc163db6e8l6noj1uu5ylcp8kabaw6rnxos4b998e04e")
        XCTAssertEqual(CatalogQQSigning.sign(Data("{\"query\":\"周杰伦 + C++\"}".utf8)), "zzc1965a468mdn8gbnemqbgnz6nyosoaaikqya92263de")
        XCTAssertEqual(CatalogQQSigning.sha1(Data("abc".utf8)).map { String(format: "%02x", $0) }.joined(), "a9993e364706816aba3e25717850c26c9cd0d89d")
    }
}
