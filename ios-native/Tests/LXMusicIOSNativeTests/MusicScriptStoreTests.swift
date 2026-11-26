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

@MainActor private final class ScriptTestHost: MusicScriptHosting {
    typealias Object = MusicScriptWire.Object
    var onScriptAction: ((Object) -> Void)?
    var sent: ((String, Object) -> Void)?
    var loaded: Object?
    var destroyed = false
    var actions = ["musicUrl", "lyric"]
    var qualities = ["320k"]

    func loadScript(scriptInfo: Object) {
        loaded = scriptInfo
        if scriptInfo["name"] as? String == "Broken" {
            onScriptAction?(["action": "init", "errorMessage": "syntax error", "data": "{\"status\":false,\"info\":null}"])
        } else {
            event("init", ["status": true, "info": ["sources": ["kg": ["actions": actions, "qualitys": qualities, "type": "music"] as Object]]])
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
    private func script(_ name: String) throws -> MusicScript {
        try MusicScript.preview(Data("/* @name \(name) */\nlx.on()".utf8), origin: "test.js")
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
    #endif
}
