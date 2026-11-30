import XCTest
@testable import LXMusicIOSNative

/// switchSource 端到端（am-crosssite-play T4：FR-006/FR-007、AC-008/AC-009）：
/// 桩目录（search 闭包录制站点与查询词）＋桩脚本引擎（ScriptTestHost＋真实 MusicScriptStore
/// 池轮换/降档链/负缓存记录）驱动 MusicCrossSiteSwitcher 完整跨站换源链：
/// am 池穷尽（无提示）→按站序跨站→剥括注命中 CN 站→静默解析出声→队列条目替换；
/// 穷尽场景恰一次终态播报载荷；负缓存（条目,音源）请求计数断言。
/// 落地接线（urlCache/pendingQueue 替换/landPlayback/reportPlaybackError）位于 UIKit 门控的
/// MusicSession（Linux 不编译），此处按 Outcome 契约镜像：landed = 队列替换＋出声且零播报，
/// exhausted = 恰一次终态播报（report sink 仅由此接线，生产路径零变化）。
@MainActor
final class MusicCrossSiteSwitcherTests: XCTestCase {
    /// reportPlaybackError 镜像 sink：仅接线 Outcome 契约规定的终态播报，不另设系统 announcer seam。
    private var announcements: [String] = []
    private func report(_ message: String) { announcements.append(message) }

