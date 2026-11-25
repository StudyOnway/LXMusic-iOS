import Foundation

struct CatalogQuery: Hashable, Sendable {
    var page = 1
    var pageSize = 30
    var category = ""
    var sort = "hot"
    var offset: Int { (page - 1) * pageSize }
}

struct CatalogCategory: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    var group: String = ""
}

struct CatalogPage: Sendable {
    var items: [CatalogItem]
    var total: Int?
    var hasMore: Bool
}

struct CatalogRowsPage {
    var rows: [CatalogRow]
    var total: Int?
    var hasMore: Bool

    init(_ rows: [CatalogRow], query: CatalogQuery = .init(), total: Int? = nil, hasMore: Bool? = nil) {
        self.rows = rows
        self.total = total
        self.hasMore = hasMore ?? total.map { query.offset + rows.count < $0 } ?? (rows.count >= query.pageSize)
    }

    static func slice(_ rows: [CatalogRow], query: CatalogQuery) -> Self {
        Self(Array(rows.dropFirst(query.offset).prefix(query.pageSize)), query: query, total: rows.count)
    }
}

enum MusicSite: String, Codable, CaseIterable, Sendable {
    case kw, kg, tx, wy, mg

    var title: String {
        switch self {
        case .kw: "酷我"
        case .kg: "酷狗"
        case .tx: "QQ 音乐"
        case .wy: "网易云音乐"
        case .mg: "咪咕"
        }
    }
}

/// 站点列表（聚合居六站之首并作为默认搜索站点，FR-021 用户 2026-11-22 指令）：
/// 站点切换菜单、默认站点与搜索页形态共用本模型。
/// 聚合不是目录站点——NativeCatalog/CatalogItem/BuiltinLyrics 等仍按 MusicSite（五站）适配；
/// 聚合检索由 AggregateSearchModel 按站点扇出（结构上不含榜单/歌单等浏览面，AC-024）。
/// rawValue 不变：已持久化 music.defaultSite 旧值由 MusicPreferences 首启一次性迁移为聚合。
enum MusicStation: String, Codable, CaseIterable, Sendable {
    case aggregate, kw, kg, tx, wy, mg

    var title: String {
        switch self {
        case .kw: "酷我"
        case .kg: "酷狗"
        case .tx: "QQ 音乐"
        case .wy: "网易云音乐"
        case .mg: "咪咕"
        case .aggregate: "聚合"
        }
    }

    /// 聚合站进入即聚合检索页（无单站热搜/结果类别选择）；真实目录站保持单站检索形态（AC-021）。
    var isAggregate: Bool { self == .aggregate }

    /// 真实目录站映射（聚合站为 nil——目录操作按 MusicSite 适配，聚合只在检索编排层扇出）。
    var site: MusicSite? { MusicSite(rawValue: rawValue) }

    /// VoiceOver 命名切换动作朗读名（与可见菜单同源覆盖六站，FR-021；MusicStationPicker 两通道共用）。
    var switchActionTitle: String { "切换到\(title)" }
}

enum CatalogKind: String, Codable, CaseIterable, Sendable {
    case song, album, artist, board, playlist
    var title: String {
        switch self {
        case .song: "歌曲"
        case .album: "专辑"
        case .artist: "艺人"
        case .board: "榜单"
        case .playlist: "歌单"
        }
    }
}

struct CatalogItem: Identifiable, Hashable, Codable, Sendable {
    let site: MusicSite
    let kind: CatalogKind
    let key: String
    let title: String
    var subtitle: String = ""
    var album: String = ""
    var artwork: URL? = nil
    var fields: [String: String] = [:]
    var id: String { "\(site.rawValue):\(kind.rawValue):\(key)" }
}
