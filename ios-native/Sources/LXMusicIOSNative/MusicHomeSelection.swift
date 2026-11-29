import Foundation

/// 首页标签（排行／歌单）；rawValue 与 `@AppStorage("music.homeTab")` 的标签值一致。
enum MusicHomeTab: String, Sendable {
    case board, playlist

    /// 该标签上次停留站点的持久化键，与 `music.homeTab` 并列。
    var siteKey: String {
        switch self {
        case .board: "music.homeBoardSite"
        case .playlist: "music.homePlaylistSite"
        }
    }
}

/// FR-004：首页「排行／歌单」各自记住上次停留的站点；首次、缺键或记录无效时回落酷我。
/// 只依赖 Foundation，存储经 `defaults` 注入（主机测试用独立 suite）。
enum MusicHomeSelection {
    static func site(for tab: MusicHomeTab, in defaults: UserDefaults = .standard) -> MusicSite {
        defaults.string(forKey: tab.siteKey).flatMap(MusicSite.init(rawValue:)) ?? .kw
    }

    static func setSite(_ site: MusicSite, for tab: MusicHomeTab, in defaults: UserDefaults = .standard) {
        defaults.set(site.rawValue, forKey: tab.siteKey)
    }
}
