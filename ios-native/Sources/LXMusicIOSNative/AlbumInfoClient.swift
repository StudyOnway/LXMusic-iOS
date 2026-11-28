import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: 出版年份宽松解析（T9，纯函数，Linux 可测）

/// 专辑发行年份的宽松解析（BR-005：取不到返回 nil，不显示该片段）：
/// - 完整日期字符串（"2003-07-31"/"2003-07-31 00:00:00"/"2003年7月31日"…）取首个
///   19xx/20xx 四位年份；
/// - 纯数字按 Unix 时间戳解释（毫秒先除以 1000，UTC 换算避免时区越年），秒/毫秒
///   都要求落在 1973 年起的合理量级，换算出的年份必须在 1900–2099；
/// - 四位数年份本身（1900–2099）直接接受；其余（空串、垃圾文本、越界数字）返回 nil。
enum MusicAlbumYear {
    /// 合理年份窗口：字符串年份与时间戳换算结果都必须落在其中。
    private static let validYears = 1900...2099
    private static let yearPattern = try! NSRegularExpression(pattern: #"19\d{2}|20\d{2}"#)
    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    static func parse(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value = Int64(text) {
            switch value {
            case 1000...9999:
                return validYears.contains(Int(value)) ? String(value) : nil
            // 秒时间戳（9-10 位，1973 起）；毫秒时间戳（11-13 位）。更小/更大的数字按垃圾丢弃。
            case 100_000_000...9_999_999_999:
                return fromSeconds(value)
            case 100_000_000_000...9_999_999_999_999:
                return fromSeconds(value / 1000)
            default:
                return nil
            }
        }
        guard let match = yearPattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        return String(text[range])
    }

    private static func fromSeconds(_ seconds: Int64) -> String? {
        let year = utc.component(.year, from: Date(timeIntervalSince1970: TimeInterval(seconds)))
        return validYears.contains(year) ? String(year) : nil
    }
}

// MARK: 专辑最高音质推导（T9，纯函数，Linux 可测）

/// 专辑最高音质徽标：曲目 CatalogItem.fields["types"] 是 catalogQualities 写入的
/// LX 协议 types JSON（全站目录解析统一只产生 128k/320k/flac/flac24bit 四档），
/// 等级序与 MusicQuality.values（下载/播放音质设置）一致，取全站统一最简方案。
/// 逐曲取档后取整张最高档；任何曲目缺档只影响自身，整张全部取不到返回 nil（不显示徽标）。
enum MusicAlbumQuality {
    private static let ranks = ["128k": 0, "320k": 1, "flac": 2, "flac24bit": 3]

    /// 单曲 fields → 最高档名；无 types/形状不对/无认识的档位返回 nil。
    static func highest(in fields: [String: String]) -> String? {
        guard let json = fields["types"],
              let entries = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]] else { return nil }
        var best: (rank: Int, name: String)?
        for entry in entries {
            guard let name = entry["type"] as? String, let rank = ranks[name] else { continue }
            if best == nil || rank > best!.rank { best = (rank, name) }
        }
        return best?.name
    }

    /// 整张曲目 → 全专辑最高档；全部取不到返回 nil。
    static func highest(across tracks: [CatalogItem]) -> String? {
        var best: (rank: Int, name: String)?
        for track in tracks {
            guard let name = highest(in: track.fields), let rank = ranks[name] else { continue }
            if best == nil || rank > best!.rank { best = (rank, name) }
        }
        return best?.name
    }
}

// MARK: 专辑详情年份客户端（T9，BR-005 尽力而为）

