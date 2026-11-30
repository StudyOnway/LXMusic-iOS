import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LXMusicIOSNative

private final class ScriptURLProtocol: URLProtocol {
    static let code = "\u{feff}/**\n * @name Test radio\n * @version 1.1\n */\nlx.send(lx.EVENT_NAMES.inited, {sources: {}})"
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let body: String
        switch url.lastPathComponent {
        case "lyric":
            XCTAssertEqual(url.path, "/music/lyric")
            XCTAssertEqual(request.httpMethod, "POST")
            let bodyData = request.httpBody.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
            XCTAssertEqual(bodyData, ["source": "am", "musicId": "123"])
            body = #"{"code":200,"data":{"lyric":"[00:01]fixture"}}"#
        case "radio.js": body = Self.code
        case "not-js": body = "<html>Not a script</html>"
        default: body = #"{"code":0,"url":"https://media.example/track.mp3"}"#
        }
        let http = HTTPURLResponse(url: url, statusCode: url.lastPathComponent == "missing" ? 404 : 200,
                                   httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// 桩脚本引擎宿主（store 级与 switchSource 端到端 MusicCrossSiteSwitcherTests 共用）。
@MainActor final class ScriptTestHost: MusicScriptHosting {
    typealias Object = MusicScriptWire.Object
    var onScriptAction: ((Object) -> Void)?
    var sent: ((String, Object) -> Void)?
    var loaded: Object?
    var destroyed = false
    var actions = ["musicUrl", "lyric"]
    var qualities = ["320k"]
    var site = "kg"
    /// 额外声明站点能力（switchSource 端到端：跨站候选需站点匹配的源）；默认空 = 既有单站点行为。
    var extraSites: [String: Object] = [:]

    func loadScript(scriptInfo: Object) {
        loaded = scriptInfo
        if scriptInfo["name"] as? String == "Broken" {
            onScriptAction?(["action": "init", "errorMessage": "syntax error", "data": "{\"status\":false,\"info\":null}"])
        } else {
            var sources: [String: Object] = [site: ["actions": actions, "qualitys": qualities, "type": "music"] as Object]
            for (name, capability) in extraSites { sources[name] = capability }
            event("init", ["status": true, "info": ["sources": sources]])
        }
    }
    func sendAction(action: String, info: String) { sent?(action, try! MusicScriptWire.decode(info)) }
    func event(_ action: String, _ data: Object) { onScriptAction?(["action": action, "data": try! MusicScriptWire.encode(data)]) }
    func reply(_ request: Object, value: String, type: String? = "320k", site: String = "kg") {
        let action = (request["data"] as! Object)["action"] as! String
        var data: Object = [action == "lyric" ? "lyric" : "url": value]
        if action == "musicUrl", let type { data["type"] = type }
        event("response", ["requestKey": request["requestKey"]!, "status": true,
                           "result": ["source": site, "action": action, "data": data] as Object])
    }
    func destroy() { destroyed = true }
}

/// 解析完成探针（MainActor 域内读写）：观测解析是否在截止观测窗内落定。
private final class SettleProbe {
    var settled = false
}

@MainActor final class MusicScriptStoreTests: XCTestCase {
    typealias Object = MusicScriptWire.Object
    private let item = CatalogItem(site: .kg, kind: .song, key: "catalog-key", title: "Title", subtitle: "Artist", album: "Album",
                                   fields: ["songmid": "632", "hash": "HASH", "albumId": "17", "interval": "03:12"])
    private func location() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("store.json")
    }
    private func http() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScriptURLProtocol.self]
        return URLSession(configuration: config)
    }
    /// am 端到端桩传输（AMStubURLProtocol 捕获脚本出站请求体）。
    private func stubbedHTTP() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AMStubURLProtocol.self]
        return URLSession(configuration: config)
    }
    private func script(_ name: String) throws -> MusicScript {
        try MusicScript.preview(Data("/* @name \(name) */\nlx.on()".utf8), origin: "test.js")
    }
    /// am 目录项（T2）：songmid = Apple ID、无 hash；storefront 沿用既有 Apple 用例口径（fields 透传不删）。
    private let amItem = CatalogItem(site: .am, kind: .song, key: "536115195", title: "Song",
                                     fields: ["songmid": "536115195", "storefront": "tw"])
    /// T1 注入形态的 am 会话能力：musicUrl 单动作 + 固定三档（注入载荷本身由 UserApiPreloadJSTests 锁定）。
    private func amStore(named name: String) async throws -> (host: ScriptTestHost, store: MusicScriptStore) {
        let host = ScriptTestHost()
        host.site = "am"; host.actions = ["musicUrl"]; host.qualities = ["320k", "flac", "hires"]
        let store = MusicScriptStore(file: try location()) { host }
        try await store.enable(script(name))
        return (host, store)
    }

    func testPreviewImportAndRelaunchNeverRunDisabledCode() async throws {
        let file = try location(), host = ScriptTestHost()
        let store = MusicScriptStore(file: file, http: http()) { host }
        let doc = file.deletingLastPathComponent().appendingPathComponent("radio.js")
        try Data(ScriptURLProtocol.code.utf8).write(to: doc)
        let local = try await store.preview(document: doc)
        let remote = try await store.preview(link: "https://scripts.example/radio.js")
        XCTAssertEqual(local.name, "Test radio"); XCTAssertEqual(local.version, "1.1")
        XCTAssertEqual(local.code, remote.code); XCTAssertEqual(local.origin, "radio.js")
        XCTAssertTrue(store.scripts.isEmpty); XCTAssertNil(host.loaded)
        try store.importDisabled(local)
        XCTAssertTrue(store.enabledIDs.isEmpty); XCTAssertNil(host.loaded)
        try await store.enable(local)
        XCTAssertEqual(host.loaded?["script"] as? String, local.code)
        let restoredHost = ScriptTestHost()
        let restored = MusicScriptStore(file: file) { restoredHost }
        XCTAssertEqual(restored.enabledIDs, [local.id]); XCTAssertNil(restoredHost.loaded)
        restoredHost.sent = { _, req in restoredHost.reply(req, value: "restored lyric") }
        let text = try await restored.lyric(for: item)
        XCTAssertEqual(text, "restored lyric")
        try restored.disable(); XCTAssertTrue(restoredHost.destroyed)
        let closed = MusicScriptStore(file: file)
        XCTAssertTrue(closed.enabledIDs.isEmpty)
        try restored.remove(local.id)
        XCTAssertTrue(MusicScriptStore(file: file).scripts.isEmpty)
    }

    func testLinkPreviewLeavesActiveSourceInPlaceUntilConfirmed() async throws {
        let file = try location()
        let store = MusicScriptStore(file: file, http: http()) { ScriptTestHost() }
        let active = try script("Current")
        try await store.enable(active)
        let before = try Data(contentsOf: file)
        let preview = try await store.preview(link: "  https://scripts.example/radio.js\n")
        XCTAssertEqual(store.enabledIDs, [active.id])
        XCTAssertEqual(try Data(contentsOf: file), before)
        try await store.enable(preview)
        let restored = MusicScriptStore(file: file)
        XCTAssertEqual(restored.scripts.map(\.id), [active.id, preview.id])
        XCTAssertEqual(restored.enabledIDs, [active.id, preview.id]) // 列表顺序 = 换源优先级
    }

    func testBadImportOrInitNeverReplacesWorkingScript() async throws {
        let file = try location(), working = try script("Working")
        let store = MusicScriptStore(file: file, http: http()) { ScriptTestHost() }
        try await store.enable(working)
        for url in ["file:///outside", "https://scripts.example/missing", "https://scripts.example/not-js"] {
            do { _ = try await store.preview(link: url); XCTFail("Unexpected preview") } catch {}
        }
        do { try await store.enable(script("Broken")); XCTFail("Accepted failed init") }
        catch { XCTAssertEqual(error.localizedDescription, "syntax error") }
        XCTAssertEqual(store.enabledIDs, [working.id])
        XCTAssertEqual(MusicScriptStore(file: file).scripts.map(\.id), [working.id])
        XCTAssertThrowsError(try MusicScript.preview(Data(repeating: 65, count: MusicScript.byteLimit + 1), origin: "big"))
        XCTAssertThrowsError(try MusicScript.preview(Data([0xff]), origin: "bad"))
    }

    func testCorruptArchiveNotOverwritten() async throws {
        let file = try location(), bad = Data("broken".utf8)
        try bad.write(to: file)
        let store = MusicScriptStore(file: file)
        XCTAssertNotNil(store.loadError)
        XCTAssertThrowsError(try store.importDisabled(script("New")))
        XCTAssertEqual(try Data(contentsOf: file), bad)
    }

    func testAppleDeclarationPreservesIDStorefrontAndNegotiatedQuality() async throws {
        let host = ScriptTestHost(), store = MusicScriptStore(file: try location()) { host }
        host.site = "am"
        host.actions = ["musicUrl"]
        host.qualities = ["320k", "flac"]
        try await store.enable(script("Apple source"))
        let apple = CatalogItem(site: .am, kind: .song, key: "536115195", title: "Song",
                                fields: ["songmid": "536115195", "storefront": "tw"])
        host.sent = { _, request in
            let data = request["data"] as! Object, info = data["info"] as! Object
            let song = info["musicInfo"] as! Object
            XCTAssertEqual(data["source"] as? String, "am")
            XCTAssertEqual(info["type"] as? String, "flac")
            XCTAssertEqual(song["songmid"] as? String, "536115195")
            XCTAssertEqual(song["storefront"] as? String, "tw")
            XCTAssertNil(song["hash"])
            host.reply(request, value: "https://media.example/apple.m4a", type: "flac", site: "am")
        }
        let reply = try await store.musicURLInfo(for: apple, quality: "flac", allowRotation: false)
        XCTAssertEqual(reply.url.absoluteString, "https://media.example/apple.m4a")
        XCTAssertEqual(reply.type, "flac")
    }

    // MARK: am 透传（am-script-resolve T2：FR-002/FR-003/FR-004，AC-003/AC-004/AC-005）
    // 会话能力表 am 条目按 T1 注入形态给定（载荷由 UserApiPreloadJSTests 锁定），此处锁定
    // Swift 侧既有协商/降档/双入口机制对 am 的端到端行为。

    /// FR-002（AC-003）：am 请求信封顶层恰 {source, action, info}、info 顶层恰 {type, musicInfo}
    /// ——无店面等契约外字段；musicId 语义落在 musicInfo.songmid（Apple ID）；musicInfo 内
    /// fields 透传为既有行为（与上方 Apple 用例口径一致，不断言删除）。
    func testAMRequestEnvelopeCarriesOnlyContractFields() async throws {
        let (host, store) = try await amStore(named: "AM contract")
        host.sent = { _, request in
            let data = request["data"] as! Object, info = data["info"] as! Object
            XCTAssertEqual(data.keys.sorted(), ["action", "info", "source"]) // 契约字段恰好三个
            XCTAssertEqual(data["source"] as? String, "am")
            XCTAssertEqual(data["action"] as? String, "musicUrl")
            XCTAssertEqual(info.keys.sorted(), ["musicInfo", "type"])
            XCTAssertEqual(info["type"] as? String, "flac") // 协商档直达信封
            XCTAssertNil(data["storefront"]); XCTAssertNil(info["storefront"]) // 店面不在契约顶层
            let song = info["musicInfo"] as! Object
            XCTAssertEqual(song["songmid"] as? String, "536115195") // musicId = songmid
            XCTAssertEqual(song["source"] as? String, "am")
            XCTAssertEqual(song["storefront"] as? String, "tw") // musicInfo fields 透传既有行为
            XCTAssertNil(song["hash"]) // am 目录项无 hash
            host.reply(request, value: "https://media.example/apple.m4a", type: "flac", site: "am")
        }
        let reply = try await store.musicURLInfo(for: amItem, quality: "flac", allowRotation: false)
        XCTAssertEqual(reply.url.absoluteString, "https://media.example/apple.m4a")
        XCTAssertEqual(reply.type, "flac")
        XCTAssertNil(reply.downgrade) // 首试档即交付档，无降档信息
        // 注入 am 只声明 musicUrl：lyric 在能力校验处拒绝，无载荷抵达脚本
        var sent = 0
        host.sent = { _, _ in sent += 1 }
        do { _ = try await store.lyric(for: amItem); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "当前音源不提供该站点的歌词。") }
        XCTAssertEqual(sent, 0)
    }

    /// FR-003（AC-003）：am 按注入档 ['320k','flac','hires'] 协商首试档——请求档在声明内直取；
    /// 请求档未声明时按固定链取最近声明档（低档优先、无低档取声明内最低更高档），单次请求直达。
    func testAMQualityNegotiationWithinInjectedTiers() async throws {
        let examples: [(String, String)] = [
            ("hires", "hires"), ("flac", "flac"), ("320k", "320k"),
            ("flac24bit", "flac"), // flac24bit 未声明 → 链内最近声明档
            ("master", "hires"),   // master/atmos_plus/atmos/flac24bit 未声明 → 首个声明档
            ("128k", "320k"),      // 无更低声明档 → 声明内最低更高档
        ]
        for (requested, expected) in examples {
            let (host, store) = try await amStore(named: "AM negotiate")
            var requestCount = 0
            host.sent = { _, request in
                requestCount += 1
                let data = request["data"] as! Object, info = data["info"] as! Object
                XCTAssertEqual(data["source"] as? String, "am")
                XCTAssertEqual(info["type"] as? String, expected)
                host.reply(request, value: "https://media.example/\(expected)", type: expected, site: "am")
            }
            let info = try await store.musicURLInfo(for: amItem, quality: requested, allowRotation: false)
            XCTAssertEqual(info.url.lastPathComponent, expected)
            XCTAssertEqual(info.type, expected)
            XCTAssertEqual(requestCount, 1) // 首试成功即停：不触及后续档
            if MusicQuality.downgrades(from: requested).contains(expected) {
                XCTAssertEqual(info.downgrade?.from, requested)
                XCTAssertEqual(info.downgrade?.to, expected)
            } else {
                XCTAssertNil(info.downgrade)
            }
        }
    }

    /// FR-003/FR-010（AC-004）：am 取链失败在注入档内沿固定链降档——hires→flac→320k；
    /// flac24bit/128k 未声明全程跳过，链底 320k 穷尽即抛。
    func testAMDowngradeSequenceStaysWithinInjectedTiers() async throws {
        let (host, store) = try await amStore(named: "AM 链降档")
        var requested = [String]()
        host.sent = { _, request in
            let tier = self.tier(of: request)
            requested.append(tier)
            if tier == "hires" { host.reply(request, value: "https://dl.example/AIM00abc.mflac?guid=1", type: tier, site: "am") } // 加密容器
            else { host.reply(request, value: "https://cdn.example.com/am.flac", type: tier, site: "am") }
        }
        let first = try await store.musicURLInfo(for: amItem, quality: "hires", allowRotation: false)
        XCTAssertEqual(requested, ["hires", "flac"])
        XCTAssertEqual(first.url.absoluteString, "https://cdn.example.com/am.flac")
        XCTAssertEqual(first.downgrade?.from, "hires")
        XCTAssertEqual(first.downgrade?.to, "flac")

        let (midHost, midStore) = try await amStore(named: "AM 链到底")
        var midTiers = [String]()
        midHost.sent = { _, request in
            let tier = self.tier(of: request)
            midTiers.append(tier)
            switch tier {
            case "hires": midHost.reply(request, value: "https://dl.example/x.mflac", type: tier, site: "am")
            case "flac": midHost.reply(request, value: "https://aqqmusic.tc.qq.com/", type: tier, site: "am") // 裸域名病态
            default: midHost.reply(request, value: "https://cdn.example.com/am.mp3", type: tier, site: "am")
            }
        }
        let second = try await midStore.musicURLInfo(for: amItem, quality: "hires", allowRotation: false)
        XCTAssertEqual(midTiers, ["hires", "flac", "320k"]) // flac24bit 未声明跳过
        XCTAssertEqual(second.downgrade?.from, "hires")
        XCTAssertEqual(second.downgrade?.to, "320k")

        let (endHost, endStore) = try await amStore(named: "AM 链穷尽")
        var asked = 0
        endHost.sent = { _, request in
            asked += 1
            endHost.event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "取链失败"])
        }
        do { _ = try await endStore.musicURLInfo(for: amItem, quality: "hires", allowRotation: false); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "取链失败") } // 既有契约：保持底层原因
        XCTAssertEqual(asked, 3) // 链底 320k 穷尽即抛；未声明的 128k 不触及
    }

    /// FR-004（AC-005）：播放（musicURLInfo）与下载（musicURL 兼容包装）命中同一 resolve 入口
    /// ——两条入口对 am 执行同一首试档＋同源降档链，取得同一直链。
    func testAMPlaybackAndDownloadShareResolveChain() async throws {
        let (host, store) = try await amStore(named: "AM 双入口")
        var requested = [String]()
        host.sent = { _, request in
            let tier = self.tier(of: request)
            requested.append(tier)
            if tier == "hires" { host.reply(request, value: "https://dl.example/AIM00abc.mflac?guid=1", type: tier, site: "am") }
            else { host.reply(request, value: "https://cdn.example.com/am.flac", type: tier, site: "am") }
        }
        let playback = try await store.musicURLInfo(for: amItem, quality: "hires")
        let download = try await store.musicURL(for: amItem, quality: "hires")
        XCTAssertEqual(requested, ["hires", "flac", "hires", "flac"]) // 两入口各自走同一降档序列
        XCTAssertEqual(playback.url.absoluteString, "https://cdn.example.com/am.flac")
        XCTAssertEqual(download.absoluteString, playback.url.absoluteString)
        XCTAssertEqual(playback.downgrade?.from, "hires")
        XCTAssertEqual(playback.downgrade?.to, "flac")
    }

    /// T2 对照锚点（T1 注入前形态）：能力表无 am 条目时 am 解析在能力校验处拒绝，无载荷抵达脚本
    /// ——证明 am 解析依赖注入/声明的能力，Swift 侧无硬编码 am 路径。
    func testAMWithoutDeclaredCapabilityNeverReachesScript() async throws {
        let host = ScriptTestHost(), store = MusicScriptStore(file: try location()) { host }
        host.site = "kw"; host.actions = ["musicUrl", "lyric"]; host.qualities = ["128k", "320k"]
        try await store.enable(script("No am"))
        var sent = 0
        host.sent = { _, _ in sent += 1 }
        do { _ = try await store.musicURLInfo(for: amItem, quality: "flac", allowRotation: false); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "当前音源不支持该站点的播放地址。") }
        XCTAssertEqual(sent, 0)
    }

    func testAMMusicURLOnlySourceFetchesLyricsBeforeAnyPlaybackRequest() async throws {
        let host = ScriptTestHost()
        host.site = "am"
        host.actions = ["musicUrl"]
        let store = MusicScriptStore(file: try location(), http: http()) { host }
        try await store.enable(AppleMusicBackendTests.script())
        host.sent = { _, _ in XCTFail("Unexpected script or playback request") }
        let item = CatalogItem(site: .am, kind: .song, key: "123", title: "Fixture")
        let text = try await store.lyric(for: item)
        XCTAssertEqual(text, "[00:01]fixture")
    }

    // MARK: am 失败归因与换源（am-script-resolve T3：FR-005/BR-002/AC-006）
    // 后端业务失败（HTTP 500 / 200 但无可用 URL）由桩宿主按脚本侧真实行为模拟（status:false +
    // 脚本错误文案）；断言上层走既有档链穷尽 → 源名归因 → 池轮换路径，对 am 无任何特判。

    /// FR-005（AC-006）：am 源后端 500——注入档链穷尽（3 档全试，无 am 特判）后轮换下一启用源；
    /// 失败源保留池中，下轮解析仍从池首参与。
    func testAMBackendFailureRotatesToNextEnabledSource() async throws {
        var hosts = [ScriptTestHost]()
        var declared = [["320k", "flac", "hires"], ["320k", "flac"]] // 池首 = T1 注入形态 am 源
        let store = MusicScriptStore(file: try location()) {
            let host = ScriptTestHost()
            host.site = "am"; host.actions = ["musicUrl"] // 两源均 am 可解析（轮换目标需能取链 .am 条目）
            host.qualities = declared.removeFirst()
            hosts.append(host); return host
        }
        let pool = try [script("矅芒音源"), script("星轨音源")]
        for source in pool { try await store.enable(source) }
        var asked = [0, 0]
        var failedTiers = [String]()
        hosts[0].sent = { _, request in
            asked[0] += 1
            failedTiers.append(self.tier(of: request))
            hosts[0].event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "HTTP 500"])
        }
        hosts[1].sent = { _, request in
            asked[1] += 1
            hosts[1].reply(request, value: "https://media.example/failover.flac", type: self.tier(of: request), site: "am")
        }
        let resolved = try await store.musicURLInfo(for: amItem, quality: "hires")
        XCTAssertEqual(failedTiers, ["hires", "flac", "320k"]) // 注入档链穷尽；未声明的 128k 不触及
        XCTAssertEqual(asked, [3, 1]) // 穷尽后轮换，接续源一次命中
        XCTAssertEqual(resolved.url.absoluteString, "https://media.example/failover.flac")
        XCTAssertEqual(resolved.source.id, pool[1].id)
        XCTAssertEqual(store.enabledIDs, pool.map(\.id)) // 失败源不移出池
        hosts[0].sent = { _, request in
            asked[0] += 1
            hosts[0].reply(request, value: "https://media.example/recovered.flac", type: self.tier(of: request), site: "am")
        }
        let recovered = try await store.musicURLInfo(for: amItem, quality: "flac")
        XCTAssertEqual(recovered.source.id, pool[0].id) // 每轮解析仍从池首开始
        XCTAssertEqual(asked, [4, 1])
    }

    // MARK: 播放会话级负缓存（am-crosssite-play T3：FR-005/BR-003/AC-007）
    // 同一次播放内已失败（条目,音源）组合不再发请求（请求计数断言）；跳过决策以可选参数
    // 注入 resolve，不注入时行为与既有池序契约逐字节一致（上一测试即回归门）。

    /// 同一(条目,音源)组合在注入负缓存的解析中失败后：重试零请求、全组合已失败时零请求抛出；
    /// 显式新播放（reset）后恢复既有契约——解析仍从池首开始，失败源重新可用。
    func testSessionNegativeCacheSuppressesFailedCombosWithinOnePlayback() async throws {
        var hosts = [ScriptTestHost]()
        var declared = [["320k", "flac", "hires"], ["320k", "flac"]] // 池首 = T1 注入形态 am 源
        let store = MusicScriptStore(file: try location()) {
            let host = ScriptTestHost()
            host.site = "am"; host.actions = ["musicUrl"]
            host.qualities = declared.removeFirst()
            hosts.append(host); return host
        }
        let pool = try [script("矅芒音源"), script("星轨音源")]
        for source in pool { try await store.enable(source) }
        let cache = MusicSourceNegativeCache()
        var asked = [0, 0]
        hosts[0].sent = { _, request in
            asked[0] += 1
            hosts[0].event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "HTTP 500"])
        }
        hosts[1].sent = { _, request in
            asked[1] += 1
            hosts[1].event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "HTTP 500"])
        }
        do { _ = try await store.musicURLInfo(for: amItem, quality: "hires", negativeCache: cache); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "HTTP 500") } // 池穷尽：既有归因契约
        XCTAssertEqual(asked, [3, 2]) // 池首轮换（S2 对 hires 协商为 flac→320k），两源全组合已试
        do { _ = try await store.musicURLInfo(for: amItem, quality: "hires", negativeCache: cache); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "本次播放已试音源均失败。") }
        XCTAssertEqual(asked, [3, 2]) // 已失败组合不再发请求（请求计数不变）
        cache.reset() // 显式新播放
        hosts[0].sent = { _, request in
            asked[0] += 1
            hosts[0].reply(request, value: "https://media.example/recovered.flac", type: self.tier(of: request), site: "am")
        }
        let recovered = try await store.musicURLInfo(for: amItem, quality: "hires", negativeCache: cache)
        XCTAssertEqual(recovered.source.id, pool[0].id) // 每轮解析仍从池首开始（负缓存仅会话内）
        XCTAssertEqual(asked, [4, 2])
    }

    /// 负缓存按（条目,音源）组合精确作用域：换站循环中候选 X 的池内全失败不抑制候选 Y
    /// （异条目同源仍完整走池）；候选 Y 自身失败的组合在同一播放内零请求。
    func testSessionNegativeCacheIsScopedPerItemAcrossCandidates() async throws {
        var hosts = [ScriptTestHost]()
        var declared = [["320k", "flac", "hires"], ["320k", "flac"]]
        let store = MusicScriptStore(file: try location()) {
            let host = ScriptTestHost()
            host.site = "am"; host.actions = ["musicUrl"]
            host.qualities = declared.removeFirst()
            hosts.append(host); return host
        }
        let pool = try [script("矅芒音源"), script("星轨音源")]
        for source in pool { try await store.enable(source) }
        let cache = MusicSourceNegativeCache()
        var asked = [0, 0]
        var secondSucceeds = false
        hosts[0].sent = { _, request in
            asked[0] += 1
            hosts[0].event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "HTTP 500"])
        }
        hosts[1].sent = { _, request in
            asked[1] += 1
            if secondSucceeds {
                hosts[1].reply(request, value: "https://media.example/failover.flac", type: self.tier(of: request), site: "am")
            } else {
                hosts[1].event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "HTTP 500"])
            }
        }
        let candidateX = CatalogItem(site: .am, kind: .song, key: "1", title: "X", fields: ["songmid": "1"])
        let candidateY = CatalogItem(site: .am, kind: .song, key: "2", title: "Y", fields: ["songmid": "2"])
        do { _ = try await store.musicURLInfo(for: candidateX, quality: "hires", negativeCache: cache); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "HTTP 500") }
        XCTAssertEqual(asked, [3, 2]) // 候选 X：池穷尽，全组合入负缓存
        secondSucceeds = true
        let landed = try await store.musicURLInfo(for: candidateY, quality: "hires", negativeCache: cache)
        XCTAssertEqual(asked, [6, 3]) // 候选 Y 是新条目：S1 完整重走档链（未被 X 的失败抑制），S2 首档命中
        XCTAssertEqual(landed.source.id, pool[1].id)
        let retried = try await store.musicURLInfo(for: candidateY, quality: "hires", negativeCache: cache)
        XCTAssertEqual(asked, [6, 4]) // (Y,S1) 已失败零请求；(Y,S2) 成功组合未入缓存，一次复用
        XCTAssertEqual(retried.source.id, pool[1].id)
    }

    /// FR-201（JS 分支）：悬挂源在注入截止内判失败并推进轮换——截止错误非取消，负缓存记录、
    /// 池轮换与既有归因契约衔接不变（会话 onCancel→CancellationError 既有取消语义不受影响）。
    func testHangingScriptSourceFailsWithinInjectedDeadlineAndAdvancesRotation() async throws {
        var hosts = [ScriptTestHost]()
        let store = MusicScriptStore(file: try location(), timeout: 100_000_000) {
            let host = ScriptTestHost(); hosts.append(host); return host
        }
        let pool = try [script("S1"), script("S2")]
        for source in pool { try await store.enable(source) }
        let cache = MusicSourceNegativeCache()
        var asked = [0, 0]
        let entry = item, peer = hosts[1]
        hosts[0].sent = { _, _ in asked[0] += 1 } // 悬挂：不回包，等截止
        peer.sent = { _, request in
            asked[1] += 1
            peer.reply(request, value: "https://media.example/failover.flac", type: self.tier(of: request))
        }
        let probe = SettleProbe()
        let resolution = Task { [probe] in
            defer { probe.settled = true }
            return try await store.musicURLInfo(for: entry, quality: "320k", negativeCache: cache)
        }
        for _ in 0..<300 where !probe.settled { try await Task.sleep(nanoseconds: 10_000_000) } // ≤3s 观测窗（截止 0.1s）
        guard probe.settled else { XCTFail("悬挂源未在截止内判失败并推进轮换"); return }
        let resolved = try await resolution.value
        XCTAssertEqual(resolved.source.id, pool[1].id) // 截止推进池轮换
        XCTAssertTrue(cache.hasFailed(itemID: item.id, sourceID: pool[0].id)) // 负缓存按既有语义记录
        XCTAssertEqual(asked, [1, 1]) // 悬挂源单档一次，不重复请求
    }

    /// FR-201：源解析硬截止生产常量为 15s——JS 会话交换默认超时与 am 原生解析截止统一引用
    /// 此常量（原 JS 默认 20s 收敛为 15s；测试路径用注入短截止，生产值由本用例锁定）。
    func testResolveDeadlineProductionConstantIsFifteenSeconds() {
        XCTAssertEqual(MusicSourceResolveDeadline.nanoseconds, 15_000_000_000)
    }

    func testQualityTiersShareOneSourceDeadline() async throws {
        let host = ScriptTestHost()
        host.qualities = ["flac", "320k"]
        let store = MusicScriptStore(file: try location(), timeout: 400_000_000) { host }
        try await store.enable(script("Test"))
        var calls = 0
        host.sent = { _, request in
            calls += 1
            if self.tier(of: request) == "flac" {
                Task {
                    try await Task.sleep(nanoseconds: 300_000_000)
                    host.event("response", ["requestKey": request["requestKey"]!, "status": false,
                                            "errorMessage": "No FLAC"])
                }
            }
        }
        let started = DispatchTime.now().uptimeNanoseconds
        do { _ = try await store.musicURLInfo(for: item, quality: "flac"); XCTFail("Source should expire") }
        catch { XCTAssertEqual(error.localizedDescription, MusicSourceResolveDeadline.timeoutMessage) }
        XCTAssertEqual(calls, 2)
        XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - started, 600_000_000,
                          "Lower quality must use the remaining source budget")
    }

    // MARK: 截止引擎自动重建（FR-202/AC-202，T4）
    // 截止/挂起类失败销毁并重建该源 JS 引擎（新串行队列＋新 JSContext）：旧引擎宿主销毁、
    // 在途请求立即失败、后续请求走全新引擎；用户取消与普通业务失败不重建。

    /// 重建决策纯逻辑：仅截止/挂起类失败（非取消「音源响应超时。」）触发；用户取消与
    /// 普通业务失败（解析无结果、脚本报错）及非脚本错误域不重建。
    func testEngineRebuildDecisionMatchesOnlyDeadlineHangFailures() {
        XCTAssertTrue(MusicScriptStore.triggersEngineRebuild(MusicScriptError(MusicSourceResolveDeadline.timeoutMessage)))
        XCTAssertFalse(MusicScriptStore.triggersEngineRebuild(CancellationError())) // 取消=用户行为
        XCTAssertFalse(MusicScriptStore.triggersEngineRebuild(MusicScriptError("音源返回了无效或空的结果。")))
        XCTAssertFalse(MusicScriptStore.triggersEngineRebuild(MusicScriptError("请求失败。")))
        XCTAssertFalse(MusicScriptStore.triggersEngineRebuild(URLError(.timedOut)))
    }

    /// AC-202（态一）：截止后同源再请求走全新引擎——旧引擎宿主销毁，重建出的新引擎应答后续请求。
    func testDeadlineRebuildsEngineAndNextRequestUsesFreshEngine() async throws {
        var hosts = [ScriptTestHost]()
        let store = MusicScriptStore(file: try location(), timeout: 100_000_000) {
            let host = ScriptTestHost(); hosts.append(host); return host
        }
        let source = try script("挂死源")
        try await store.enable(source)
        hosts[0].sent = { _, _ in } // 悬挂：不回包，等截止
        let probe = SettleProbe()
        let resolution = Task { [probe] in
            defer { probe.settled = true }
            return try await store.musicURL(for: item, quality: "320k")
        }
        for _ in 0..<300 where !probe.settled { try await Task.sleep(nanoseconds: 10_000_000) } // ≤3s 观测窗（截止 0.1s）
        guard probe.settled else { XCTFail("截止未判失败"); return }
        do { _ = try await resolution.value; XCTFail("截止应失败") }
        catch { XCTAssertEqual(error.localizedDescription, MusicSourceResolveDeadline.timeoutMessage) }
        XCTAssertTrue(hosts[0].destroyed) // 旧引擎宿主已销毁（新队列＋新 JSContext 的前置）
        for _ in 0..<300 where hosts.count < 2 { try await Task.sleep(nanoseconds: 10_000_000) } // 等重建
        XCTAssertEqual(hosts.count, 2) // 重建出全新引擎
        hosts[0].sent = { _, _ in XCTFail("已销毁引擎不应再收到请求") }
        var freshAnswered = false
        hosts[1].sent = { _, request in
            freshAnswered = true
            hosts[1].reply(request, value: "https://media.example/fresh.flac", type: self.tier(of: request))
        }
        let url = try await store.musicURL(for: item, quality: "320k")
        XCTAssertTrue(freshAnswered) // 后续请求由新引擎应答
        XCTAssertEqual(url.absoluteString, "https://media.example/fresh.flac")
    }

    /// AC-202（态二）：重建瞬间在途请求全部立即失败——不悬挂、不再烧后续档；错误为非取消
    /// 截止语义（上层按既有源失败语义处理，不误判为用户取消）。
    func testRebuildMomentFailsAllInFlightRequestsImmediately() async throws {
        var hosts = [ScriptTestHost]()
        let store = MusicScriptStore(file: try location(), timeout: 100_000_000) {
            let host = ScriptTestHost()
            if hosts.isEmpty { host.qualities = ["320k", "flac"] } // 两档：证明在途不再试余档
            hosts.append(host); return host
        }
        let source = try script("挂死源")
        try await store.enable(source)
        var asked = 0
        hosts[0].sent = { _, _ in asked += 1 } // 悬挂：不回包
        let probeA = SettleProbe(), probeB = SettleProbe()
        let entry = item
        let first = Task { [probeA] in
            defer { probeA.settled = true }
            return try await store.musicURL(for: entry, quality: "flac24bit") // 首试 flac→320k 两档
        }
        let second = Task { [probeB] in
            defer { probeB.settled = true }
            return try await store.musicURL(for: entry, quality: "flac24bit")
        }
        for _ in 0..<300 where !(probeA.settled && probeB.settled) { try await Task.sleep(nanoseconds: 10_000_000) }
        guard probeA.settled && probeB.settled else { XCTFail("重建瞬间在途请求未立即失败"); return }
        for resolution in [first, second] {
            do { _ = try await resolution.value; XCTFail("在途请求应以失败返回") }
            catch { XCTAssertEqual(error.localizedDescription, MusicSourceResolveDeadline.timeoutMessage) } // 非取消语义
        }
        XCTAssertEqual(asked, 2) // 每请求恰一次：重建瞬间余档不再试已停机引擎
        XCTAssertTrue(hosts[0].destroyed) // 旧引擎宿主已销毁
        for _ in 0..<300 where hosts.count < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(hosts.count, 2) // 重建照常进行
    }

    func testDisableDuringLowerTierKeepsCancellationAfterEarlierBusinessFailure() async throws {
        let host = ScriptTestHost()
        host.qualities = ["flac", "320k"]
        let store = MusicScriptStore(file: try location()) { host }
        let source = try script("Test")
        try await store.enable(source)
        let lowerTier = expectation(description: "lower tier entered")
        host.sent = { _, request in
            if self.tier(of: request) == "flac" {
                host.event("response", ["requestKey": request["requestKey"]!, "status": false,
                                        "errorMessage": "No FLAC"])
            } else {
                lowerTier.fulfill()
            }
        }
        let work = Task { try await store.musicURL(for: item, quality: "flac") }
        await fulfillment(of: [lowerTier], timeout: 2)
        try store.disable()
        do { _ = try await work.value; XCTFail("Disabled request should cancel") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    /// FR-011/BR-002（AC-006）：am 源穷尽——localizedDescription 保持底层原因（既有契约），
    /// 源名由 MusicFallbackNotice.attributed 组装进用户可见文案；500 与「无 URL」两种后端
    /// 业务失败形态同走既有路径，无 am 特判。
    func testAMFailureExhaustionKeepsReasonAndAttributesSourceName() async throws {
        let (downHost, downStore) = try await amStore(named: "琥珀音源") // 后端 500：脚本回传「HTTP 500」
        var downAsked = 0
        downHost.sent = { _, request in
            downAsked += 1
            downHost.event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "HTTP 500"])
        }
        do { _ = try await downStore.musicURLInfo(for: amItem, quality: "hires", allowRotation: false); XCTFail() }
        catch {
            XCTAssertEqual(error.localizedDescription, "HTTP 500") // 既有契约：底层原因透传
            XCTAssertEqual(MusicFallbackNotice.attributed(error), "琥珀音源：HTTP 500") // FR-011 源名归因
        }
        XCTAssertEqual(downAsked, 3) // 注入档链穷尽（hires→flac→320k），无 am 特判

        let (emptyHost, emptyStore) = try await amStore(named: "晨风音源") // 200 但无可用 URL：preload 对非 http 回包统一拒绝
        var emptyAsked = 0
        emptyHost.sent = { _, request in
            emptyAsked += 1
            emptyHost.event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "failed"])
        }
        do { _ = try await emptyStore.musicURLInfo(for: amItem, quality: "flac", allowRotation: false); XCTFail() }
        catch {
            XCTAssertEqual(error.localizedDescription, "failed")
            XCTAssertEqual(MusicFallbackNotice.attributed(error), "晨风音源：failed")
        }
        XCTAssertEqual(emptyAsked, 2) // flac→320k
    }

    func testConcurrentActionEnvelopesAndReverseOrderReplies() async throws {
        let host = ScriptTestHost(), store = MusicScriptStore(file: try location()) { host }
        try await store.enable(script("Active"))
        var pending = [Object]()
        host.sent = { action, req in
            XCTAssertEqual(action, "request")
            let data = req["data"] as! Object, info = data["info"] as! Object, song = info["musicInfo"] as! Object
            XCTAssertEqual(data["source"] as? String, "kg")
            XCTAssertEqual(info["type"] as? String, data["action"] as? String == "lyric" ? "music" : "320k")
            XCTAssertEqual(song["songmid"] as? String, "632"); XCTAssertEqual(song["hash"] as? String, "HASH")
            XCTAssertEqual(song["name"] as? String, "Title"); XCTAssertEqual(song["singer"] as? String, "Artist")
            pending.append(req)
            if pending.count == 2 {
                XCTAssertNotEqual(pending[0]["requestKey"] as? String, pending[1]["requestKey"] as? String)
                for req in pending.reversed() {
                    host.reply(req, value: (req["data"] as! Object)["action"] as? String == "lyric" ? "[00:01]text" : "https://media.example/song")
                }
            }
        }
        let song = item
        async let url = store.musicURL(for: song)
        async let lyric = store.lyric(for: song)
        let values = try await (url, lyric)
        XCTAssertEqual(values.0.absoluteString, "https://media.example/song"); XCTAssertEqual(values.1, "[00:01]text")
    }

    /// 播放路径取回直链 + 源站实际交付音质（回包 data.type）；下载路径 musicURL 兼容包装只取直链。
    func testMusicURLInfoCapturesSourceTypeAndPlainURLWrapperIgnoresIt() async throws {
        let host = ScriptTestHost(), store = MusicScriptStore(file: try location()) { host }
        try await store.enable(script("Typed"))
        host.sent = { _, req in host.reply(req, value: "https://media.example/flac", type: "flac") }
        let info = try await store.musicURLInfo(for: item, quality: "320k")
        XCTAssertEqual(info.url.absoluteString, "https://media.example/flac")
        XCTAssertEqual(info.type, "flac")
        let plain = try await store.musicURL(for: item)
        XCTAssertEqual(plain.absoluteString, "https://media.example/flac")
        try store.disable()
    }

    func testRequestedAndFallbackQualityReachActualRequestEnvelope() async throws {
        let examples: [(String, [String], String)] = [
            ("128k", ["flac24bit", "320k", "flac", "128k"], "128k"),
            ("320k", ["128k", "320k", "flac"], "320k"),
            ("flac", ["128k", "flac", "flac24bit"], "flac"),
            ("flac24bit", ["128k", "flac24bit"], "flac24bit"),
            ("flac24bit", ["128k", "320k", "flac"], "flac"),
            ("flac", ["flac24bit", "128k", "320k"], "320k"),
            ("128k", ["flac24bit", "flac", "320k"], "320k"),
            ("invalid", ["unknown", "flac", "320k"], "320k"),
        ]
        for (requested, supported, expected) in examples {
            for advertised in [supported, Array(supported.reversed())] {
                let host = ScriptTestHost(), store = MusicScriptStore(file: try location()) { host }
                host.qualities = advertised
                try await store.enable(script("Quality"))
                var requestCount = 0
                host.sent = { action, request in
                    requestCount += 1
                    XCTAssertEqual(action, "request")
                    let data = request["data"] as! Object, info = data["info"] as! Object
                    XCTAssertEqual(data["action"] as? String, "musicUrl")
                    XCTAssertEqual(data["source"] as? String, "kg")
                    XCTAssertEqual(info["type"] as? String, expected)
                    host.reply(request, value: "https://media.example/\(expected)")
                }
                let url = try await store.musicURL(for: item, quality: requested)
                XCTAssertEqual(url.lastPathComponent, expected)
                XCTAssertEqual(requestCount, 1)
                try store.disable()
            }
        }
    }

    func testPlaybackAndDownloadPreferenceRequestsStayIndependent() async throws {
        let name = "MusicScriptQualityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = MusicPreferences(defaults: defaults)
        preferences.playbackQuality = "320k"
        preferences.downloadQuality = "flac24bit"
        let host = ScriptTestHost(), store = MusicScriptStore(file: try location()) { host }
        host.qualities = ["flac24bit", "128k", "320k"]
        try await store.enable(script("Independent"))
        var pending = [Object](), requested = [String]()
        host.sent = { _, request in
            let info = (request["data"] as! Object)["info"] as! Object
            let quality = info["type"] as! String
            requested.append(quality)
            pending.append(request)
            if pending.count == 2 {
                for request in pending.reversed() {
                    let info = (request["data"] as! Object)["info"] as! Object
                    host.reply(request, value: "https://media.example/\(info["type"] as! String)")
                }
            }
        }
        let song = item, playbackQuality = preferences.playbackQuality, downloadQuality = preferences.downloadQuality
        async let playback = store.musicURL(for: song, quality: playbackQuality)
        async let download = store.musicURL(for: song, quality: downloadQuality)
        let results = try await (playback, download)
        XCTAssertEqual(results.0.lastPathComponent, "320k")
        XCTAssertEqual(results.1.lastPathComponent, "flac24bit")
        XCTAssertEqual(Set(requested), ["320k", "flac24bit"])
        try store.disable()
    }

    func testNoSupportedQualityFailsBeforeRequestAndDoesNotBreakLyrics() async throws {
        for qualities in [[], ["unknown"]] {
            let host = ScriptTestHost(), store = MusicScriptStore(file: try location()) { host }
            host.qualities = qualities
            try await store.enable(script("Lyrics"))
            host.sent = { _, _ in XCTFail("Sent a request without a supported quality") }
            do { _ = try await store.musicURL(for: item, quality: "unknown"); XCTFail("Accepted unsupported quality") }
            catch { XCTAssertTrue(error.localizedDescription.contains("音质")) }
            host.sent = { _, request in
                let info = (request["data"] as! Object)["info"] as! Object
                XCTAssertEqual(info["type"] as? String, "music")
                host.reply(request, value: "[00:01]lyrics")
            }
            let lyric = try await store.lyric(for: item)
            XCTAssertEqual(lyric, "[00:01]lyrics")
            try store.disable()
        }
    }

    func testUnsupportedTimeoutInvalidResultAndRemoval() async throws {
        let host = ScriptTestHost(), store = MusicScriptStore(file: try location(), timeout: 60_000_000) { host }
        let active = try script("Active")
        host.actions = ["musicUrl"]
        try await store.enable(active)
        do { _ = try await store.lyric(for: item); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("歌词")) }
        do { _ = try await store.musicURL(for: item); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("超时")) }
        host.sent = { _, req in host.reply(req, value: "file:///untrusted") }
        do { _ = try await store.musicURL(for: item); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("HTTP")) }
        host.sent = { _, _ in try! store.remove(active.id) }
        do { _ = try await store.musicURL(for: item); XCTFail() } catch is CancellationError {}
        XCTAssertTrue(host.destroyed)
    }

    func testScriptInitiatedHTTPEnvelope() async throws {
        let host = ScriptTestHost(), store = MusicScriptStore(file: try location(), http: http()) { host }
        try await store.enable(script("Active"))
        var resolverRequest: Object?
        host.sent = { action, req in
            if action == "request" {
                resolverRequest = req
                host.event("request", ["requestKey": "http-1", "url": "https://provider.example/query", "options": ["method": "GET"]])
            } else {
                XCTAssertEqual(action, "response"); XCTAssertEqual(req["requestKey"] as? String, "http-1"); XCTAssertTrue(req["error"] is NSNull)
                let response = req["response"] as! Object, body = response["body"] as! Object
                XCTAssertEqual(response["statusCode"] as? Int, 200)
                host.reply(resolverRequest!, value: body["url"] as! String)
            }
        }
        let url = try await store.musicURL(for: item)
        XCTAssertEqual(url.absoluteString, "https://media.example/track.mp3")
    }

    func testAlreadyDeliveredReplyCannotEscapeAfterDisable() async throws {
        let host = ScriptTestHost(), store = MusicScriptStore(file: try location()) { host }
        try await store.enable(script("Active"))
        host.sent = { _, req in
            host.reply(req, value: "https://media.example/old")
            try! store.disable()
        }
        do { _ = try await store.musicURL(for: item); XCTFail("Returned a disabled script's URL") } catch is CancellationError {}
    }

    // MARK: 多源启用池（FR-005 / FR-007 / BR-001…004）

    private func legacyArchive(_ script: MusicScript, active: UUID?) throws -> Data {
        var legacy: Object = ["scripts": [try MusicScriptWire.decode(String(decoding: try JSONEncoder().encode(script), as: UTF8.self))]]
        if let active { legacy["activeID"] = active.uuidString }
        return try JSONSerialization.data(withJSONObject: legacy)
    }

    /// 旧单 activeID 存档读取迁移：启用集合=[旧 activeID]；无 activeID 则全空；
    /// 迁移态写回新结构不丢数据，且不再携带任何 activeID（使用中）字段。
    func testLegacySingleActiveArchiveMigratesToEnabledPool() throws {
        let old = try script("Legacy")
        let file = try location()
        try legacyArchive(old, active: old.id).write(to: file)
        let store = MusicScriptStore(file: file)
        XCTAssertNil(store.loadError)
        XCTAssertEqual(store.scripts.map(\.id), [old.id])
        XCTAssertEqual(store.enabledIDs, [old.id])
        try store.importDisabled(try script("Added"))
        let reopened = MusicScriptStore(file: file)
        XCTAssertEqual(reopened.enabledIDs, [old.id])
        XCTAssertEqual(reopened.scripts.map(\.name), ["Legacy", "Added"])
        let keys = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        XCTAssertFalse(keys.keys.contains("activeID")) // 使用中字段不再落盘
        let empty = try location()
        try legacyArchive(old, active: nil).write(to: empty)
        let bare = MusicScriptStore(file: empty)
        XCTAssertNil(bare.loadError)
        XCTAssertEqual(bare.scripts.map(\.name), ["Legacy"])
        XCTAssertTrue(bare.enabledIDs.isEmpty)
    }

    /// 迁移出的启用池可直接解析（引擎懒启动，不重跑导入）。
    func testMigratedLegacyPoolResolves() async throws {
        let old = try script("Legacy")
        let file = try location()
        try legacyArchive(old, active: old.id).write(to: file)
        let host = ScriptTestHost()
        let store = MusicScriptStore(file: file) { host }
        XCTAssertEqual(store.enabledIDs, [old.id])
        XCTAssertNil(host.loaded)
        host.sent = { _, req in host.reply(req, value: "[00:01]migrated") }
        let text = try await store.lyric(for: item)
        XCTAssertEqual(text, "[00:01]migrated")
    }

    /// BR-001/FR-005 轮换：启用池按列表顺序解析；失败自动尝试下一个；成功即记录最近播放源（仅内存）；
    /// 全部穷尽抛最后一个错误（由 session 回落内置站兜底）；取消/删除立即中断不轮换。
    func testEnabledPoolRotatesInListOrderAndThrowsWhenExhausted() async throws {
        var hosts = [ScriptTestHost]()
        let file = try location()
        let store = MusicScriptStore(file: file) {
            let host = ScriptTestHost(); hosts.append(host); return host
        }
        let pool = try [script("S1"), script("S2"), script("S3")]
        for script in pool { try await store.enable(script) }
        var asked = [0, 0, 0]
        func failReply(_ index: Int, _ host: ScriptTestHost, _ message: String) {
            host.sent = { _, req in
                asked[index] += 1
                host.event("response", ["requestKey": req["requestKey"]!, "status": false, "errorMessage": message])
            }
        }
        func okReply(_ index: Int, _ host: ScriptTestHost, _ value: String) {
            host.sent = { _, req in asked[index] += 1; host.reply(req, value: value) }
        }
        failReply(0, hosts[0], "源1失败")
        okReply(1, hosts[1], "https://media.example/s2")
        hosts[2].sent = { _, _ in XCTFail("S3 不应被触发") }

        let resolved = try await store.musicURLInfo(for: item, quality: "128k")
        XCTAssertEqual(resolved.url.absoluteString, "https://media.example/s2")
        XCTAssertEqual(resolved.source.id, pool[1].id) // S1 失败轮换到 S2 成功
        XCTAssertEqual(asked, [1, 1, 0])           // 依序 S1→S2，S3 未触发

        okReply(0, hosts[0], "https://media.example/s1")
        let second = try await store.musicURLInfo(for: item)
        XCTAssertEqual(second.source.id, pool[0].id) // 每次解析仍从列表第一个开始
        XCTAssertEqual(asked, [2, 1, 0])

        failReply(0, hosts[0], "源1失败"); failReply(1, hosts[1], "源2失败"); failReply(2, hosts[2], "源3失败")
        do { _ = try await store.musicURLInfo(for: item); XCTFail("启用池穷尽应抛错交内置站兜底") }
        catch { XCTAssertEqual(error.localizedDescription, "源3失败") }
        XCTAssertEqual(asked, [3, 2, 1])
        XCTAssertEqual(hosts.count, 3) // 引擎常驻复用，未反复重建
        XCTAssertEqual(MusicScriptStore(file: file) { ScriptTestHost() }.enabledIDs, pool.map(\.id)) // 池序落盘
    }

    /// BR-003：轮换总控关闭（allowRotation=false）时只试启用池第一个，失败即报错不轮换。
    func testRotationDisabledPinsFirstEnabledSource() async throws {
        var hosts = [ScriptTestHost]()
        let store = MusicScriptStore(file: try location()) {
            let host = ScriptTestHost(); hosts.append(host); return host
        }
        let first = try script("First"), second = try script("Second")
        try await store.enable(first); try await store.enable(second)
        var secondAsked = 0
        hosts[0].sent = { _, req in
            hosts[0].event("response", ["requestKey": req["requestKey"]!, "status": false, "errorMessage": "首选源失败"])
        }
        hosts[1].sent = { _, req in secondAsked += 1; hosts[1].reply(req, value: "https://media.example/x") }
        do { _ = try await store.musicURLInfo(for: item, quality: "128k", allowRotation: false); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "首选源失败") }
        XCTAssertEqual(secondAsked, 0)
    }

    /// BR-004/AC-007 删源语义：下一个启用源按列表顺序向后（到头回绕）；唯一启用源返回 nil。
    func testNextEnabledSourceAfterRemovalFollowsListOrderOrNil() async throws {
        let store = MusicScriptStore(file: try location()) { ScriptTestHost() }
        let pool = try [script("S1"), script("S2"), script("S3")]
        for script in pool { try await store.enable(script) }
        XCTAssertEqual(store.nextEnabledSource(after: pool[1].id)?.id, pool[2].id) // [S1,S2,S3] 删 S2 → S3
        XCTAssertEqual(store.nextEnabledSource(after: pool[2].id)?.id, pool[0].id) // 尾部回绕
        XCTAssertEqual(store.nextEnabledSource(after: pool[0].id)?.id, pool[1].id)
        XCTAssertEqual(store.nextEnabledSource(after: UUID())?.id, pool[0].id)     // 不在池中 → 池首
        try store.remove(pool[0].id); try store.remove(pool[1].id)
        XCTAssertNil(store.nextEnabledSource(after: pool[2].id))                   // 唯一启用源 → nil
    }

    /// 删除最近播放使用的源：其余启用源保留、其引擎停机并落盘。
    func testRemovingLastPlayedSourceKeepsRestOfPoolAndStopsItsEngine() async throws {
        var hosts = [ScriptTestHost]()
        let file = try location()
        let store = MusicScriptStore(file: file) {
            let host = ScriptTestHost(); hosts.append(host); return host
        }
        let pool = try [script("S1"), script("S2"), script("S3")]
        for script in pool { try await store.enable(script) }
        hosts[0].sent = { _, req in
            hosts[0].event("response", ["requestKey": req["requestKey"]!, "status": false, "errorMessage": "源1失败"])
        }
        hosts[1].sent = { _, req in hosts[1].reply(req, value: "https://media.example/s2") }
        _ = try await store.musicURLInfo(for: item) // 轮换到 S2
        try store.remove(pool[1].id)
        XCTAssertEqual(store.enabledIDs, [pool[0].id, pool[2].id])
        XCTAssertTrue(hosts[1].destroyed)
        let reopened = MusicScriptStore(file: file) { ScriptTestHost() }
        XCTAssertEqual(reopened.enabledIDs, [pool[0].id, pool[2].id])
    }

    /// 停用语义：清空启用池、停引擎，脚本保留不删。
    func testDisableClearsEnabledPoolButKeepsScripts() async throws {
        let file = try location(), host = ScriptTestHost(), store = MusicScriptStore(file: file) { host }
        let pool = try [script("S1"), script("S2")]
        for script in pool { try await store.enable(script) }
        try store.disable()
        XCTAssertTrue(store.enabledIDs.isEmpty)
        XCTAssertEqual(store.scripts.map(\.id), pool.map(\.id))
        XCTAssertTrue(host.destroyed)
        let reopened = MusicScriptStore(file: file)
        XCTAssertTrue(reopened.enabledIDs.isEmpty); XCTAssertNil(reopened.loadError)
    }

    /// 停用单源（disable(id:)）：仅移出启用池、停其引擎、脚本保留并落盘；非最近播放源返回 nil。
    func testDisableSingleSourceRemovesOnlyItFromPoolAndStopsItsEngine() async throws {
        var hosts = [ScriptTestHost]()
        let file = try location()
        let store = MusicScriptStore(file: file) {
            let host = ScriptTestHost(); hosts.append(host); return host
        }
        let pool = try [script("S1"), script("S2"), script("S3")]
        for script in pool { try await store.enable(script) }
        XCTAssertNil(try store.disable(pool[2].id)) // 非最近播放源：无切换语义
        XCTAssertEqual(store.enabledIDs, [pool[0].id, pool[1].id])
        XCTAssertEqual(store.scripts.map(\.id), pool.map(\.id)) // 脚本保留
        XCTAssertTrue(hosts[2].destroyed)
        XCTAssertFalse(hosts[0].destroyed); XCTAssertFalse(hosts[1].destroyed)
        let reopened = MusicScriptStore(file: file) { ScriptTestHost() }
        XCTAssertEqual(reopened.enabledIDs, [pool[0].id, pool[1].id])
        XCTAssertEqual(reopened.scripts.count, 3)
    }

    /// 最近播放源停用的切换决策：按 nextEnabledSource 语义返回列表顺序向后（到头回绕）的接续源，
    /// 仅停用源引擎停机、池变更落盘。
    func testDisablingLastPlayedSourceReturnsRotationSuccessor() async throws {
        var hosts = [ScriptTestHost]()
        let file = try location()
        let store = MusicScriptStore(file: file) {
            let host = ScriptTestHost(); hosts.append(host); return host
        }
        let pool = try [script("S1"), script("S2"), script("S3")]
        for script in pool { try await store.enable(script) }
        hosts[0].sent = { _, req in hosts[0].reply(req, value: "https://media.example/s1") }
        _ = try await store.musicURLInfo(for: item) // S1 成为最近播放源
        XCTAssertEqual(try store.disable(pool[0].id)?.id, pool[1].id) // 向后取 S2
        XCTAssertTrue(hosts[0].destroyed); XCTAssertFalse(hosts[1].destroyed)
        XCTAssertEqual(store.enabledIDs, [pool[1].id, pool[2].id])
        XCTAssertEqual(MusicScriptStore(file: file) { ScriptTestHost() }.enabledIDs, [pool[1].id, pool[2].id]) // 池变更落盘
        hosts[1].sent = { _, req in
            hosts[1].event("response", ["requestKey": req["requestKey"]!, "status": false, "errorMessage": "源2失败"])
        }
        hosts[2].sent = { _, req in hosts[2].reply(req, value: "https://media.example/s3") }
        _ = try await store.musicURLInfo(for: item) // S2 失败轮换 → S3 成为最近播放源
        XCTAssertEqual(try store.disable(pool[2].id)?.id, pool[1].id) // 尾部回绕到 S2
        XCTAssertEqual(store.enabledIDs, [pool[1].id])
    }

    /// 唯一启用源被停用：返回 nil（无接续源，播放方应停止），池清空、脚本保留。
    func testDisablingSoleLastPlayedSourceReturnsNil() async throws {
        var hosts = [ScriptTestHost]()
        let store = MusicScriptStore(file: try location()) {
            let host = ScriptTestHost(); hosts.append(host); return host
        }
        let only = try script("Only")
        try await store.enable(only)
        hosts[0].sent = { _, req in hosts[0].reply(req, value: "https://media.example/x") }
        _ = try await store.musicURLInfo(for: item)
        XCTAssertNil(try store.disable(only.id))
        XCTAssertTrue(store.enabledIDs.isEmpty)
        XCTAssertEqual(store.scripts.map(\.id), [only.id])
        XCTAssertTrue(hosts[0].destroyed)
    }

    /// 停用未知/未启用源：no-op 不落盘。
    func testDisablingUnknownOrDisabledIDIsNoOp() async throws {
        let file = try location(), store = MusicScriptStore(file: file) { ScriptTestHost() }
        let only = try script("Only")
        try await store.enable(only)
        let outside = try script("Outside")
        try store.importDisabled(outside)
        let before = try Data(contentsOf: file)
        XCTAssertNil(try store.disable(UUID()))
        XCTAssertNil(try store.disable(outside.id))
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(store.enabledIDs, [only.id])
    }

    /// 启用池排序（moveUp/moveDown）：仅池内源生效、相邻交换并落盘；池首上移/池尾下移/停用源 no-op。
    func testMoveUpAndDownReorderEnabledPoolAndPersist() async throws {
        let file = try location(), store = MusicScriptStore(file: file) { ScriptTestHost() }
        let pool = try [script("S1"), script("S2"), script("S3")]
        for script in pool { try await store.enable(script) }
        let outside = try script("Outside")
        try store.importDisabled(outside)
        try store.moveUp(pool[1].id)
        XCTAssertEqual(store.enabledIDs, [pool[1].id, pool[0].id, pool[2].id])
        try store.moveDown(pool[1].id)
        XCTAssertEqual(store.enabledIDs, [pool[0].id, pool[1].id, pool[2].id])
        try store.moveUp(pool[0].id) // 池首 no-op
        try store.moveDown(pool[2].id) // 池尾 no-op
        try store.moveUp(outside.id) // 停用源 no-op
        try store.moveDown(UUID()) // 未知源 no-op
        XCTAssertEqual(store.enabledIDs, [pool[0].id, pool[1].id, pool[2].id])
        try store.moveUp(pool[2].id); try store.moveUp(pool[2].id)
        XCTAssertEqual(store.enabledIDs, [pool[2].id, pool[0].id, pool[1].id])
        let reopened = MusicScriptStore(file: file) { ScriptTestHost() }
        XCTAssertEqual(reopened.enabledIDs, [pool[2].id, pool[0].id, pool[1].id])
    }

    /// AC-007 播放联动回调：停用/删除最近播放源时触发（被移源、按 nextEnabledSource 语义的接续源）；
    /// 其他源不触发；无接续源带 nil。
    func testPrefetchDoesNotReplaceTheCurrentPlaybackSource() async throws {
        var hosts = [ScriptTestHost]()
        let store = MusicScriptStore(file: try location()) {
            let host = ScriptTestHost(); hosts.append(host); return host
        }
        let current = try script("Current")
        let next = try script("Next")
        try await store.enable(current)
        try await store.enable(next)
        hosts[0].sent = { _, req in hosts[0].reply(req, value: "https://media.example/current.mp3") }
        hosts[1].sent = { _, req in hosts[1].reply(req, value: "https://media.example/next.mp3") }
        _ = try await store.musicURLInfo(for: item, startingFrom: current)
        _ = try await store.musicURLInfo(for: item, startingFrom: next, markAsUsed: false)
        var removed: [UUID] = []
        store.onActiveSourceRemoved = { source, _ in removed.append(source.id) }
        try store.disable(next.id)
        XCTAssertTrue(removed.isEmpty)
        try store.disable(current.id)
        XCTAssertEqual(removed, [current.id])
    }

    func testDisableOrRemoveLastPlayedSourceFiresHandoffWithRotationSuccessor() async throws {
        var hosts = [ScriptTestHost]()
        let store = MusicScriptStore(file: try location()) {
            let host = ScriptTestHost(); hosts.append(host); return host
        }
        var handoffs = [(id: UUID, replacement: UUID?)]()
        store.onActiveSourceRemoved = { removed, replacement in handoffs.append((removed.id, replacement?.id)) }
        let pool = try [script("S1"), script("S2"), script("S3")]
        for script in pool { try await store.enable(script) }
        hosts[0].sent = { _, req in hosts[0].reply(req, value: "https://media.example/s1") }
        _ = try await store.musicURLInfo(for: item) // S1 成为最近播放源
        try store.disable(pool[2].id) // 停用非最近播放源 → 不触发
        XCTAssertTrue(handoffs.isEmpty)
        try store.disable(pool[0].id) // 停用最近播放源 → 触发，接续 S2
        XCTAssertEqual(handoffs.count, 1)
        XCTAssertEqual(handoffs[0].id, pool[0].id); XCTAssertEqual(handoffs[0].replacement, pool[1].id)
        let fourth = try script("S4")
        try await store.enable(fourth) // 池 [S2, S4]
        hosts[1].sent = { _, req in hosts[1].reply(req, value: "https://media.example/s2") }
        _ = try await store.musicURLInfo(for: item) // 池首 S2 成为最近播放源
        try store.remove(pool[1].id) // 删除最近播放源 → 触发，接续 S4
        XCTAssertEqual(handoffs.count, 2)
        XCTAssertEqual(handoffs[1].id, pool[1].id); XCTAssertEqual(handoffs[1].replacement, fourth.id)
        hosts[3].sent = { _, req in hosts[3].reply(req, value: "https://media.example/s4") }
        _ = try await store.musicURLInfo(for: item) // 唯一启用源 S4 成为最近播放源
        try store.remove(fourth.id) // → 接续 nil
        XCTAssertEqual(handoffs.count, 3); XCTAssertNil(handoffs[2].replacement)
        let spare = try script("Spare")
        try await store.enable(spare)
        try store.remove(spare.id) // 非最近播放源删除 → 不触发
        XCTAssertEqual(handoffs.count, 3)
    }

    /// 接续切换解析：startingFrom 指定接续源优先起试（按池序回绕轮换）；指定源不在池中则维持池序。
    func testResolveStartingFromPreferredSourceTriesItFirst() async throws {
        var hosts = [ScriptTestHost]()
        let store = MusicScriptStore(file: try location()) {
            let host = ScriptTestHost(); hosts.append(host); return host
        }
        let pool = try [script("S1"), script("S2"), script("S3")]
        for script in pool { try await store.enable(script) }
        var asked = [0, 0, 0]
        func failReply(_ index: Int, _ message: String) {
            hosts[index].sent = { _, req in
                asked[index] += 1
                hosts[index].event("response", ["requestKey": req["requestKey"]!, "status": false, "errorMessage": message])
            }
        }
        func okReply(_ index: Int, _ value: String) {
            hosts[index].sent = { _, req in asked[index] += 1; hosts[index].reply(req, value: value) }
        }
        okReply(1, "https://media.example/s2")
        let first = try await store.musicURLInfo(for: item, startingFrom: pool[1])
        XCTAssertEqual(first.source.id, pool[1].id) // S2 优先起试，S1 未问
        XCTAssertEqual(asked, [0, 1, 0])
        failReply(1, "源2失败")
        okReply(2, "https://media.example/s3")
        let second = try await store.musicURLInfo(for: item, startingFrom: pool[1])
        XCTAssertEqual(second.source.id, pool[2].id) // S2 失败 → 按池序轮换落 S3（S1 未问）
        XCTAssertEqual(asked, [0, 2, 1])
        let ghost = try script("Ghost")
        okReply(0, "https://media.example/s1")
        let third = try await store.musicURLInfo(for: item, startingFrom: ghost)
        XCTAssertEqual(third.source.id, pool[0].id) // 不在池中 → 维持池序从 S1
        XCTAssertEqual(asked, [1, 2, 1])
    }

    /// BR-002：启用池为空时解析维持「尚未启用音源」，且不创建引擎。
    func testEmptyEnabledPoolKeepsNoSourceError() async throws {
        let store = MusicScriptStore(file: try location()) {
            XCTFail("空启用池不应创建引擎"); throw MusicScriptError("此平台没有原生音源引擎。")
        }
        try store.importDisabled(try script("Disabled"))
        do { _ = try await store.musicURLInfo(for: item); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "尚未启用音源。") }
    }

    // MARK: 默认音源 = 启用池首（FR-014/FR-015/FR-016/BR-003）

    /// BR-003：默认源恒等于启用池首项，排序变化立即改变默认——下载/歌词路径固定池首解析，
    /// moveUp 后默认源从 S1 即时变为 S2（UI「默认」徽标同源于 enabledIDs.first，随排序即时跟随）。
    func testReorderingPoolMovesDefaultSourceImmediately() async throws {
        var hosts = [ScriptTestHost]()
        let store = MusicScriptStore(file: try location()) {
            let host = ScriptTestHost(); hosts.append(host); return host
        }
        let pool = try [script("S1"), script("S2")]
        for script in pool { try await store.enable(script) }
        XCTAssertEqual(store.enabledIDs.first, pool[0].id) // 默认 = 池首 S1
        hosts[1].sent = { _, _ in XCTFail("默认源应为池首 S1") }
        hosts[0].sent = { _, req in hosts[0].reply(req, value: "https://media.example/s1") }
        try await store.musicURL(for: item) // 固定池首不轮换 → S1
        try store.moveUp(pool[1].id)
        XCTAssertEqual(store.enabledIDs.first, pool[1].id) // 排序变化 → 默认项立即跟随
        hosts[0].sent = { _, _ in XCTFail("上移后默认源应为 S2") }
        hosts[1].sent = { _, req in hosts[1].reply(req, value: "https://media.example/s2") }
        try await store.musicURL(for: item) // 固定新池首 → S2
    }

    /// FR-015：「使用中」状态不再外泄——解析成功不产生任何写盘、存档无 activeID 键；
    /// 旧存档遗留的 activeID 字段解码时被忽略，下次写盘即清除；停用/删除接续语义不依赖落盘标记。
    func testNoInUseStateLeaksToDiskOrAPI() async throws {
        let file = try location(), host = ScriptTestHost(), store = MusicScriptStore(file: file) { host }
        let source = try script("Pinned")
        try await store.enable(source)
        host.sent = { _, req in host.reply(req, value: "https://media.example/x") }
        let before = try Data(contentsOf: file)
        _ = try await store.musicURL(for: item) // 旧实现会在此把使用中标记写盘
        XCTAssertEqual(try Data(contentsOf: file), before) // 解析成功不落盘
        let persisted = try JSONSerialization.jsonObject(with: before) as! [String: Any]
        XCTAssertFalse(persisted.keys.contains("activeID"))
        // 遗留新格式存档（含 activeID 字段）：正常解码、不外泄；再次写盘清除该字段
        let stale = try location()
        var legacy = persisted
        legacy["activeID"] = source.id.uuidString
        try JSONSerialization.data(withJSONObject: legacy).write(to: stale)
        let reopened = MusicScriptStore(file: stale)
        XCTAssertNil(reopened.loadError)
        XCTAssertEqual(reopened.enabledIDs, [source.id])
        try reopened.importDisabled(try script("Later"))
        let rewritten = try JSONSerialization.jsonObject(with: Data(contentsOf: stale)) as! [String: Any]
        XCTAssertFalse(rewritten.keys.contains("activeID"))
        XCTAssertEqual(rewritten["enabledIDs"] as! [String], [source.id.uuidString])
    }

    // MARK: 同源降档兜底与源名归因（FR-010/FR-011/FR-014 / BR-001，T3）

    /// 从发往脚本的载荷里取当次请求音质档。
    private func tier(of request: Object) -> String {
        ((request["data"] as! Object)["info"] as! Object)["type"] as! String
    }

    /// AC-010：请求档取链失败（加密容器）→ 同源声明集合内沿固定链降档重试成功，
    /// 携带（首试档→实际档）降档信息；未失败过的解析降档信息为 nil。
    func testMusicURLFailureDowngradesWithinSameSourceDeclaredTiers() async throws {
        let host = ScriptTestHost(), store = MusicScriptStore(file: try location()) { host }
        host.qualities = ["flac24bit", "flac", "320k", "128k"]
        let source = try script("聆澜音源")
        try await store.enable(source)
        var requested = [String]()
        host.sent = { _, request in
            let tier = self.tier(of: request)
            requested.append(tier)
            if tier == "flac24bit" {
                host.reply(request, value: "https://dl.example/AIM00abc.mflac?guid=1", type: tier) // 加密容器
            } else {
                host.reply(request, value: "https://cdn.example.com/song.flac?t=1", type: tier)
            }
        }
        let resolved = try await store.musicURLInfo(for: item, quality: "flac24bit")
        XCTAssertEqual(requested, ["flac24bit", "flac"]) // 固定链 flac24bit→flac；320k/128k 未触及
        XCTAssertEqual(resolved.url.absoluteString, "https://cdn.example.com/song.flac?t=1")
        XCTAssertEqual(resolved.source.id, source.id)
        XCTAssertEqual(resolved.downgrade?.from, "flac24bit")
        XCTAssertEqual(resolved.downgrade?.to, "flac")
        // FR-010 提示文案：含源名、失败档与实际交付档（用户可读档名；全八档统一中文名，用户 2026-11-21 指令）。
        XCTAssertEqual(MusicFallbackNotice.downgrade(sourceName: "聆澜音源", from: "flac24bit", to: "flac", action: "播放"),
                       "聆澜音源暂不提供 高解析度无损 档，已用无损档播放")
        XCTAssertEqual(MusicFallbackNotice.downgrade(sourceName: "聆澜音源", from: "320k", to: "128k", action: "下载"),
                       "聆澜音源暂不提供 极高 档，已用标准档下载")
        // 首试即成功：无降档信息，不提示。
        host.sent = { _, request in host.reply(request, value: "https://cdn.example.com/hi.flac", type: self.tier(of: request)) }
        let plain = try await store.musicURLInfo(for: item, quality: "flac")
        XCTAssertNil(plain.downgrade)
        XCTAssertEqual(plain.url.lastPathComponent, "hi.flac")
    }

    /// BR-001/BR-002：降档只在 init 声明的 qualitys 集合内进行——未声明的档跳过不请求；
    /// 链底（128k）无降档空间，穷尽即抛（单源场景直接报错）并按源名归因。
    func testDowngradeSkipsUndeclaredTiersAndCannotGoBelowLowestDeclared() async throws {
        let skipping = ScriptTestHost(), skipStore = MusicScriptStore(file: try location()) { skipping }
        skipping.qualities = ["flac24bit", "128k"] // flac/320k 未声明
        try await skipStore.enable(script("Skip"))
        var requested = [String]()
        skipping.sent = { _, request in
            let tier = self.tier(of: request)
            requested.append(tier)
            if tier == "flac24bit" {
                skipping.reply(request, value: "https://aqqmusic.tc.qq.com/", type: tier) // 裸域名病态
            } else {
                skipping.reply(request, value: "https://cdn.example.com/low.mp3", type: tier)
            }
        }
        let resolved = try await skipStore.musicURLInfo(for: item, quality: "flac24bit")
        XCTAssertEqual(requested, ["flac24bit", "128k"])
        XCTAssertEqual(resolved.downgrade?.from, "flac24bit")
        XCTAssertEqual(resolved.downgrade?.to, "128k")
        try skipStore.disable()

        let bottom = ScriptTestHost(), bottomStore = MusicScriptStore(file: try location()) { bottom }
        bottom.qualities = ["128k"]
        try await bottomStore.enable(script("Bottom"))
        var asked = 0
        bottom.sent = { _, request in
            asked += 1
            bottom.event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "取链失败"])
        }
        do { _ = try await bottomStore.musicURLInfo(for: item, quality: "flac24bit"); XCTFail() }
        catch {
            XCTAssertEqual(error.localizedDescription, "取链失败") // 既有契约：localizedDescription 保持底层原因
            XCTAssertEqual(MusicFallbackNotice.attributed(error), "Bottom：取链失败") // FR-011 源名归因
        }
        XCTAssertEqual(asked, 1)
    }

    /// T5（AC-018/FR-018/BR-002）：扩档沿固定链在声明集合内降档——master 首试失败后
    /// 跳过未声明档直达 atmos_plus；提示文案用扩档中文名（母带/全景声+）。
    func testExtendedTierChainDowngradesWithinDeclaredSet() async throws {
        let host = ScriptTestHost(), store = MusicScriptStore(file: try location()) { host }
        host.qualities = ["master", "atmos_plus", "flac", "128k"] // atmos/hires/320k 未声明
        let source = try script("星海音源")
        try await store.enable(source)
        var requested = [String]()
        host.sent = { _, request in
            let tier = self.tier(of: request)
            requested.append(tier)
            if tier == "master" {
                host.reply(request, value: "https://aqqmusic.tc.qq.com/", type: tier) // 裸域名病态
            } else {
                host.reply(request, value: "https://cdn.example.com/song.flac?t=1", type: tier)
            }
        }
        let resolved = try await store.musicURLInfo(for: item, quality: "master")
        XCTAssertEqual(requested, ["master", "atmos_plus"]) // 固定链 master→atmos_plus；未声明档跳过
        XCTAssertEqual(resolved.url.absoluteString, "https://cdn.example.com/song.flac?t=1")
        XCTAssertEqual(resolved.source.id, source.id)
        XCTAssertEqual(resolved.type, "atmos_plus")
        XCTAssertEqual(resolved.downgrade?.from, "master")
        XCTAssertEqual(resolved.downgrade?.to, "atmos_plus")
        XCTAssertEqual(MusicFallbackNotice.downgrade(sourceName: "星海音源", from: "master", to: "atmos_plus", action: "播放"),
                       "星海音源暂不提供 母带 档，已用全景声+档播放")
    }

    /// T5（AC-018）：扩档协商结果直达请求信封——所选档未声明时按链内最近声明档发请求，
    /// 既有矩阵语义在新档上逐条成立（含声明内无更低档时的向上兜底）。
    func testExtendedQualityRequestsReachEnvelope() async throws {
        let examples: [(String, [String], String)] = [
            ("master", ["128k", "320k", "flac", "hires"], "hires"),
            ("hires", ["128k", "320k", "flac"], "flac"),
            ("flac24bit", ["master", "128k", "320k", "flac", "flac24bit"], "flac24bit"),
            ("flac24bit", ["master", "128k", "320k", "flac"], "flac"),
            ("atmos", ["master"], "master"), // 声明内无更低档 → 声明内最低更高档
            ("master", ["320k"], "320k"),
        ]
        for (requested, advertised, expected) in examples {
            let host = ScriptTestHost(), store = MusicScriptStore(file: try location()) { host }
            host.qualities = advertised
            try await store.enable(script("Extended"))
            var requestCount = 0
            host.sent = { _, request in
                requestCount += 1
                let info = (request["data"] as! Object)["info"] as! Object
                XCTAssertEqual(info["type"] as? String, expected)
                host.reply(request, value: "https://media.example/\(expected)", type: expected)
            }
            let info = try await store.musicURLInfo(for: item, quality: requested)
            XCTAssertEqual(info.url.lastPathComponent, expected)
            XCTAssertEqual(info.type, expected)
            XCTAssertEqual(requestCount, 1)
            if MusicQuality.downgrades(from: requested).contains(expected) {
                XCTAssertEqual(info.downgrade?.from, requested)
                XCTAssertEqual(info.downgrade?.to, expected)
            } else {
                XCTAssertNil(info.downgrade)
            }
            try store.disable()
        }
    }

    func testDowngradeNoticeUsesReplyTierEvenWhenFirstRequestSucceeds() async throws {
        let host = ScriptTestHost(), store = MusicScriptStore(file: try location()) { host }
        host.qualities = ["hires", "flac", "128k"]
        try await store.enable(script("Reported fallback"))
        host.sent = { _, request in
            XCTAssertEqual(self.tier(of: request), "hires")
            host.reply(request, value: "https://media.example/low.mp3", type: "128k")
        }
        let info = try await store.musicURLInfo(for: item, quality: "hires")
        XCTAssertEqual(info.type, "128k")
        XCTAssertEqual(info.downgrade?.from, "hires")
        XCTAssertEqual(info.downgrade?.to, "128k")
    }

    func testMissingReplyTierRemainsUnknownInsteadOfInventingHighQuality() async throws {
        let host = ScriptTestHost(), store = MusicScriptStore(file: try location()) { host }
        host.qualities = ["hires"]
        try await store.enable(script("Unknown format"))
        host.sent = { _, request in host.reply(request, value: "https://media.example/audio", type: nil) }
        let info = try await store.musicURLInfo(for: item, quality: "hires")
        XCTAssertNil(info.type)
        XCTAssertNil(info.downgrade)
    }

    /// SPEC 点名矩阵边界：所选档未声明且声明集合为空 → 走既有「音源没有可用音质」路径
    /// （session 声明校验在任何请求发出前抛出——未声明不请求，BR-002）。
    func testEmptyDeclaredQualitiesFallsBackToNoAvailableQualityPath() async throws {
        let host = ScriptTestHost(), store = MusicScriptStore(file: try location()) { host }
        host.qualities = []
        try await store.enable(script("Empty"))
        var asked = 0
        host.sent = { _, _ in asked += 1 }
        do { _ = try await store.musicURLInfo(for: item, quality: "master"); XCTFail() }
        catch {
            XCTAssertEqual(error.localizedDescription, "音源没有可用音质。")
        }
        XCTAssertEqual(asked, 0) // 声明校验在发请求前拦截：无任何载荷抵达脚本
        try store.disable()
    }

    /// BR-001 边界：同源降档穷尽后才轮换下一启用源；次源同样在自身声明集合内降档；
    /// 全部穷尽时 localizedDescription 保持底层原因、归因落在最后失败源。
    func testDowngradeExhaustionRotatesToNextSource() async throws {
        var hosts = [ScriptTestHost]()
        var declared = [["flac24bit", "flac"], ["flac24bit", "flac", "320k", "128k"]]
        let store = MusicScriptStore(file: try location()) {
            let host = ScriptTestHost()
            host.qualities = declared.removeFirst() // 声明集合在 init 握手前给定
            hosts.append(host); return host
        }
        let pool = try [script("S1"), script("S2")]
        for script in pool { try await store.enable(script) }
        var asked = [0, 0]
        var requested = [String]()
        hosts[0].sent = { _, request in
            asked[0] += 1
            requested.append("S1:\(self.tier(of: request))")
            hosts[0].event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "S1 全档失败"])
        }
        hosts[1].sent = { _, request in
            asked[1] += 1
            let tier = self.tier(of: request)
            requested.append("S2:\(tier)")
            if tier == "flac24bit" { hosts[1].reply(request, value: "https://aqqmusic.tc.qq.com/", type: tier) }
            else { hosts[1].reply(request, value: "https://cdn.example.com/s2.flac", type: tier) }
        }
        let resolved = try await store.musicURLInfo(for: item, quality: "flac24bit")
        XCTAssertEqual(requested, ["S1:flac24bit", "S1:flac", "S2:flac24bit", "S2:flac"]) // 先穷尽 S1 降档再轮换
        XCTAssertEqual(resolved.source.id, pool[1].id)
        XCTAssertEqual(resolved.downgrade?.from, "flac24bit")
        XCTAssertEqual(resolved.downgrade?.to, "flac")
        XCTAssertEqual(asked, [2, 2])

        hosts[0].sent = { _, request in
            asked[0] += 1
            hosts[0].event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "S1 全档失败"])
        }
        hosts[1].sent = { _, request in
            asked[1] += 1
            hosts[1].event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "S2 全档失败"])
        }
        do { _ = try await store.musicURLInfo(for: item, quality: "flac24bit"); XCTFail() }
        catch {
            XCTAssertEqual(error.localizedDescription, "S2 全档失败")
            XCTAssertEqual(MusicFallbackNotice.attributed(error), "S2：S2 全档失败")
        }
        XCTAssertEqual(asked, [4, 6]) // 每源各自穷尽声明链（S1 2 档 ×2 轮；S2 首轮 2 次 + 末轮 4 档穷尽）
    }

    /// 下载路径（固定池首不轮换）同样适用同源降档（FR-010）。
    func testDownloadPathAppliesSameSourceDowngrade() async throws {
        let host = ScriptTestHost(), store = MusicScriptStore(file: try location()) { host }
        host.qualities = ["flac24bit", "320k", "128k"] // flac 未声明
        try await store.enable(script("DL"))
        var requested = [String]()
        host.sent = { _, request in
            let tier = self.tier(of: request)
            requested.append(tier)
            if tier == "flac24bit" { host.reply(request, value: "https://dl.example/x.mflac", type: tier) }
            else { host.reply(request, value: "https://cdn.example.com/dl.mp3", type: tier) }
        }
        let url = try await store.musicURL(for: item, quality: "flac24bit")
        XCTAssertEqual(url.absoluteString, "https://cdn.example.com/dl.mp3")
        XCTAssertEqual(requested, ["flac24bit", "320k"])
    }

    /// FR-014/AC-014 池隔离回归：池内单脚本 musicUrl 抛异常（脚本异常 → status:false），该源按
    /// 声明链穷尽后作罢，其他源继续参与轮换且主流程不崩；池不丢源，失败源下轮解析仍参与。
    func testSingleScriptMusicUrlExceptionIsIsolatedWithinPool() async throws {
        var hosts = [ScriptTestHost]()
        var declared = [["320k", "128k"], ["320k"]] // 异常源声明两档：异常后按链穷尽
        let store = MusicScriptStore(file: try location()) {
            let host = ScriptTestHost()
            host.qualities = declared.removeFirst()
            hosts.append(host); return host
        }
        let pool = try [script("Glitchy"), script("Healthy")] // 避开桩宿主的「Broken」init 失败魔名
        for script in pool { try await store.enable(script) }
        var asked = [0, 0]
        hosts[0].sent = { _, request in
            asked[0] += 1
            hosts[0].event("response", ["requestKey": request["requestKey"]!, "status": false,
                                        "errorMessage": "TypeError: Cannot read property 'data' of undefined"])
        }
        hosts[1].sent = { _, request in asked[1] += 1; hosts[1].reply(request, value: "https://media.example/ok") }
        let resolved = try await store.musicURLInfo(for: item, quality: "320k")
        XCTAssertEqual(resolved.url.absoluteString, "https://media.example/ok") // 其他源继续参与轮换
        XCTAssertEqual(resolved.source.id, pool[1].id)
        XCTAssertEqual(asked, [2, 1]) // 异常源按声明链穷尽（2 档），健康源 1 次
        XCTAssertEqual(store.enabledIDs, pool.map(\.id)) // 池完整（单源失败不移除）
        hosts[0].sent = { _, request in asked[0] += 1; hosts[0].reply(request, value: "https://media.example/recovered") }
        let recovered = try await store.musicURLInfo(for: item, quality: "320k")
        XCTAssertEqual(recovered.source.id, pool[0].id) // 失败源下轮解析仍参与且可成功
        XCTAssertEqual(asked, [3, 1])
    }

    // MARK: 歌词音源优先与多音源规则（home-tabs-source-refresh T11：FR-016/FR-017/BR-005/BR-006）
    // 逐行歌词顺序（已下载 .lrc → 内嵌 → 音源 → 内置站点）的决策在 LyricSourceTests；此处锁音源侧：
    // 未命中判定（AC-024）、多音源尝试跟随「自动换源」（AC-025）、取词不改最近播放源。
    // 逐字歌词顺序（AC-027）仍由 KaraokeLyricsTests.swift 的既有用例（KaraokeSourceTests 等）锁定，
    // 本任务不改动。

    /// 歌词未命中的四种形态（AC-024／SPEC §11）。
    private enum LyricMiss: CaseIterable { case undeclared, failed, timedOut, blank }

    /// AC-024（含 SPEC §11 超时行）：音源未声明该站歌词、请求失败、超时或返回空白文本均视为未命中——
    /// 只试池首时抛错，LyricSource 回退内置站点；未声明不出网。
    func testUndeclaredFailedTimedOutOrBlankLyricFallsBackToBuiltin() async throws {
        for miss in LyricMiss.allCases {
            let host = ScriptTestHost()
            host.actions = miss == .undeclared ? ["musicUrl"] : ["musicUrl", "lyric"]
            let store = MusicScriptStore(file: try location(), timeout: miss == .timedOut ? 60_000_000 : 20_000_000_000) { host }
            try await store.enable(script("Only"))
            var requests = 0
            host.sent = { _, request in
                requests += 1
                switch miss {
                case .failed:
                    host.event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": "歌词请求失败"])
                case .blank: host.reply(request, value: " \n\t")
                case .undeclared, .timedOut: break // 未声明不出网；超时不回包
                }
            }
            let text = try await LyricSource.resolve(
                localOnly: false, persisted: "", embedded: "", builtin: { "在线词" },
                script: { [item] in try await store.lyric(for: item) })
            XCTAssertEqual(text, "在线词", "\(miss)")
            XCTAssertEqual(requests, miss == .undeclared ? 0 : 1, "\(miss)")
        }
    }

    /// AC-025/BR-005：歌词多音源尝试跟随「自动换源」——开：按换源优先级跳过未声明歌词的池首、
    /// 轮换过请求失败的源，取到第一个答词的源即停，全部未命中抛最后一个错误；关（含默认值——
    /// 下载持久化与逐字歌词脚本通道不轮换）：只试池首后抛错。均由 LyricSource 回退内置站点。
    func testLyricRotationFollowsAutoSwitchSource() async throws {
        var hosts = [ScriptTestHost]()
        let store = MusicScriptStore(file: try location()) {
            let host = ScriptTestHost()
            if hosts.isEmpty { host.actions = ["musicUrl"] } // 池首 S1 不声明歌词
            hosts.append(host)
            return host
        }
        let pool = try [script("S1"), script("S2"), script("S3")]
        for script in pool { try await store.enable(script) }
        var asked = [0, 0, 0]
        func failLyrics(_ index: Int, _ message: String) {
            hosts[index].sent = { _, request in
                asked[index] += 1
                hosts[index].event("response", ["requestKey": request["requestKey"]!, "status": false, "errorMessage": message])
            }
        }
        failLyrics(1, "源2歌词失败")
        hosts[2].sent = { _, request in asked[2] += 1; hosts[2].reply(request, value: "[00:01]from S3") }

        let text = try await store.lyric(for: item, allowRotation: true)
        XCTAssertEqual(text, "[00:01]from S3")
        XCTAssertEqual(asked, [0, 1, 1]) // S1 未声明不出网 → S2 失败 → S3 命中即停

        failLyrics(2, "源3歌词失败")
        do { _ = try await store.lyric(for: item, allowRotation: true); XCTFail("全部未命中应抛错回退内置站点") }
        catch { XCTAssertEqual(error.localizedDescription, "源3歌词失败") }
        XCTAssertEqual(asked, [0, 2, 2])

        do { _ = try await store.lyric(for: item); XCTFail("自动换源关闭（默认）时只试池首") }
        catch { XCTAssertEqual(error.localizedDescription, "当前音源不提供该站点的歌词。") }
        XCTAssertEqual(asked, [0, 2, 2])
    }

    /// 取词不改「最近播放源」：`resolve` 默认 `markAsUsed` 会把答词的源记为 playbackSourceID，改变
    /// 停用／删除「最近播放源」时的播放联动（AC-007）。歌词路径不标记——最近播放源为 S2 时池首 S1
    /// 答词，停用 S2 仍触发联动（接续 S1），停用 S1 不触发。
    func testLyricFetchDoesNotReplaceTheCurrentPlaybackSource() async throws {
        var hosts = [ScriptTestHost]()
        let store = MusicScriptStore(file: try location()) {
            let host = ScriptTestHost(); hosts.append(host); return host
        }
        let pool = try [script("S1"), script("S2")]
        for script in pool { try await store.enable(script) }
        hosts[1].sent = { _, request in hosts[1].reply(request, value: "https://media.example/s2") }
        _ = try await store.musicURLInfo(for: item, startingFrom: pool[1]) // S2 成为最近播放源
        var handoffs = [(removed: UUID, replacement: UUID?)]()
        store.onActiveSourceRemoved = { removed, replacement in handoffs.append((removed.id, replacement?.id)) }
        hosts[0].sent = { _, request in hosts[0].reply(request, value: "[00:01]from S1") }
        _ = try await store.lyric(for: item) // 池首 S1 答词
        try store.disable(pool[1].id)
        XCTAssertEqual(handoffs.map { $0.removed }, [pool[1].id]) // 最近播放源仍是 S2
        XCTAssertEqual(handoffs.map { $0.replacement }, [pool[0].id])
        try store.disable(pool[0].id)
        XCTAssertEqual(handoffs.count, 1) // 答词的 S1 从未成为最近播放源
    }

    #if canImport(CommonCrypto) && canImport(JavaScriptCore)
    func testImportedDocumentThroughNativeEngine() async throws {
        let file = try location(), store = MusicScriptStore(file: file, http: http())
        let doc = file.deletingLastPathComponent().appendingPathComponent("source.js")
        let code = #"""
        /** @name Native fixture */
        const {on, send, request, EVENT_NAMES} = globalThis.lx;
        on(EVENT_NAMES.request, async ({source, action, info}) => {
          if (action === 'lyric') return { lyric: '[00:01]' + info.musicInfo.name };
          return new Promise((resolve, reject) => request('https://fixture.example/' + info.musicInfo.hash,
            {method: 'get'}, (err, resp) => err ? reject(err) : resolve(resp.body.url)));
        });
        send(EVENT_NAMES.inited, {sources:{kg:{type:'music',actions:['musicUrl','lyric'],qualitys:['128k']}}});
        """#
        try Data(code.utf8).write(to: doc)
        let preview = try await store.preview(document: doc)
        try await store.enable(preview)
        let url = try await store.musicURL(for: item), lyric = try await store.lyric(for: item)
        XCTAssertEqual(url.absoluteString, "https://media.example/track.mp3"); XCTAssertEqual(lyric, "[00:01]Title")
        try store.disable()
    }

    // MARK: am-script-resolve T2 真实引擎端到端（真实 preload + UserApiEngineHost，形态同上方既有引擎用例）
    // 未声明 am 的 LX 形态脚本经 preload T1 注入获得 am 能力；脚本出站请求由 AMStubURLProtocol 捕获。
    // Linux host 引擎守卫不可用，与既有引擎用例同样编译排除，Apple 平台执行。

    /// 未声明 am 的 LX 形态 fixture（声明 kw）：musicUrl 把 {source, musicId(=songmid), quality(=协商档)}
    /// POST 至桩端点（ceru-v1 同型取链），信封/信包顶层键集经自定义头回传供契约断言。
    private static let amFixtureCode = #"""
    /** @name am passthrough fixture */
    const {on, send, request, EVENT_NAMES} = globalThis.lx;
    on(EVENT_NAMES.request, async ({source, action, info}) => {
      if (action !== 'musicUrl') return '[00:01]am';
      return new Promise((resolve, reject) => request('https://stub.example/am/resolve', {
        method: 'post',
        body: JSON.stringify({source, musicId: info.musicInfo.songmid, quality: info.type}),
        headers: {
          'Content-Type': 'application/json',
          'X-LX-Envelope-Keys': Object.keys({source, action, info}).sort().join(','),
          'X-LX-Info-Keys': Object.keys(info).sort().join(',')
        }
      }, (err, resp) => err ? reject(err) : resolve(resp.body.url)));
    });
    send(EVENT_NAMES.inited, {sources:{kw:{type:'music',actions:['musicUrl','lyric'],qualitys:['128k','320k']}}});
    """#

    private func enableAMFixture() async throws -> MusicScriptStore {
        AMStubURLProtocol.reset()
        addTeardownBlock { AMStubURLProtocol.reset() }
        let file = try location()
        let doc = file.deletingLastPathComponent().appendingPathComponent("am-source.js")
        try Data(Self.amFixtureCode.utf8).write(to: doc)
        let store = MusicScriptStore(file: file, http: stubbedHTTP())
        let preview = try await store.preview(document: doc)
        try await store.enable(preview)
        return store
    }

    /// FR-002/FR-003（AC-003）：真实引擎端到端——出站请求体恰为 {source:'am', musicId:<songmid>,
    /// quality:<协商档>}；信封顶层恰 {source, action, info}、info 顶层恰 {type, musicInfo}
    /// （无店面等契约外字段；musicInfo 内 fields 透传为既有行为，不断言删除）。
    func testAMContractBodyThroughNativeEngine() async throws {
        let store = try await enableAMFixture()
        AMStubURLProtocol.install { _ in (200, #"{"code":0,"url":"https://media.example/apple.m4a"}"#) }
        let reply = try await store.musicURLInfo(for: amItem, quality: "flac", allowRotation: false)
        XCTAssertEqual(reply.url.absoluteString, "https://media.example/apple.m4a")
        XCTAssertEqual(reply.type, "flac")
        XCTAssertNil(reply.downgrade) // 请求档在注入档内直取
        try store.disable()
        let bodies = AMStubURLProtocol.recordedBodies, headerSets = AMStubURLProtocol.recordedHeaders
        XCTAssertEqual(bodies.count, 1)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bodies[0]) as? Object)
        XCTAssertEqual(body.keys.sorted(), ["musicId", "quality", "source"]) // 契约字段恰好三个
        XCTAssertEqual(body["source"] as? String, "am")
        XCTAssertEqual(body["musicId"] as? String, "536115195") // musicId = songmid（Apple ID）
        XCTAssertEqual(body["quality"] as? String, "flac")
        let headers = try XCTUnwrap(headerSets.first)
        func header(_ name: String) -> String? { headers.first { $0.key.lowercased() == name }?.value }
        XCTAssertEqual(header("x-lx-envelope-keys"), "action,info,source") // 信封顶层契约
        XCTAssertEqual(header("x-lx-info-keys"), "musicInfo,type") // info 顶层契约——无店面等契约外字段
    }

    /// FR-003/FR-010（AC-004）：真实引擎端到端——am 沿注入档 ['320k','flac','hires'] 首试＋降档
    /// （hires 病态失败 → flac 成功）；请求档未声明（flac24bit）协商到注入档 flac 首试；
    /// 未声明档全程未触及。
    func testAMNegotiationAndDowngradeThroughNativeEngine() async throws {
        let store = try await enableAMFixture()
        AMStubURLProtocol.install { request in
            guard let map = try? JSONSerialization.jsonObject(with: AMStubURLProtocol.bodyData(of: request)) as? [String: Any] else {
                return (200, #"{"code":0,"url":"https://bare.example/"}"#)
            }
            switch map["quality"] as? String ?? "" {
            case "flac": return (200, #"{"code":0,"url":"https://cdn.example.com/am.flac"}"#)
            case "320k": return (200, #"{"code":0,"url":"https://cdn.example.com/am.mp3"}"#)
            default: return (200, #"{"code":0,"url":"https://bare.example/"}"#) // 裸域名病态 → 闸门失败降档
            }
        }
        let reply = try await store.musicURLInfo(for: amItem, quality: "hires", allowRotation: false)
        XCTAssertEqual(reply.url.absoluteString, "https://cdn.example.com/am.flac")
        XCTAssertEqual(reply.type, "flac")
        XCTAssertEqual(reply.downgrade?.from, "hires")
        XCTAssertEqual(reply.downgrade?.to, "flac")
        let negotiated = try await store.musicURLInfo(for: amItem, quality: "flac24bit", allowRotation: false)
        XCTAssertEqual(negotiated.url.absoluteString, "https://cdn.example.com/am.flac")
        XCTAssertEqual(negotiated.downgrade?.from, "flac24bit")
        XCTAssertEqual(negotiated.downgrade?.to, "flac")
        let qualities = AMStubURLProtocol.recordedBodies.compactMap { data -> String? in
            guard let map = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return map["quality"] as? String
        }
        XCTAssertEqual(qualities, ["hires", "flac", "flac"]) // 首试档＋同源降档；flac24bit/128k 未声明未触及
        try store.disable()
    }

    /// FR-004（AC-005）：真实引擎端到端——播放（musicURLInfo）与下载（musicURL 包装）经同一
    /// resolve 链，各自执行同一首试档＋同源降档序列并取得同一直链。
    func testAMPlaybackAndDownloadThroughNativeEngine() async throws {
        let store = try await enableAMFixture()
        AMStubURLProtocol.install { request in
            guard let map = try? JSONSerialization.jsonObject(with: AMStubURLProtocol.bodyData(of: request)) as? [String: Any],
                  map["quality"] as? String == "flac" else {
                return (200, #"{"code":0,"url":"https://bare.example/"}"#)
            }
            return (200, #"{"code":0,"url":"https://cdn.example.com/am.flac"}"#)
        }
        let playback = try await store.musicURLInfo(for: amItem, quality: "hires")
        let download = try await store.musicURL(for: amItem, quality: "hires")
        let qualities = AMStubURLProtocol.recordedBodies.compactMap { data -> String? in
            guard let map = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return map["quality"] as? String
        }
        XCTAssertEqual(qualities, ["hires", "flac", "hires", "flac"]) // 两入口各自走同一降档序列
        XCTAssertEqual(playback.url.absoluteString, "https://cdn.example.com/am.flac")
        XCTAssertEqual(download.absoluteString, playback.url.absoluteString)
        XCTAssertEqual(playback.downgrade?.from, "hires")
        XCTAssertEqual(playback.downgrade?.to, "flac")
        try store.disable()
    }
    #endif
}

/// am 端到端桩（T2）：捕获脚本出站请求（body/headers），响应由用例闭包编程。
/// static 状态跨 URLProtocol 会话队列访问，按 CheckURLProtocol 既有模式加锁。
private final class AMStubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: ((URLRequest) -> (Int, String))?
    nonisolated(unsafe) private static var bodies = [Data]()
    nonisolated(unsafe) private static var headers = [[String: String]]()

    static func install(_ respond: @escaping (URLRequest) -> (Int, String)) {
        lock.lock(); handler = respond; lock.unlock()
    }
    static func reset() { lock.lock(); handler = nil; bodies = []; headers = []; lock.unlock() }
    static var recordedBodies: [Data] { lock.lock(); defer { lock.unlock() }; return bodies }
    static var recordedHeaders: [[String: String]] { lock.lock(); defer { lock.unlock() }; return headers }

    /// URLProtocol 层 httpBody 常被转换为流，逐段读全。
    static func bodyData(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: 4096)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = Self.bodyData(of: request)
        Self.lock.lock()
        let respond = Self.handler
        Self.bodies.append(body)
        Self.headers.append(request.allHTTPHeaderFields ?? [:])
        Self.lock.unlock()
        let (status, payload) = respond?(request) ?? (404, "{}")
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
