import Foundation

public enum NativeLanguage: String, Codable, CaseIterable, Sendable {
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case english = "en"

    public static func resolve(_ identifier: String) -> NativeLanguage {
        let value = identifier.lowercased()
        if value.hasPrefix("zh-hant") || value.hasPrefix("zh-tw") || value.hasPrefix("zh-hk") {
            return .traditionalChinese
        }
        if value.hasPrefix("zh") { return .simplifiedChinese }
        return .english
    }
}
