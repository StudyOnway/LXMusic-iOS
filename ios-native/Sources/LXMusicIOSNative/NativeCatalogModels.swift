import Foundation

struct CatalogQuery: Hashable, Sendable {
    var page = 1
    var pageSize = 30
    var category = ""
    var sort = "hot"
    /// am 流派歌单分类的本地化流派名（搜索词随分类传入；其他站点与 am 总榜不读取）。
    var genreName = ""
    var offset: Int { (page - 1) * pageSize }
}

struct CatalogCategory: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    var group: String = ""
}

struct CatalogCategoryPage: Sendable {
    var items: [CatalogCategory]
    var hasMore: Bool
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
    case kw, kg, tx, wy, mg, am

    var title: String {
        switch self {
        case .kw: "酷我"
        case .kg: "酷狗"
        case .tx: "QQ 音乐"
        case .wy: "网易云音乐"
        case .mg: "咪咕"
        case .am: "Apple Music"
        }
    }
}

/// 聚合居首并作为默认搜索站点；实际目录操作按 MusicSite 适配。
enum MusicStation: String, Codable, CaseIterable, Sendable {
    case aggregate, kw, kg, tx, wy, mg, am

    var title: String {
        switch self {
        case .kw: "酷我"
        case .kg: "酷狗"
        case .tx: "QQ 音乐"
        case .wy: "网易云音乐"
        case .mg: "咪咕"
        case .am: "Apple Music"
        case .aggregate: "聚合"
        }
    }

    /// 聚合没有独立榜单或歌单目录。
    var isAggregate: Bool { self == .aggregate }

    /// 真实目录站映射（聚合站为 nil——目录操作按 MusicSite 适配，聚合只在检索编排层扇出）。
    var site: MusicSite? { MusicSite(rawValue: rawValue) }

    /// VoiceOver 与可见菜单共用站点名称。
    var switchActionTitle: String { "切换到\(title)" }

    static func choices(includingAggregate: Bool) -> [Self] {
        allCases.filter { includingAggregate || !$0.isAggregate }
    }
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
