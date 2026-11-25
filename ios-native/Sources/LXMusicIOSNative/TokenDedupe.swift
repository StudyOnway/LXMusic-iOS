import Foundation

/// 口令去重的存储后端抽象（FR-014 历史设计）；T21 起去重改为会话内存内语义，
/// 生产构造点不再使用持久化实现，协议保留以兼容单测注入与类型引用。
protocol TokenDedupeStore: AnyObject {
    func contains(_ fingerprint: String) -> Bool
    func insert(_ fingerprint: String)
}

/// UserDefaults 实现（T18：存储键带版本后缀 v2，旧键整体作废）。
/// T21 起不再被 TokenDedupe 默认使用（去重只看会话内存）；保留公共类型避免连锁改动。
final class UserDefaultsTokenDedupeStore: TokenDedupeStore {
    private let defaults: UserDefaults
    /// v2：旧键 "MusicShareTokenDedupe.prompted"（无版本后缀）作废，不再读取/改写。
    private static let storageKey = "MusicShareTokenDedupe.prompted.v2"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func contains(_ fingerprint: String) -> Bool {
        defaults.stringArray(forKey: Self.storageKey)?.contains(fingerprint) ?? false
    }

    func insert(_ fingerprint: String) {
        var prompted = defaults.stringArray(forKey: Self.storageKey) ?? []
        guard !prompted.contains(fingerprint) else { return }
        prompted.append(fingerprint)
        defaults.set(prompted, forKey: Self.storageKey)
    }
}

/// 口令去重（FR-014/BR-002；T21 修订）：同一条口令（指纹 site+kind+key）一次 App 会话只提示一次；
/// 已提示记录只存会话内存——App 重启（新 TokenDedupe 实例）后同一口令可再次提示
/// （用户 2026-11-20 真机复验反馈：持久化"一生一次"拦截了反复用同一条口令测试，与用户预期不符）。
/// shouldPrompt 只看会话已提示集；本会话刚生成的口令（含自分享）不再免提示
/// （用户 2026-11-20 现场修订：复制自己分享的口令也必须弹框）。
struct TokenDedupe {
    /// 会话内已提示过的口令指纹（shouldPrompt 的唯一依据；新实例即清零）。
    private var sessionPrompted = Set<String>()
    /// 会话内已生成的口令指纹（保留记录但不再拦截 shouldPrompt；MusicAlbumShare 仍调用 markGenerated）。
    private var sessionGenerated = Set<String>()

    /// store 参数保留以兼容既有构造点与单测注入（MusicAppView 默认构造 `TokenDedupe()`）；
    /// T21 起去重只看会话内存集，传入的 store（含其中的持久化已提示记录）不产生任何拦截效果。
    init(store: any TokenDedupeStore? = nil) { _ = store }

    /// 确认框是否应当弹出：只看本会话已提示集（本会话从未提示过即提示）。
    func shouldPrompt(_ fingerprint: String) -> Bool {
        !sessionPrompted.contains(fingerprint)
    }

    /// 用户看到过确认框后记录（仅写会话内存；App 重启后同一口令可再次提示）。
    mutating func markPrompted(_ fingerprint: String) { sessionPrompted.insert(fingerprint) }

    /// 本会话刚生成/复制过的口令（保留 API 与会话内记录；自分享修订后不再免提示）。
    mutating func markGenerated(_ fingerprint: String) { sessionGenerated.insert(fingerprint) }
}
