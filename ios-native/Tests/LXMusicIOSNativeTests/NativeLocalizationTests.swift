import XCTest
@testable import LXMusicIOSNative

final class NativeLocalizationTests: XCTestCase {
    func testLanguageResolution() {
        XCTAssertEqual(NativeLanguage.resolve("zh-CN"), .simplifiedChinese)
        XCTAssertEqual(NativeLanguage.resolve("zh-TW"), .traditionalChinese)
        XCTAssertEqual(NativeLanguage.resolve("en-US"), .english)
        XCTAssertEqual(NativeLanguage.resolve("fr-FR"), .english)
    }
}
