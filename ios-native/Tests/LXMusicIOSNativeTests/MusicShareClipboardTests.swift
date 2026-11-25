import XCTest
@testable import LXMusicIOSNative

/// 剪贴板口令检测纯逻辑（T2/T15/T18）：文本→待确认命中只产出"待确认"（BR-001 绝不自动播放）、
/// 去重过滤（BR-002 已提示持久化不再提示；会话内已生成——含自分享——不再免提示，
/// 用户 2026-11-20 现场修订）、确认框新文案（显示解析结果）、
/// 显示名提取（纯文本回填/URL 优先）、条目还原（songmid=key 推导）与延迟重读编排状态机。
final class MusicShareClipboardTests: XCTestCase {
    // MARK: fixtures

    private final class InMemoryTokenDedupeStore: TokenDedupeStore {
        private var seen = Set<String>()
        func contains(_ fingerprint: String) -> Bool { seen.contains(fingerprint) }
        func insert(_ fingerprint: String) { seen.insert(fingerprint) }
    }

    private func songItem(key: String = "6005", fields: [String: String] = ["songmid": "6005"]) -> CatalogItem {
        CatalogItem(site: .kw, kind: .song, key: key, title: "晴天", subtitle: "周杰伦", fields: fields)
    }

    private func albumItem(key: String = "18885") -> CatalogItem {
        CatalogItem(site: .wy, kind: .album, key: key, title: "叶惠美", subtitle: "周杰伦")
    }

    private func songTokenText(_ item: CatalogItem) throws -> String {
        try XCTUnwrap(SongTokenLink(item: item)?.text, "歌曲口令生成失败")
    }

    private func albumTokenText(_ item: CatalogItem) throws -> String {
        try XCTUnwrap(AlbumTokenLink(item: item)?.text, "专辑口令生成失败")
    }

    // MARK: 检测→待确认命中（BR-001：只产出待确认，绝不直接给"执行"结果）

    func testNonTokenTextYieldsNoHit() {
        let dedupe = TokenDedupe(store: InMemoryTokenDedupeStore())
        XCTAssertNil(MusicShareClipboard.pendingHit(from: "随便聊聊的一句话", dedupe: dedupe))
        XCTAssertNil(MusicShareClipboard.pendingHit(from: "", dedupe: dedupe))
    }

    func testBrokenTokenYieldsNoHit() {
        let dedupe = TokenDedupe(store: InMemoryTokenDedupeStore())
        // 缺 key 的残缺口令（AC-018 静默忽略）
        XCTAssertNil(MusicShareClipboard.pendingHit(from: "lxmusic://song?site=kw&name=晴天", dedupe: dedupe))
    }

    func testSongTokenTextYieldsPendingSongHitWithCatalogIdentifyingFingerprint() throws {
        let item = songItem()
        let dedupe = TokenDedupe(store: InMemoryTokenDedupeStore())
        let hit = try XCTUnwrap(MusicShareClipboard.pendingHit(from: songTokenText(item), dedupe: dedupe))
        guard case .song(let link) = hit else { return XCTFail("应为歌曲命中") }
        XCTAssertEqual(link.site, .kw)
        XCTAssertEqual(link.key, "6005")
        XCTAssertEqual(link.name, "晴天", "瘦身口令的显示名应从口令纯文本回填")
        XCTAssertEqual(link.singer, "周杰伦")
        XCTAssertEqual(hit.fingerprint, item.id, "指纹与 CatalogItem.id 同构")
    }

    func testAlbumTokenTextYieldsPendingAlbumHit() throws {
        let dedupe = TokenDedupe(store: InMemoryTokenDedupeStore())
        let hit = try XCTUnwrap(MusicShareClipboard.pendingHit(from: albumTokenText(albumItem()), dedupe: dedupe))
        guard case .album(let link) = hit else { return XCTFail("应为专辑命中") }
        XCTAssertEqual(link.site, .wy)
        XCTAssertEqual(link.key, "18885")
        XCTAssertEqual(link.name, "叶惠美")
    }

    // MARK: 去重过滤（BR-002；重读得到的同一条口令也走这里的过滤，不重复弹）

    func testPromptedTokenNeverPromptsAgain() throws {
        let item = songItem()
        var dedupe = TokenDedupe(store: InMemoryTokenDedupeStore())
        let hit = try XCTUnwrap(MusicShareClipboard.pendingHit(from: songTokenText(item), dedupe: dedupe))
        dedupe.markPrompted(hit.fingerprint)
        XCTAssertNil(try MusicShareClipboard.pendingHit(from: songTokenText(item), dedupe: dedupe),
                     "已提示过的口令不再产出待确认命中")
    }

