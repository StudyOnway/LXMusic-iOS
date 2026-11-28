import Foundation

/// 只规范化书写差异，版本标记、标点和艺人身份不能凭同名推断。
struct CatalogSearchIdentity: Hashable {
    private let parts: [String]

    init(_ item: CatalogItem) {
        let title = Self.normalized(item.title)
        let artist = Self.normalized(item.subtitle)
        let unknownArtists: Set<String> = ["", "未知", "未知歌手", "未知艺人", "unknown", "unknown artist", "群星", "various artists"]
        guard [.song, .album].contains(item.kind), !title.isEmpty, !unknownArtists.contains(artist) else {
            parts = [item.id]
            return
        }
        parts = [item.kind.rawValue, title, artist]
            + ["version", "versionName", "contentRating"].map { Self.normalized(item.fields[$0] ?? "") }
    }

    private static func normalized(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
