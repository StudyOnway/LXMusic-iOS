import Foundation

/// 口令 URL 编码的平台参数表（T15 瘦身版）：只携带"无推导来源"的解析标识符；
/// songmid==key 可推导故不入链（kw/tx/wy），还原侧缺省取 key（catalogItem/BuiltinLyrics/
/// MusicScript 均按 fields["songmid"] ?? key 取值）。接收端不联网也能拼出解析直链所需信息；
/// 播放直链本身不过期不过携带（BR-003）。
private let songEncodedFieldKeys: [MusicSite: [String]] = [
    .kg: ["hash"],
    .tx: ["strMediaMid"],
    .mg: ["copyrightId", "contentId"],
    .am: ["storefront"],
]

/// 歌曲口令链接（FR-010 瘦身版）：`lxmusic://song?site=&key=<平台参数>`。
/// 歌名/歌手只保留在口令纯文本段（percent 编码 CJK 是旧格式长度大头）；
/// 旧格式 URL 含 name/singer 仍可解析（显示名优先 URL 参数，缺失从纯文本回填）。
struct SongTokenLink: Hashable, Sendable {
    let site: MusicSite
    let key: String
    /// 展示名：旧格式取 URL 参数；新格式由 ShareToken.extract 从口令纯文本回填（裸 URL 为空）。
    var name: String
    /// 歌手：同上（新格式从纯文本 "- 歌手" 段回填，可为空）。
    var singer: String
    /// 口令 URL 携带的平台参数（kg hash / tx strMediaMid / mg copyrightId+contentId）。
    var fields: [String: String] = [:]

    private static let kind = "song"

    /// 去重指纹（FR-014：site+kind+key，与 CatalogItem.id 同构）。
    var fingerprint: String { "\(site.rawValue):\(Self.kind):\(key)" }

    /// 从目录条目生成（kind 不符或 key/name 为空返回 nil）。
    init?(item: CatalogItem) {
        guard item.kind == .song, !item.key.isEmpty, !item.title.isEmpty else { return nil }
        site = item.site
        key = item.key
        name = item.title
        singer = item.subtitle
        fields = Self.requiredFields(in: item.fields, site: item.site)
    }

    /// 从 URL scheme / 口令文本解析（FR-012/013；缺 key 或 site 未知返回 nil，AC-018）。
    init?(url: URL) {
        guard url.scheme?.lowercased() == "lxmusic",
              url.host?.lowercased() == Self.kind,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        self.init(queryItems: components.queryItems ?? [])
    }

    /// 固定口令格式（SPEC FR-010 瘦身版，逐字）：歌名/歌手只在纯文本段；无歌手时
    /// 省略 "- 歌手" 段（与专辑格式一样只留 URL 前的单个空格）。
    var text: String {
        guard let link = url?.absoluteString else { return "" }
        let singerSegment = singer.isEmpty ? " " : "- \(singer) "
        return "【落雪音乐】复制打开落雪音乐播放：《\(name)》\(singerSegment)\(link)"
    }

    var url: URL? {
        var components = URLComponents()
        components.scheme = "lxmusic"
        components.host = Self.kind
        var items = [
            URLQueryItem(name: "site", value: site.rawValue),
            URLQueryItem(name: "key", value: key),
        ]
        for field in songEncodedFieldKeys[site] ?? [] {
            if let value = fields[field], !value.isEmpty { items.append(URLQueryItem(name: field, value: value)) }
        }
        components.queryItems = items
        return components.url
    }

    private init?(queryItems: [URLQueryItem]) {
        func value(_ name: String) -> String? {
            guard let value = queryItems.first(where: { $0.name == name })?.value, !value.isEmpty else { return nil }
            return value
        }
        guard let site = value("site").flatMap(MusicSite.init(rawValue:)),
              let key = value("key") else { return nil }
        self.site = site
        self.key = key
        self.name = value("name") ?? ""
        self.singer = value("singer") ?? ""
        let reserved = ["site", "key", "name", "singer"]
        var fields = [String: String]()
        for item in queryItems where !reserved.contains(item.name) {
            if let value = item.value, !value.isEmpty { fields[item.name] = value }
        }
        self.fields = fields
    }

    private static func requiredFields(in source: [String: String], site: MusicSite) -> [String: String] {
        var result = [String: String]()
        for key in songEncodedFieldKeys[site] ?? [] {
            if let value = source[key], !value.isEmpty { result[key] = value }
        }
        return result
    }
}

/// 专辑口令链接（FR-011 瘦身版）：`lxmusic://album?site=&key=`。
/// 专辑名只保留在口令纯文本段；曲目列表由专辑页按 site+key 重新拉取，链接不携带平台参数。
struct AlbumTokenLink: Hashable, Sendable {
    let site: MusicSite
    let key: String
    /// 专辑名：旧格式取 URL 参数；新格式由 ShareToken.extract 从口令纯文本回填（裸 URL 为空）。
    var name: String
    var storefront: String?

    /// 去重指纹（FR-014：site+kind+key，与 CatalogItem.id 同构）。
    var fingerprint: String { "\(site.rawValue):album:\(key)" }