    private func location() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("store.json")
    }
    private func script(_ name: String) throws -> MusicScript {
        try MusicScript.preview(Data("/* @name \(name) */\nlx.on()".utf8), origin: "test.js")
    }
    private func tier(of request: MusicScriptWire.Object) -> String {
        ((request["data"] as! MusicScriptWire.Object)["info"] as! MusicScriptWire.Object)["type"] as! String
    }
    /// 两源 am 会话（池首 = T1 注入形态 am 源，声明 [320k,flac,hires]；池次 [320k,flac]，
    /// 额外声明跨站站点（默认 kg）——跨站候选按条目站点路由到声明站点的源，与生产多站源形态一致）。
    private func amPoolStore(crossSite: String = "kg") async throws -> (store: MusicScriptStore, hosts: [ScriptTestHost], pool: [MusicScript]) {
        var hosts = [ScriptTestHost]()
        var declared = [["320k", "flac", "hires"], ["320k", "flac"]]
        let crossCapability: MusicScriptWire.Object = ["actions": ["musicUrl"], "qualitys": ["flac", "320k"], "type": "music"]
        let store = MusicScriptStore(file: try location()) {
            let host = ScriptTestHost()
            host.site = "am"; host.actions = ["musicUrl"]
            host.qualities = declared.removeFirst()
            if !hosts.isEmpty { host.extraSites = [crossSite: crossCapability] }   // 池次源额外声明跨站站点
            hosts.append(host); return host
        }
        let pool = try [script("矅芒音源"), script("星轨音源")]
        for source in pool { try await store.enable(source) }
        return (store, hosts, pool)
    }
    /// am 原条目：版本括注（Deluxe）需剥除后才能与 CN 站录音室版同名匹配。
    private var original: CatalogItem {
        CatalogItem(site: .am, kind: .song, key: "536115195", title: "晴天 (Deluxe)", subtitle: "周杰伦",
                    fields: ["songmid": "536115195", "storefront": "tw", "interval": "03:12"])
    }
    /// am 条目在 am 声明源上的穷尽档链请求计数：S1 hires→flac→320k（3 次）→ S2 flac→320k（2 次）。

    // MARK: AC-009 主链

    /// am 池穷尽（真实档链轮换，零播报）→ kw 候选版本类别不符跳过 → kg 剥括注命中 CN 站，
    /// 由声明 kg 的池次源一次命中 → 负缓存按（条目,音源）作用域放行新候选 → 静默解析出声
    /// → 队列条目替换；恢复预算恰一次消费。
    func testAMPoolExhaustionThenCrossSiteLandsSilentlyAndReplacesQueueEntry() async throws {
        let (store, hosts, pool) = try await amPoolStore()
        let cache = MusicSourceNegativeCache()
        var asked = [0, 0]
        hosts[0].sent = { [hosts] _, request in
            asked[0] += 1   // 仅参与 am 条目初始档链（kw/kg 条目非其声明站点，发送前被拒零请求）
            hosts[0].event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "HTTP 500"])
        }
        hosts[1].sent = { [self, hosts] _, request in
            asked[1] += 1
            if asked[1] <= 2 {   // am 条目：S2 档链穷尽（flac→320k）
                hosts[1].event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "HTTP 500"])
            } else {             // kg 跨站候选：S2 一次命中（站点匹配源）
                hosts[1].reply(request, value: "https://media.example/cn.flac", type: self.tier(of: request), site: "kg")
            }
        }
        let kwCandidate = CatalogItem(site: .kw, kind: .song, key: "kw-1", title: "晴天 (Live版)", subtitle: "周杰伦",
                                      fields: ["interval": "03:12"])
        let kgCandidate = CatalogItem(site: .kg, kind: .song, key: "kg-2", title: "晴天", subtitle: "周杰伦",
                                      fields: ["interval": "03:12"])
        var searches = [(site: MusicSite, query: String)]()
        let queue = [CatalogItem(site: .kg, kind: .song, key: "other", title: "其他"), original]
        let originalError: Error
        do {
            _ = try await store.musicURLInfo(for: original, quality: "hires", negativeCache: cache)
            XCTFail("am 池应穷尽"); return
        } catch { originalError = error }
        XCTAssertEqual(asked, [3, 2])            // 池穷尽档链计数（与既有池序契约一致）
        XCTAssertTrue(announcements.isEmpty)     // am 池穷尽无提示
        var switcher = MusicCrossSiteSwitcher(recovery: MusicPlaybackRecovery())
        let outcome = await switcher.run(
            for: original, quality: "hires", originalError: originalError, sites: MusicSite.allCases,
            search: { query, site in
                searches.append((site, query))
                switch site {
                case .kw: return [kwCandidate]   // 版本类别不符（Live vs 录音室）→ 不匹配
                case .kg: return [kgCandidate]   // 剥括注后同名 → 命中 CN 站
                default: return []
                }
            },
            resolve: { matched, quality in
                try await store.musicURLInfo(for: matched, quality: quality, negativeCache: cache)
            },
            autoSwitchSource: { true }, playbackRequested: { true }, pendingQueue: { queue })
        guard case .landed(let matched, let resolved, let slot) = outcome else { return XCTFail("应命中: \(outcome)") }
        XCTAssertEqual(matched, kgCandidate)
        XCTAssertEqual(slot, 1)                  // 队列条目替换定位（原 am 条目所在槽位）
        XCTAssertEqual(resolved.url.absoluteString, "https://media.example/cn.flac")
        XCTAssertEqual(resolved.source.id, pool[1].id)
        XCTAssertEqual(searches.map(\.site), [.kw, .kg])                     // 按站序、跳过自身站（am）
        XCTAssertEqual(searches.map(\.query), ["晴天 周杰伦", "晴天 周杰伦"]) // 查询词剥版本括注＋艺人串
        XCTAssertTrue(announcements.isEmpty)     // 静默解析出声：landed 零播报
        // 队列条目替换（MusicSession 接线契约：pendingQueue[slot] = matched，其余条目原样）
        var replaced = queue
        if let slot { replaced[slot] = matched }
        XCTAssertEqual(replaced[1], kgCandidate); XCTAssertEqual(replaced[0], queue[0])
        // 请求计数：初始 am 池穷尽 [3,2]＋kg 候选由站点匹配的 S2 一次命中（am-only 的 S1 零请求）
        XCTAssertEqual(asked, [3, 3])
        // 负缓存作用域：原条目失败组合已记录；kw 候选版本不符未进解析（组合不入缓存）；
        // kg 候选成功组合不入缓存；原条目重解析零请求
        XCTAssertTrue(cache.hasFailed(itemID: original.id, sourceID: pool[0].id))
        XCTAssertTrue(cache.hasFailed(itemID: original.id, sourceID: pool[1].id))
        XCTAssertFalse(cache.hasFailed(itemID: kwCandidate.id, sourceID: pool[0].id))
        XCTAssertFalse(cache.hasFailed(itemID: kgCandidate.id, sourceID: pool[1].id))
        do { _ = try await store.musicURLInfo(for: original, quality: "hires", negativeCache: cache); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "本次播放已试音源均失败。") }
        XCTAssertEqual(asked, [3, 3])            // 负缓存：已失败组合零请求
        var budget = switcher.recovery           // 换站预算恰一次消费：同会话不再获得预算
        XCTAssertNil(budget.next(isLocal: false, isShared: false, allowSwitch: true))
    }

    /// 穷尽场景：kw 候选无站点匹配源（零请求拒答）、kg 候选由声明 kg 的源试链失败、tx 搜索失败
    /// 跳过、wy/mg 无候选 → 按站序穷尽（跳过自身站），恰一次终态播报载荷；
    /// 负缓存使每个（候选,音源）组合恰一次请求、重试零请求。
    func testCrossSiteExhaustionReportsTerminalErrorExactlyOnceWithNegativeCacheCounts() async throws {
        let (store, hosts, _) = try await amPoolStore()
        let cache = MusicSourceNegativeCache()
        var asked = [0, 0]
        hosts[0].sent = { [hosts] _, request in
            asked[0] += 1   // 仅参与 am 条目初始档链
            hosts[0].event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "HTTP 500"])
        }
        hosts[1].sent = { [hosts] _, request in
            asked[1] += 1   // am 条目档链（2 次）＋kg 候选试链（flac→320k，2 次）
            hosts[1].event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "HTTP 500"])
        }
        let kwCandidate = CatalogItem(site: .kw, kind: .song, key: "kw-1", title: "晴天", subtitle: "周杰伦",
                                      fields: ["interval": "03:12"])
        let kgCandidate = CatalogItem(site: .kg, kind: .song, key: "kg-2", title: "晴天", subtitle: "周杰伦",
                                      fields: ["interval": "03:12"])
        var searches = [(site: MusicSite, query: String)]()
        let originalError: Error
        do {
            _ = try await store.musicURLInfo(for: original, quality: "hires", negativeCache: cache)
            XCTFail("am 池应穷尽"); return
        } catch { originalError = error }
        XCTAssertEqual(asked, [3, 2])
        var switcher = MusicCrossSiteSwitcher(recovery: MusicPlaybackRecovery())
        let outcome = await switcher.run(
            for: original, quality: "hires", originalError: originalError, sites: MusicSite.allCases,
            search: { query, site in
                searches.append((site, query))
                switch site {
                case .kw: return [kwCandidate]
                case .kg: return [kgCandidate]
                case .tx: throw MusicScriptError("站点搜索失败")   // 站点搜索失败 → 跳下一站
                default: return []                                // 无候选 → 跳下一站
                }
            },
            resolve: { matched, quality in
                try await store.musicURLInfo(for: matched, quality: quality, negativeCache: cache)
            },
            autoSwitchSource: { true }, playbackRequested: { true }, pendingQueue: { [] })
        guard case .exhausted(let message) = outcome else { return XCTFail("应穷尽: \(outcome)") }
        report(message)   // 接线镜像：exhausted → 恰一次 reportPlaybackError（landed/aborted 不播报）
        XCTAssertEqual(message, "无法播放「晴天 (Deluxe)」：Apple Music：星轨音源：HTTP 500（已尝试自动换源）")
        XCTAssertEqual(announcements, [message])                          // 恰一次终态播报载荷
        XCTAssertEqual(searches.map(\.site), [.kw, .kg, .tx, .wy, .mg])   // 按站序、跳过自身站（am）
        // kw 候选无声明 kw 的源（零请求）；kg 候选由 S2 降档链试败；tx 搜索失败零解析请求
        XCTAssertEqual(asked, [3, 4])
        do { _ = try await store.musicURLInfo(for: kwCandidate, quality: "hires", negativeCache: cache); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "本次播放已试音源均失败。") }
        XCTAssertEqual(asked, [3, 4])                            // 已失败（候选,音源）组合零请求
        do { _ = try await store.musicURLInfo(for: original, quality: "hires", negativeCache: cache); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "本次播放已试音源均失败。") }
        XCTAssertEqual(asked, [3, 4])
        var budget = switcher.recovery
        XCTAssertNil(budget.next(isLocal: false, isShared: false, allowSwitch: true))
    }

    // MARK: AC-008

    /// 本源池未穷尽（池首轮换即命中）不跨站：解析自启用池返回，跨站阶段（switchSource）不进入；
    /// 成功静默；失败源组合入负缓存、命中源组合不入。
    func testPoolNotExhaustedNeverSearchesOtherSites() async throws {
        let (store, hosts, pool) = try await amPoolStore()
        let cache = MusicSourceNegativeCache()
        var asked = [0, 0]
        hosts[0].sent = { [hosts] _, request in
            asked[0] += 1
            hosts[0].event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "HTTP 500"])
        }
        hosts[1].sent = { [self, hosts] _, request in
            asked[1] += 1
            hosts[1].reply(request, value: "https://media.example/failover.flac", type: self.tier(of: request), site: "am")
        }
        let resolved = try await store.musicURLInfo(for: original, quality: "hires", negativeCache: cache)
        XCTAssertEqual(resolved.source.id, pool[1].id)   // 池轮换命中（AC-008：池未穷尽不跨站）
        XCTAssertEqual(asked, [3, 1])
        XCTAssertTrue(announcements.isEmpty)             // 成功静默
        XCTAssertTrue(cache.hasFailed(itemID: original.id, sourceID: pool[0].id))
        XCTAssertFalse(cache.hasFailed(itemID: original.id, sourceID: pool[1].id))
    }

    /// 取消/播放请求已撤销：静默中止、零搜索零解析零播报，恢复预算不消费（与原 guard 顺序一致）。
    func testRevokedPlaybackRequestAbortsSilentlyAndKeepsBudget() async throws {
        var searched = false
        var switcher = MusicCrossSiteSwitcher(recovery: MusicPlaybackRecovery())
        let outcome = await switcher.run(
            for: original, quality: "320k", originalError: MusicScriptError("HTTP 500"), sites: MusicSite.allCases,
            search: { _, _ in searched = true; return [] },
            resolve: { _, _ in XCTFail("不应解析"); throw MusicScriptError("unreachable") },
            autoSwitchSource: { true }, playbackRequested: { false }, pendingQueue: { [] })
        guard case .aborted = outcome else { return XCTFail("应中止: \(outcome)") }
        XCTAssertFalse(searched)
        XCTAssertTrue(announcements.isEmpty)
        var budget = switcher.recovery
        XCTAssertEqual(budget.next(isLocal: false, isShared: false, allowSwitch: true), .reload)   // 预算未消费
    }

    // MARK: 缺陷 A 真实形态案例（鲨鱼一家）

    /// 真实两侧数据固化（缺陷 A 根因修复回归）：am cn 贝乐虎儿歌《鲨鱼一家》122s
    /// （music.apple.com/cn 专辑 1764305887 曲目 1764305897，duration 秒数＋mm:ss interval）；
    /// QQ 原生搜索（musics.fcg DoSearchForQQMusicDesktop，查询词「鲨鱼一家 贝乐虎儿歌」）
    /// 真实候选形态：同名同歌手剪辑 100/103/113s、伴奏 95s、同名他人（贝乐虎/喜马拉雅 97s）、
    /// 非版本括注与连字符后缀、中括注英文题、串烧——时长守卫缩放后命中最近的同歌手 113s 候选，
    /// 由声明 tx 的池次源静默解析出声并替换队列条目；kw/kg 无候选、wy/mg 不可达。
    func testSharkFamilyRealCaseLandsSilentlyOnQQCandidate() async throws {
        let (store, hosts, pool) = try await amPoolStore(crossSite: "tx")
        let cache = MusicSourceNegativeCache()
        var asked = [0, 0]
        hosts[0].sent = { [hosts] _, request in
            asked[0] += 1   // 仅参与 am 条目初始档链
            hosts[0].event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "HTTP 500"])
        }
        hosts[1].sent = { [self, hosts] _, request in
            asked[1] += 1
            if asked[1] <= 2 {   // am 条目：S2 档链穷尽
                hosts[1].event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "HTTP 500"])
            } else {             // tx 跨站候选：S2 一次命中（站点匹配源）
                hosts[1].reply(request, value: "https://media.example/shark.flac", type: self.tier(of: request), site: "tx")
            }
        }
        // am cn 真实条目（AppleMusicCatalog.item 形态：duration 秒数＋interval mm:ss）。
        let sharkOriginal = CatalogItem(site: .am, kind: .song, key: "1764305897", title: "鲨鱼一家", subtitle: "贝乐虎儿歌",
                                        fields: ["songmid": "1764305897", "storefront": "cn",
                                                 "duration": "122", "interval": "02:02"])
        // QQ 真实候选形态（原生搜索响应顺序子集；CN 站 fields.duration 原始秒数文本）。
        func txSong(_ title: String, _ subtitle: String, _ interval: String) -> CatalogItem {
            CatalogItem(site: .tx, kind: .song, key: "tx-\(title)-\(subtitle)-\(interval)", title: title, subtitle: subtitle,
                        fields: ["duration": interval])
        }
        let qqCandidates = [
            txSong("鲨鱼一家 (早教儿歌)", "贝乐虎儿歌", "100"),                       // 非版本括注属标题→不同名
            txSong("鲨鱼一家-幼儿园儿歌", "贝乐虎儿歌", "100"),                       // 连字符后缀属标题→不同名
            txSong("Baby Shark（鲨鱼一家）", "贝乐虎儿歌", "119"),                    // 中括注英文题→不同名
            txSong("鲨鱼一家", "贝乐虎儿歌", "103"),                                  // 剪辑差 19s > 缩放容差 → 否决
            txSong("鲨鱼一家", "贝乐虎儿歌", "113"),                                  // 剪辑差 9s ≤ 12s → 命中
            txSong("鲨鱼一家 + 吃饭进行曲 + 小机灵出租车 + 读书郎 + 娃哈哈", "贝乐虎儿歌", "217"), // 串烧→不同名
            txSong("鲨鱼一家 (伴奏)", "贝乐虎儿歌", "95"),                            // 伴奏差 27s → 否决
            txSong("鲨鱼一家", "贝乐虎/喜马拉雅", "97"),                              // 同名他人 ±3s → 否决
        ]
        var searches = [(site: MusicSite, query: String)]()
        let queue = [CatalogItem(site: .kg, kind: .song, key: "other", title: "其他"), sharkOriginal]
        let originalError: Error
        do {
            _ = try await store.musicURLInfo(for: sharkOriginal, quality: "hires", negativeCache: cache)
            XCTFail("am 池应穷尽"); return
        } catch { originalError = error }
        XCTAssertEqual(asked, [3, 2])
        XCTAssertTrue(announcements.isEmpty)
        var switcher = MusicCrossSiteSwitcher(recovery: MusicPlaybackRecovery())
        let outcome = await switcher.run(
            for: sharkOriginal, quality: "hires", originalError: originalError, sites: MusicSite.allCases,
            search: { query, site in
                searches.append((site, query))
                switch site {
                case .tx: return qqCandidates    // QQ 确有资源的真实形态
                default: return []               // kw/kg/wy/mg 无候选
                }
            },
            resolve: { matched, quality in
                try await store.musicURLInfo(for: matched, quality: quality, negativeCache: cache)
            },
            autoSwitchSource: { true }, playbackRequested: { true }, pendingQueue: { queue })
        guard case .landed(let matched, let resolved, let slot) = outcome else { return XCTFail("应静默命中: \(outcome)") }
        XCTAssertEqual(matched, qqCandidates[4])                                 // 同名同歌手最近时长 113s
        XCTAssertEqual(slot, 1)
        XCTAssertEqual(resolved.url.absoluteString, "https://media.example/shark.flac")
        XCTAssertEqual(resolved.source.id, pool[1].id)
        XCTAssertEqual(searches.map(\.site), [.kw, .kg, .tx])                    // 命中 tx 后不再后探
        XCTAssertEqual(searches.map(\.query), ["鲨鱼一家 贝乐虎儿歌", "鲨鱼一家 贝乐虎儿歌", "鲨鱼一家 贝乐虎儿歌"])
        XCTAssertTrue(announcements.isEmpty)                                     // 静默命中：零播报
        XCTAssertEqual(asked, [3, 3])                                            // tx 候选由声明 tx 的池次源一次命中
    }
}
