import Foundation

/// 下载附加媒体（T7：封面/歌词）的文件名推导（纯逻辑，离线可测，沿用 MusicQueueMutation
/// 模式）：名字由 item.id 百分号编码稳定推导，写入端与读取端无需查库即可对齐；完整文件名
/// （含扩展名）持久化在 Entry.artworkFile/lyricFile，读取端据此拼 Covers/Lyrics 目录定位。
enum MusicLibraryMedia {
    static let coversDirectory = "Covers"
    static let lyricsDirectory = "Lyrics"

    /// id → 文件名主干：字母数字之外全部百分号编码（路径分隔符随之转义），空 id 回退
    /// "cover"（与 MusicAlbumStore 既有封面缓存命名同一规则）。
    static func baseName(for id: String) -> String {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        return encoded.isEmpty ? "cover" : encoded
    }

    /// 封面文件名：主干 + 抓取方按 Content-Type 推断出的扩展名。
    static func artworkName(for item: CatalogItem, fileExtension: String) -> String {
        "\(baseName(for: item.id)).\(fileExtension)"
    }

    /// 歌词文件名：主干 + .lrc（歌词链路返回的都是 LRC 系文本，纯文本同存此格式）。
    static func lyricName(for item: CatalogItem) -> String {
        "\(baseName(for: item.id)).lrc"
    }
}
