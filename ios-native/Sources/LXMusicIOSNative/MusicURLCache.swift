import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 一条缓存的在线播放直链；直链带时效 token，失效由播放失败自愈路径清掉重取。
struct MusicURLCacheEntry: Codable, Equatable {
    var url: URL
    var savedAt: Date
    /// LX 协议协商档（不是内容测量）；旧条目无此字段，解码为 nil。
    var type: String? = nil
    var sourceID: UUID? = nil
    var sourceIDs: [UUID]? = nil
}

/// 播放链接缓存（UserDefaults JSON，键 music.urlCache.v1）。
/// 条目 key 为 "\(item.id)|\(quality)"（item.id = site:kind:key）。
/// 仅用于在线直链的重复播放加速；本地资料库文件不经过缓存。
struct MusicURLCache {
    static let storageKey = "music.urlCache.v1"
    static let maximumEntries = 512
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func entries() -> [String: MusicURLCacheEntry] {
        guard let data = defaults.data(forKey: Self.storageKey) else { return [:] }
        let entries = (try? JSONDecoder().decode([String: MusicURLCacheEntry].self, from: data)) ?? [:]
        let bounded = Self.bounded(entries)
        // Compact legacy archives once, keeping subsequent playback reads bounded too.
        if bounded.count != entries.count { save(bounded) }
        return bounded
    }

    private func save(_ entries: [String: MusicURLCacheEntry]) {
        guard !entries.isEmpty, let data = try? JSONEncoder().encode(Self.bounded(entries)) else {
            defaults.removeObject(forKey: Self.storageKey)
            return
        }
        defaults.set(data, forKey: Self.storageKey)
    }

    private static func bounded(_ entries: [String: MusicURLCacheEntry]) -> [String: MusicURLCacheEntry] {
        guard entries.count > maximumEntries else { return entries }
        let newest = entries.sorted {
            if $0.value.savedAt != $1.value.savedAt { return $0.value.savedAt > $1.value.savedAt }
            return $0.key < $1.key
        }.prefix(maximumEntries)
        return Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
    }

    private static func key(_ item: CatalogItem, _ quality: String) -> String { "\(item.id)|\(quality)" }

    func entry(for item: CatalogItem, quality: String, sourceIDs: [UUID]? = nil) -> MusicURLCacheEntry? {
        guard let entry = entries()[Self.key(item, quality)] else { return nil }
        if let sourceIDs {
            // A fallback must not permanently occupy a higher tier, or survive a source change.
            guard entry.type == quality, entry.sourceIDs == sourceIDs,
                  let sourceID = entry.sourceID, sourceIDs.contains(sourceID) else { return nil }
        }
        return entry
    }

    func url(for item: CatalogItem, quality: String) -> URL? {
        entry(for: item, quality: quality)?.url
    }

    func store(url: URL, item: CatalogItem, quality: String, type: String? = nil,
               sourceID: UUID? = nil, sourceIDs: [UUID]? = nil) {
        // BR-003/T2：病态/加密直链一律不落缓存（闸门收口在缓存本体，写入口不可绕过）；
        // 正常直链语义不变（同 key 覆盖旧条目）。
        guard MusicLinkValidator.classify(url).isPlayable else { return }
        var entries = entries()
        let key = Self.key(item, quality)
        if let sourceIDs {
            guard type == quality, let sourceID, sourceIDs.contains(sourceID) else {
                entries.removeValue(forKey: key)
                save(entries)
                return
            }
        }
        entries[key] = MusicURLCacheEntry(url: url, savedAt: Date(), type: type,
                                          sourceID: sourceID, sourceIDs: sourceIDs)
        save(entries)
    }

    /// 清除该歌曲全部音质的缓存链接（直链失效自愈入口）。
    func clear(item: CatalogItem) {
        let prefix = "\(item.id)|"
        save(entries().filter { !$0.key.hasPrefix(prefix) })
    }

    static func clearAll(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: storageKey)
    }
}
