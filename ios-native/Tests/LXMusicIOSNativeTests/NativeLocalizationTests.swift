import XCTest
@testable import LXMusicIOSNative

final class NativeLocalizationTests: XCTestCase {
    func testEverySupportedLanguageHasEveryKey() {
        for language in NativeLanguage.allCases {
            XCTAssertEqual(NativeStrings.missingKeys(for: language), [], "Missing keys for \(language.rawValue)")
        }
    }

    func testLanguageResolution() {
        XCTAssertEqual(NativeLanguage.resolve("zh-CN"), .simplifiedChinese)
        XCTAssertEqual(NativeLanguage.resolve("zh-TW"), .traditionalChinese)
        XCTAssertEqual(NativeLanguage.resolve("en-US"), .english)
        XCTAssertEqual(NativeLanguage.resolve("fr-FR"), .english)
    }

    func testDownloadStateKeysAreTranslated() {
        let expected: [NativeLanguage: [NativeStringKey: String]] = [
            .simplifiedChinese: [
                .downloadStateQueued: "排队中",
                .downloadStateCompleted: "已完成",
                .downloadStateCancelled: "已取消",
            ],
            .traditionalChinese: [
                .downloadStateQueued: "排隊中",
                .downloadStateCompleted: "已完成",
                .downloadStateCancelled: "已取消",
            ],
            .english: [
                .downloadStateQueued: "Queued",
                .downloadStateCompleted: "Completed",
                .downloadStateCancelled: "Cancelled",
            ],
        ]
        for (language, table) in expected {
            let strings = NativeStrings(language: language)
            for (key, value) in table {
                XCTAssertEqual(strings[key], value, "Mismatch for \(key.rawValue) in \(language.rawValue)")
            }
        }
    }
}