/// 年份结果短期缓存（进程内）：成功与失败都存（失败存空串哨兵），避免反复开合
/// 专辑页重复请求失败接口；容量与 TTL 对齐 NativeCatalog 的结果缓存约定。
private actor AlbumYearCache {
    private var entries: [String: (date: Date, year: String)] = [:]

    /// nil = 未命中；空串 = 已缓存的失败；其余 = 年份。
    func cached(_ key: String, ttl: TimeInterval) -> String? {
        guard let entry = entries[key], Date().timeIntervalSince(entry.date) < ttl else { return nil }
        return entry.year
    }

    func save(_ key: String, _ year: String?) {
        entries[key] = (Date(), year ?? "")
        if entries.count > 40, let oldest = entries.min(by: { $0.value.date < $1.value.date }) {
            entries[oldest.key] = nil
        }
    }
}

/// 逐站专辑详情接口取发行年份（QQ/酷狗/酷我/网易；咪咕范围外恒 nil，SPEC 明确）。
/// 传输复用 BuiltinLyrics/NativeCatalog 的 URLSession 模式（注入便于测试）；
/// 专辑页打开时后台取一次，任何失败静默降级为 nil，绝不阻塞页面（BR-005）。
struct AlbumInfoClient: Sendable {
    private let catalog: NativeCatalog

    init(transport: @escaping NativeCatalog.Transport = { try await URLSession.shared.data(for: $0) }) {
        self.catalog = NativeCatalog(transport: transport)
    }

    static let ttl: TimeInterval = 300
    private static let cache = AlbumYearCache()

    func publishYear(site: MusicSite, key: String) async -> String? {
        guard site != .mg, !key.isEmpty, !key.hasPrefix("local:") else { return nil }
        let cacheKey = "\(site.rawValue):\(key)"
        if let cached = await Self.cache.cached(cacheKey, ttl: Self.ttl) {
            return cached.isEmpty ? nil : cached
        }
        let year: String?
        do { year = try await fetch(site: site, key: key) } catch { year = nil }
        await Self.cache.save(cacheKey, year)
        return year
    }

    /// 各站专辑详情端点与年份字段路径（T9 实现期 2026-11-20 实测均可用）：
    /// tx `v8/fcg-bin/fcg_v8_album_info_cp.fcg?albummid=` → `data.aDate`（"2003-07-31"）；
    /// kg `mobiles.kugou.com/api/v3/album/info?albumid=` → `data.publishtime`（"2003-07-31 00:00:00"）；
    /// kw `search.kuwo.cn/r.s?stype=albuminfo&albumid=` → `pub`（"2003-07-31"）；
    /// wy `music.163.com/api/v1/album/{id}` → `album.publishTime`（毫秒时间戳）。
    private func fetch(site: MusicSite, key: String) async throws -> String? {
        switch site {
        case .tx:
            let row = try await catalog.get("https://c.y.qq.com/v8/fcg-bin/fcg_v8_album_info_cp.fcg",
                ["albummid": key, "format": "json"], referer: "https://y.qq.com/")
            try row.check("code", equals: "0")
            return MusicAlbumYear.parse(row.text("data.aDate"))
        case .kg:
            let row = try await catalog.get("https://mobiles.kugou.com/api/v3/album/info", ["albumid": key])
            try row.check("status", equals: "1")
            return MusicAlbumYear.parse(row.text("data.publishtime"))
        case .kw:
            let row = try await catalog.get("https://search.kuwo.cn/r.s",
                ["stype": "albuminfo", "albumid": key, "pn": "0", "rn": "1", "mobi": "1", "encoding": "utf8", "rformat": "json"])
            return MusicAlbumYear.parse(row.text("pub"))
        case .wy:
            guard let id = Int64(key), id > 0 else { return nil }
            let row = try await catalog.get("https://music.163.com/api/v1/album/\(id)", [:],
                referer: "https://music.163.com/", headers: [
                    "origin": "https://music.163.com",
                    "User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/60.0.3112.90 Safari/537.36"
                ])
            try row.check("code", equals: "200")
            return MusicAlbumYear.parse(row.text("album.publishTime"))
        case .mg:
            return nil
        case .am:
            let item = try await catalog.detail(CatalogItem(site: .am, kind: .album, key: key, title: ""))
            return MusicAlbumYear.parse(item.fields["publishTime"] ?? "")
        }
    }
}