    /// 从目录条目生成（kind 不符或 key/name 为空返回 nil）。
    init?(item: CatalogItem) {
        guard item.kind == .album, !item.key.isEmpty, !item.title.isEmpty else { return nil }
        site = item.site
        key = item.key
        name = item.title
        storefront = item.site == .am ? item.fields["storefront"] : nil
    }

    /// 从 URL scheme / 口令文本解析（缺 key/site 未知返回 nil，AC-018）。
    init?(url: URL) {
        guard url.scheme?.lowercased() == "lxmusic",
              url.host?.lowercased() == "album",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? {
            guard let value = items.first(where: { $0.name == name })?.value, !value.isEmpty else { return nil }
            return value
        }
        guard let site = value("site").flatMap(MusicSite.init(rawValue:)),
              let key = value("key") else { return nil }
        self.site = site
        self.key = key
        self.name = value("name") ?? ""
        self.storefront = site == .am ? value("storefront") : nil
    }

    /// 固定口令格式（SPEC FR-011 瘦身版，逐字）：专辑名只在纯文本段。
    var text: String {
        guard let link = url?.absoluteString else { return "" }
        return "【落雪音乐】复制打开落雪音乐查看专辑：《\(name)》 \(link)"
    }

    var url: URL? {
        var components = URLComponents()
        components.scheme = "lxmusic"
        components.host = "album"
        components.queryItems = [
            URLQueryItem(name: "site", value: site.rawValue),
            URLQueryItem(name: "key", value: key),
        ]
        if let storefront, !storefront.isEmpty {
            components.queryItems?.append(URLQueryItem(name: "storefront", value: storefront))
        }
        return components.url
    }
}

/// 口令命中（FR-013）：剪贴板/URL 检测只产出待确认结果，绝不自动播放或导航（BR-001）。
enum ShareTokenHit: Hashable, Sendable {
    case song(SongTokenLink)
    case album(AlbumTokenLink)
    case stream(MusicStreamShare)

    init?(url: URL) {
        if let song = SongTokenLink(url: url) { self = .song(song) }
        else if let album = AlbumTokenLink(url: url) { self = .album(album) }
        else { return nil }
    }

    /// 去重指纹（FR-014：site+kind+key）。
    var fingerprint: String {
        switch self {
        case .song(let link): return link.fingerprint
        case .album(let link): return link.fingerprint
        case .stream(let link): return link.fingerprint
        }
    }
}

/// 口令文本与提取（FR-010/011/013，含新旧格式兼容）。
enum ShareToken {
    /// 口令链接正则：查询串只取 URL 合法字符，中文标点/汉字后缀天然截断。
    private static let linkPattern = try! NSRegularExpression(
        pattern: #"lxmusic://(?:song|album)\?[A-Za-z0-9\-._~!$&'()*+,;=:@/?%]+"#)

    /// 口令纯文本显示名：链接前的最后一个《...》片段 + 可选 "- 歌手"（歌手可含空格，取到链接前）。
    private static let displayNamePattern = try! NSRegularExpression(
        pattern: #"《([^《》]+)》(?:\s*-\s*(.+?))?\s*$"#)

    /// 从任意文本提取第一条口令链接并解析（无口令或残缺返回 nil，静默忽略 AC-018）。
    /// 新格式 URL 不携带 name/singer：显示名从链接前的口令纯文本（《歌名》- 歌手）回填；
    /// 旧格式 URL 带参数时优先用 URL 值，仅缺失字段回填。
    static func extract(from text: String) -> ShareTokenHit? {
        if let stream = MusicStreamShare.extract(from: text) { return .stream(stream) }
        let whole = NSRange(text.startIndex..., in: text)
        guard let match = linkPattern.firstMatch(in: text, range: whole),
              let range = Range(match.range, in: text),
              let url = URL(string: String(text[range])) else { return nil }
        let prefix = String(text[..<range.lowerBound])
        if var song = SongTokenLink(url: url) {
            let display = displayNames(in: prefix)
            if song.name.isEmpty { song.name = display.name }
            if song.singer.isEmpty, let singer = display.singer { song.singer = singer }
            return .song(song)
        }
        if var album = AlbumTokenLink(url: url) {
            if album.name.isEmpty { album.name = displayNames(in: prefix).name }
            return .album(album)
        }
        return nil
    }

    /// 链接前文本中的最后一个《...》（取最靠近链接处），可跟 "- 歌手" 段。
    private static func displayNames(in prefix: String) -> (name: String, singer: String?) {
        let whole = NSRange(prefix.startIndex..., in: prefix)
        var result = (name: "", singer: nil as String?)
        for match in displayNamePattern.matches(in: prefix, range: whole) {
            guard let nameRange = Range(match.range(at: 1), in: prefix) else { continue }
            result.name = String(prefix[nameRange])
            if match.range(at: 2).location != NSNotFound,
               let singerRange = Range(match.range(at: 2), in: prefix) {
                result.singer = String(prefix[singerRange])
            } else {
                result.singer = nil
            }
        }
        return result
    }
}
