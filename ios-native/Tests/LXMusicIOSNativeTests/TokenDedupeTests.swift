import XCTest
@testable import LXMusicIOSNative

/// 口令去重（FR-014/BR-002；T21 会话内语义）：同一条口令（指纹 site+kind+key）一次 App
/// 会话只提示一次（markPrompted 只写会话内存），App 重启（新 TokenDedupe 实例）后可再次提示；
/// store 参数保留但不再产生拦截效果（用户 2026-11-20 真机复验反馈：持久化"一生一次"
/// 拦截了反复用同一条口令测试，与用户预期不符）；本会话已生成（含自分享）不再免提示
/// （用户 2026-11-20 现场修订：复制自己分享的口令也必须弹确认框）。
final class TokenDedupeTests: XCTestCase {
    private final class InMemoryTokenDedupeStore: TokenDedupeStore {
        private var seen = Set<String>()
        func contains(_ fingerprint: String) -> Bool { seen.contains(fingerprint) }
        func insert(_ fingerprint: String) { seen.insert(fingerprint) }
    }

    private func freshDefaults() throws -> UserDefaults {
        let name = "TokenDedupeTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    /// 不同指纹各自提示，互不影响。
    func testNewFingerprintsEachPrompt() {
        let dedupe = TokenDedupe(store: InMemoryTokenDedupeStore())
        XCTAssertTrue(dedupe.shouldPrompt("kw:song:1"))
        XCTAssertTrue(dedupe.shouldPrompt("tx:album:2"))
    }

    /// T21 核心语义：同实例同指纹弹过一次后本会话不再提示；新实例（App 重启）恢复提示。
    /// （两个实例共享同一 store：旧持久化实现下第二实例不提示，会话内实现下恢复提示。）
    func testPromptedSuppressedOnlyWithinSameInstance() {
        let store = InMemoryTokenDedupeStore()
        var first = TokenDedupe(store: store)
        XCTAssertTrue(first.shouldPrompt("kw:song:1"))
        first.markPrompted("kw:song:1")
        XCTAssertFalse(first.shouldPrompt("kw:song:1"), "同一会话内弹过一次即拦截")
        XCTAssertTrue(first.shouldPrompt("tx:song:1"), "不同指纹不受影响")

        let second = TokenDedupe(store: store)
        XCTAssertTrue(second.shouldPrompt("kw:song:1"), "App 重启（新实例）后同一口令可再次提示")
    }

    /// 用户 2026-11-20 修订：自分享（本会话刚生成）的口令复制回来也必须弹确认框，
    /// generated 集不拦截 shouldPrompt（shouldPrompt 只看会话已提示集）。
    func testGeneratedFingerprintStillPromptsEvenInSameSession() {
        var dedupe = TokenDedupe(store: InMemoryTokenDedupeStore())
        dedupe.markGenerated("kg:album:9")
        XCTAssertTrue(dedupe.shouldPrompt("kg:album:9"), "会话内刚生成的口令不再免提示（自分享修订）")
    }

    /// 「同一口令一次会话只提示一次」保留：generated 后一旦已提示（弹过确认框），本会话内仍被拦截。
    func testGeneratedThenPromptedFingerprintStaysSuppressedInSession() {
        var dedupe = TokenDedupe(store: InMemoryTokenDedupeStore())
        dedupe.markGenerated("wy:song:5")
        dedupe.markPrompted("wy:song:5")
        XCTAssertFalse(dedupe.shouldPrompt("wy:song:5"), "会话内已提示集仍拦截（同会话只提示一次）")
        XCTAssertTrue(dedupe.shouldPrompt("wy:song:7"))
    }

    /// T21：store 参数保留但去重只看会话内存——store 已有的指纹（含真机上旧构建
    /// 持久化残留的旧键/v2 键记录）不得拦截提示。
    func testStoreInputHasNoInterceptionEffect() throws {
        let defaults = try freshDefaults()
        // 模拟真机历史残留：旧键（T18 前构建）+ v2 键（T18 后构建）都已记录该指纹。
        defaults.set(["kw:song:1", "tx:album:2"], forKey: "MusicShareTokenDedupe.prompted")
        let store = UserDefaultsTokenDedupeStore(defaults: defaults)
        store.insert("kw:song:1")
        XCTAssertTrue(store.contains("kw:song:1"), "store 本身照常工作（公共类型保留）")

        let dedupe = TokenDedupe(store: store)
        XCTAssertTrue(dedupe.shouldPrompt("kw:song:1"), "持久化记录不再拦截（会话内语义）")
        XCTAssertTrue(dedupe.shouldPrompt("tx:album:2"), "旧键残留记录同样不拦截")

        var session = dedupe
        session.markPrompted("kw:song:1")
        XCTAssertFalse(session.shouldPrompt("kw:song:1"), "会话内弹过一次仍拦截")
    }
}