    /// 用户 2026-11-20 修订：自分享（本会话刚生成）的口令也必须产出待确认命中并弹框；
    /// 「同一口令只提示一次」仍由已提示集保证。
    func testSessionGeneratedTokenStillPrompts() throws {
        var dedupe = TokenDedupe(store: InMemoryTokenDedupeStore())
        dedupe.markGenerated("kw:song:6005")
        XCTAssertNotNil(try MusicShareClipboard.pendingHit(from: songTokenText(songItem()), dedupe: dedupe),
                        "自分享口令不再被会话生成集拦截（必须弹框）")
        // 已提示过仍不重复弹
        dedupe.markPrompted("kw:song:6005")
        XCTAssertNil(try MusicShareClipboard.pendingHit(from: songTokenText(songItem()), dedupe: dedupe),
                     "同一口令只提示一次：已提示集持久化语义保留")
        // 其他口令不受影响
        XCTAssertNotNil(try MusicShareClipboard.pendingHit(from: songTokenText(songItem(key: "6006")), dedupe: dedupe))
    }

    // MARK: 确认框文案（T15：显示解析结果；按钮统一"确定"，执行仍只在确认后——BR-001）

    func testSongConfirmationMessageShowsParsedSongNameAndSinger() throws {
        let dedupe = TokenDedupe(store: InMemoryTokenDedupeStore())
        let hit = try XCTUnwrap(MusicShareClipboard.pendingHit(from: songTokenText(songItem()), dedupe: dedupe))
        XCTAssertEqual(MusicShareClipboard.confirmationMessage(for: hit),
                       "检测到外部分享的歌曲《晴天》- 周杰伦")
    }

    func testSongConfirmationMessageOmitsMissingSinger() throws {
        let item = CatalogItem(site: .kw, kind: .song, key: "6005", title: "晴天")
        let dedupe = TokenDedupe(store: InMemoryTokenDedupeStore())
        let hit = try XCTUnwrap(MusicShareClipboard.pendingHit(from: songTokenText(item), dedupe: dedupe))
        XCTAssertEqual(MusicShareClipboard.confirmationMessage(for: hit),
                       "检测到外部分享的歌曲《晴天》")
    }

    func testAlbumConfirmationMessageShowsAlbumNameOnly() throws {
        let dedupe = TokenDedupe(store: InMemoryTokenDedupeStore())
        let hit = try XCTUnwrap(MusicShareClipboard.pendingHit(from: albumTokenText(albumItem()), dedupe: dedupe))
        XCTAssertEqual(MusicShareClipboard.confirmationMessage(for: hit), "检测到外部分享的专辑《叶惠美》")
        let message = MusicShareClipboard.confirmationMessage(for: hit)
        XCTAssertFalse(message.contains("周杰伦"), "专辑确认框不显示艺人")
    }

    func testConfirmationActionTitleIsConfirmForBothKinds() throws {
        let dedupe = TokenDedupe(store: InMemoryTokenDedupeStore())
        let songHit = try XCTUnwrap(MusicShareClipboard.pendingHit(from: songTokenText(songItem()), dedupe: dedupe))
        let albumHit = try XCTUnwrap(MusicShareClipboard.pendingHit(from: albumTokenText(albumItem()), dedupe: dedupe))
        XCTAssertEqual(MusicShareClipboard.confirmationActionTitle(for: songHit), "确定")
        XCTAssertEqual(MusicShareClipboard.confirmationActionTitle(for: albumHit), "确定")
    }

    // MARK: 显示名提取（纯文本回填 / URL 优先——旧格式兼容）

    func testDisplayNameExtractedFromPlainTextOfSlimToken() throws {
        let dedupe = TokenDedupe(store: InMemoryTokenDedupeStore())
        let text = "朋友分享：【落雪音乐】复制打开落雪音乐播放：《晴天》- 周杰伦 lxmusic://song?site=kw&key=6005"
        let hit = try XCTUnwrap(MusicShareClipboard.pendingHit(from: text, dedupe: dedupe))
        guard case .song(let link) = hit else { return XCTFail("应为歌曲命中") }
        XCTAssertEqual(link.name, "晴天")
        XCTAssertEqual(link.singer, "周杰伦")
        XCTAssertEqual(MusicShareClipboard.confirmationMessage(for: hit),
                       "检测到外部分享的歌曲《晴天》- 周杰伦")
    }

    func testDisplayNamePrefersURLParamsFromLegacyToken() throws {
        let dedupe = TokenDedupe(store: InMemoryTokenDedupeStore())
        let text = "【改过的前缀：《备用名》- 备用歌手】lxmusic://song?site=kw&key=6005&name=%E6%99%B4%E5%A4%A9&singer=%E5%91%A8%E6%9D%B0%E4%BC%A6"
        let hit = try XCTUnwrap(MusicShareClipboard.pendingHit(from: text, dedupe: dedupe))
        guard case .song(let link) = hit else { return XCTFail("旧口令应可解析") }
        XCTAssertEqual(link.name, "晴天", "旧格式 URL name 参数优先")
        XCTAssertEqual(link.singer, "周杰伦")
    }

    // MARK: 条目还原（确认后的路由输入：歌曲交给既有 play 流程，专辑打开详情页）

