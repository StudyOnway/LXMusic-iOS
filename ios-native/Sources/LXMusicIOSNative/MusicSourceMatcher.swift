import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 自动换源的纯函数匹配器：在候选站点搜索结果里找与原曲同名的候选。
/// 标题 trim/折叠空白/小写归一化后完全相等才算候选；多个候选时优先
/// 歌手（subtitle）相互包含者，否则取首个标题相等的候选；全无则换下一站。
enum MusicSourceMatcher {
    static func normalized(_ text: String) -> String {
        String(text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ").lowercased())
    }

    static func match(_ candidates: [CatalogItem], for item: CatalogItem) -> CatalogItem? {
        let title = normalized(item.title)
        let subtitle = normalized(item.subtitle)
        let titleMatches = candidates.filter { normalized($0.title) == title }
        guard !subtitle.isEmpty else { return titleMatches.first }
        return titleMatches.first { subtitlesOverlap($0.subtitle, subtitle) } ?? titleMatches.first
    }

    private static func subtitlesOverlap(_ lhs: String, _ rhs: String) -> Bool {
        let left = normalized(lhs), right = normalized(rhs)
        guard !left.isEmpty, !right.isEmpty else { return false }
        return left.contains(right) || right.contains(left)
    }
}