    func testSongLinkRestoresCatalogItemWithDerivedSongmidForPlayback() throws {
        let item = songItem(fields: ["songmid": "6005"])
        let link = try XCTUnwrap(SongTokenLink(item: item))
        // 走真实检测链（含纯文本显示名回填）解析
        let dedupe = TokenDedupe(store: InMemoryTokenDedupeStore())
        let hit = try XCTUnwrap(MusicShareClipboard.pendingHit(from: link.text, dedupe: dedupe))
        guard case .song(let decoded) = hit else { return XCTFail("应为歌曲命中") }
        let restored = decoded.catalogItem
        XCTAssertEqual(restored.site, .kw)
        XCTAssertEqual(restored.kind, .song)
        XCTAssertEqual(restored.key, "6005")
        XCTAssertEqual(restored.title, "晴天")
        XCTAssertEqual(restored.subtitle, "周杰伦")
        XCTAssertEqual(restored.fields, ["songmid": "6005"], "songmid 缺省取 key，随还原条目走既有解析链")
        XCTAssertEqual(restored.id, item.id)
    }

    func testSongLinkRestoresKgHashAndDerivesSongmid() throws {
        let item = CatalogItem(site: .kg, kind: .song, key: "KGkey", title: "歌", subtitle: "手",
                               fields: ["hash": "KGhash", "songmid": "audio9"])
        let link = try XCTUnwrap(SongTokenLink(item: item))
        let dedupe = TokenDedupe(store: InMemoryTokenDedupeStore())
        let hit = try XCTUnwrap(MusicShareClipboard.pendingHit(from: link.text, dedupe: dedupe))
        guard case .song(let decoded) = hit else { return XCTFail("应为歌曲命中") }
        let restored = decoded.catalogItem
        XCTAssertEqual(restored.fields, ["hash": "KGhash", "songmid": "KGkey"],
                       "hash 随链接还原；songmid 缺省取 key")
    }

    func testAlbumLinkRestoresAlbumCatalogItemForDetailPage() throws {
        let item = albumItem()
        let link = try XCTUnwrap(AlbumTokenLink(item: item))
        let dedupe = TokenDedupe(store: InMemoryTokenDedupeStore())
        let hit = try XCTUnwrap(MusicShareClipboard.pendingHit(from: link.text, dedupe: dedupe))
        guard case .album(let decoded) = hit else { return XCTFail("应为专辑命中") }
        let restored = decoded.catalogItem
        XCTAssertEqual(restored.site, .wy)
        XCTAssertEqual(restored.kind, .album)
        XCTAssertEqual(restored.key, "18885")
        XCTAssertEqual(restored.title, "叶惠美", "专辑名从口令纯文本回填")
        XCTAssertEqual(restored.id, item.id)
    }

    // MARK: 延迟重读编排（T15 真机修复的可注入状态机；App 侧 Task.sleep runner 在
    // UIKit 块内，仅交叉编译验证）

    /// 未命中后按固定延迟（约 0.9s 与 2s）各安排一次重读。
    func testRereadDelaysAreFixedAt09sAnd2s() async {
        await MainActor.run {
            XCTAssertEqual(PasteboardRereadCoordinator.delaysNanoseconds, [900_000_000, 2_000_000_000])
        }
    }

    func testScheduleArrangesOneRereadPerDelayAndRunsIt() async {
        await MainActor.run {
            var recorded: [(delay: UInt64, work: @MainActor () -> Void)] = []
            let coordinator = PasteboardRereadCoordinator { delay, work in recorded.append((delay, work)) }
            var fired = 0
            coordinator.schedule { fired += 1 }
            XCTAssertEqual(recorded.count, 2, "未命中后应安排两次延迟重读")
            for entry in recorded { entry.work() }
            XCTAssertEqual(fired, 2, "批次仍有效时重读应触发")
        }
    }

    /// 命中（或场景变化）作废批次后，旧延迟任务唤醒不得再触发（BR-002 不重复弹的前提）。
    func testCancelPendingInvalidatesScheduledRereads() async {
        await MainActor.run {
            var recorded: [@MainActor () -> Void] = []
            let coordinator = PasteboardRereadCoordinator { _, work in recorded.append(work) }
            var fired = 0
            coordinator.schedule { fired += 1 }
            coordinator.cancelPending()
            for work in recorded { work() }
            XCTAssertEqual(fired, 0, "作废后的旧重读不得再触发")
        }
    }

    /// 场景再次变化 → 新批次：旧批次重读作废（不堆积），新批次照常触发。
    func testReschedulingInvalidatesPreviousBatch() async {
        await MainActor.run {
            var recorded: [@MainActor () -> Void] = []
            let coordinator = PasteboardRereadCoordinator { _, work in recorded.append(work) }
            var first = 0
            var second = 0
            coordinator.schedule { first += 1 }
            let staleCount = recorded.count
            coordinator.schedule { second += 1 }
            XCTAssertEqual(recorded.count, staleCount + 2, "新批次应重新安排两次重读")
            for work in recorded { work() }
            XCTAssertEqual(first, 0, "旧批次重读应作废")
            XCTAssertEqual(second, 2)
        }
    }
}
