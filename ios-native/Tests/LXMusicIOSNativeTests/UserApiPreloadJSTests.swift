import XCTest
import Foundation
@testable import LXMusicIOSNative

/// T1 preload JS 运行时测试：node harness 驱动真实 preload + fixture 脚本（离线，Linux/Apple 皆可跑）。
/// - 基线快照：官方 2.0.0 规范脚本行为不变（BR-007 只增不改）。
/// - 超集断言：btoa/atob、utils.zlib（桌面版语义）、lx.request follow_max 信封透传。
/// node 或引擎资源缺失时 XCTSkip（环境能力探测，不计失败、需如实报告）。
final class UserApiPreloadJSTests: XCTestCase {
    private func fixture(_ relative: String) throws -> URL {
        let url = Bundle.module.bundleURL.appendingPathComponent(relative)
        return try XCTUnwrap(FileManager.default.fileExists(atPath: url.path) ? url : nil, "missing fixture \(relative)")
    }

    private func locateNode() -> String? {
        if let custom = ProcessInfo.processInfo.environment["LX_TEST_NODE"], FileManager.default.isExecutableFile(atPath: custom) {
            return custom
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "command -v node"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    /// 引擎资源（preload/console）随主 target 资源 bundle 分发；SwiftPM 下与测试 bundle 同目录，
    /// 逐级向上查找兜底（Apple 测试宿主布局差异）。
    private func locateEngineResource(_ name: String) throws -> URL {
        var directory = Bundle.module.bundleURL
        for _ in 0...6 {
            let candidate = directory.deletingLastPathComponent()
                .appendingPathComponent("LXMusicIOSNative_LXMusicIOSNative.bundle/\(name)")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            directory = directory.deletingLastPathComponent()
        }
        throw XCTSkip("引擎资源不可达（\(name)），跳过 preload JS 测试")
    }

    /// 跑 harness 并回读事件数组。harness 桥语义与 LXUserApiEngine.mm 对齐（见 harness.js 头注）。
    private func runHarnessOutput(script: String, scenario: String? = nil) throws -> [String: Any] {
        guard let node = locateNode() else { throw XCTSkip("node 不可用，跳过 preload JS 测试") }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("lx-harness-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: output) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: node)
        process.arguments = [
            try fixture("Fixtures/userapi/harness.js").path,
            try locateEngineResource("user-api-preload.js").path,
            try locateEngineResource("console.js").path,
            try fixture("Fixtures/userapi/\(script)").path,
            output.path,
        ]
        if let scenario { process.arguments?.append(try fixture("Fixtures/userapi/\(scenario)").path) }
        let errorPipe = Pipe()
        process.standardError = errorPipe
        process.standardOutput = Pipe()
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw MusicScriptError("harness 失败：\(message.prefix(2000))")
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: output)) as? [String: Any])
    }

    private func runHarness(script: String) throws -> [[String: Any]] {
        try XCTUnwrap(runHarnessOutput(script: script)["events"] as? [[String: Any]])
    }

    /// 键序无关的 JSON 规范形（快照对照不受对象键序影响）。
    private func canonical(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    private func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        return value as? Double
    }

    // BR-007：官方 2.0.0 规范脚本（init/updateAlert/request + utils.crypto.md5 + utils.buffer）事件快照不变；
    // FR-001 例外：基线未声明 am，init sources 含运行时接纳注入的 am 条目（musicUrl + ['320k','flac','hires']）。
    func testOfficialBaseline20ScriptBehaviorSnapshot() throws {
        let events = try runHarness(script: "baseline-2.0.0.js")
        let expected = try JSONSerialization.jsonObject(with: Data(contentsOf: try fixture("Fixtures/userapi/baseline-expected.json"))) as? [String: Any]
        XCTAssertEqual(try canonical(events), try canonical(expected?["events"] as? [[String: Any]] ?? [:]))
    }

    // T5（AC-017/FR-017）：声明透传表——官方四档之外，hires/atmos/atmos_plus/master 同样进入
    // 引擎可用档集合（交集序=表序）；表外未知档仍拒绝。只声明官方四档的规范脚本行为
    // 由基线快照（上）锁定不变。
    func testExtendedQualitysPassThroughAndUnknownRejected() throws {
        let events = try runHarness(script: "extended-qualitys.js")
        let initEvent = try XCTUnwrap(events.first { ($0["action"] as? String) == "init" })
        let data = try XCTUnwrap(initEvent["data"] as? [String: Any])
        XCTAssertEqual((data["status"] as? NSNumber)?.boolValue, true)
        let sources = try XCTUnwrap(((data["info"] as? [String: Any])?["sources"]) as? [String: Any])
        XCTAssertEqual((sources["kw"] as? [String: Any])?["qualitys"] as? [String],
                       ["128k", "320k", "flac", "flac24bit", "hires", "atmos", "atmos_plus", "master"],
                       "声明内八档全透传（表序），未知档 hires_x/super_audio 被拒")
        XCTAssertEqual((sources["wy"] as? [String: Any])?["qualitys"] as? [String],
                       ["320k", "master"], "混排声明按表序输出，lossless 被拒")
        XCTAssertEqual((sources["tx"] as? [String: Any])?["qualitys"] as? [String], ["flac24bit"])
        XCTAssertEqual((sources["am"] as? [String: Any])?["qualitys"] as? [String], ["320k", "flac", "hires"])
        XCTAssertEqual((sources["am"] as? [String: Any])?["actions"] as? [String], ["musicUrl", "lyric"])
    }

    func testCeruV1ExportsRequestsNoticesAndFailures() throws {
        let output = try runHarnessOutput(script: "ceru-v1.js", scenario: "ceru-v1-scenario.json")
        let events = try XCTUnwrap(output["events"] as? [[String: Any]])
        let initData = try XCTUnwrap(events.first { $0["action"] as? String == "init" }?["data"] as? [String: Any])
        let sources = try XCTUnwrap((initData["info"] as? [String: Any])?["sources"] as? [String: Any])
        XCTAssertEqual(Set(sources.keys), ["kw", "am"])
        XCTAssertEqual((sources["am"] as? [String: Any])?["qualitys"] as? [String], ["flac"])
        XCTAssertEqual((sources["kw"] as? [String: Any])?["actions"] as? [String], ["musicUrl"])
        let update = try XCTUnwrap(events.first { $0["action"] as? String == "showUpdateAlert" }?["data"] as? [String: Any])
        XCTAssertEqual(update["log"] as? String, "Fixture update")
        XCTAssertEqual(update["updateUrl"] as? String, "https://fixture.example/update")
        XCTAssertTrue(events.contains { ($0["log"] as? String)?.contains("'CALLBACK', true") == true })
        let replies = events.filter { $0["action"] as? String == "response" }.compactMap { $0["data"] as? [String: Any] }
        XCTAssertEqual(replies.count, 8)
        for (key, expectedURL) in [("host-music", "https://media.example/song.mp3"), ("host-apple", "https://media.example/apple.m4a")] {
            let reply = try XCTUnwrap(replies.first { $0["requestKey"] as? String == key })
            XCTAssertEqual(reply["status"] as? Bool, true)
            let result = try XCTUnwrap(reply["result"] as? [String: Any])
            XCTAssertEqual((result["data"] as? [String: Any])?["url"] as? String, expectedURL)
        }
        for (key, message) in [
            ("host-lyric", "action not support"), ("host-quality", "Unsupported source or quality"),
            ("host-site", "Unsupported source or quality"), ("host-error", "API Key失效或鉴权失败"),
            ("host-network", "network unavailable"), ("host-invalid", "failed"),
        ] {
            let reply = try XCTUnwrap(replies.first { $0["requestKey"] as? String == key })
            XCTAssertEqual(reply["status"] as? Bool, false)
            XCTAssertEqual(reply["errorMessage"] as? String, message)
        }
        let requests = events.filter { $0["action"] as? String == "request" }.compactMap { $0["data"] as? [String: Any] }
        XCTAssertEqual(requests.count, 6, "Unsupported operations must not reach the network")
        let options = try XCTUnwrap(requests.first { $0["url"] as? String == "https://fixture.example/apple" }?["options"] as? [String: Any])
        XCTAssertEqual(options["method"] as? String, "POST")
        XCTAssertEqual(number(options["timeout"]), 15000)
        XCTAssertEqual((options["headers"] as? [String: String])?["X-API-Key"], "fixture-only")
        let body = try MusicScriptWire.decode(XCTUnwrap(options["body"] as? String))
        XCTAssertEqual(body["source"] as? String, "am")
        XCTAssertEqual(body["musicId"] as? String, "apple")
        XCTAssertEqual(body["quality"] as? String, "flac")
    }

    func testCeruV1RejectsInvalidExportsAndDoesNotInitializeBeforeScriptCompletes() throws {
        for script in ["ceru-v1-invalid.js", "ceru-v1-throws.js"] {
            let output = try runHarnessOutput(script: script)
            XCTAssertFalse(try XCTUnwrap(output["scriptError"] as? String).isEmpty)
            let events = try XCTUnwrap(output["events"] as? [[String: Any]])
            XCTAssertFalse(events.contains { $0["action"] as? String == "init" })
        }
    }

    // am-script-resolve T1（FR-001/BR-003/AC-001）：LX 形态脚本未声明 am——init 后会话能力表
    // 运行时接纳注入 am/musicUrl/['320k','flac','hires']；宿主表外未声明源 git 不接纳，已声明源交集不变。
    func testLxUndeclaredAmInjectedIntoInitSources() throws {
        let events = try runHarness(script: "lx-undeclared-am.js")
        let initData = try XCTUnwrap(events.first { $0["action"] as? String == "init" }?["data"] as? [String: Any])
        XCTAssertEqual((initData["status"] as? NSNumber)?.boolValue, true)
        let sources = try XCTUnwrap((initData["info"] as? [String: Any])?["sources"] as? [String: Any])
        XCTAssertEqual(Set(sources.keys), ["kw", "am"], "am 运行时接纳注入；未声明源 git 不注入")
        XCTAssertEqual((sources["am"] as? [String: Any])?["type"] as? String, "music")
        XCTAssertEqual((sources["am"] as? [String: Any])?["actions"] as? [String], ["musicUrl"])
        XCTAssertEqual((sources["am"] as? [String: Any])?["qualitys"] as? [String], ["320k", "flac", "hires"])
        XCTAssertEqual((sources["kw"] as? [String: Any])?["actions"] as? [String], ["musicUrl", "lyric"])
        XCTAssertEqual((sources["kw"] as? [String: Any])?["qualitys"] as? [String], ["128k", "320k", "flac"])
    }

    // am-script-resolve T1（AC-002）：Ceru v1 形态未声明 am——经 __lx_load_ceru__ 包装发 inited
    // 走同一 handleInit 后，init 能力表同样获得 am 运行时接纳注入；表外导出源 git 仍不接纳。
    func testCeruV1UndeclaredAmInjectedIntoInitSources() throws {
        let events = try runHarness(script: "ceru-v1-undeclared-am.js")
        let initData = try XCTUnwrap(events.first { $0["action"] as? String == "init" }?["data"] as? [String: Any])
        XCTAssertEqual((initData["status"] as? NSNumber)?.boolValue, true)
        let sources = try XCTUnwrap((initData["info"] as? [String: Any])?["sources"] as? [String: Any])
        XCTAssertEqual(Set(sources.keys), ["kw", "am"], "am 运行时接纳注入；未声明源 git 不注入")
        XCTAssertEqual((sources["am"] as? [String: Any])?["type"] as? String, "music")
        XCTAssertEqual((sources["am"] as? [String: Any])?["actions"] as? [String], ["musicUrl"])
        XCTAssertEqual((sources["am"] as? [String: Any])?["qualitys"] as? [String], ["320k", "flac", "hires"])
        XCTAssertEqual((sources["kw"] as? [String: Any])?["actions"] as? [String], ["musicUrl"])
        XCTAssertEqual((sources["kw"] as? [String: Any])?["qualitys"] as? [String], ["320k", "flac"])
    }

    // am-script-resolve T3（BR-002/AC-006，Q2=C 预期行为）：未声明 am 的 Ceru 形态脚本对 am
    // 取链在包装层预网络拒绝——init 能力表虽有运行时接纳注入的 am（上），包装层 sources 表
    // 只含已声明源，am 探针（含注入档 flac）在调用脚本 musicUrl 与任何网络之前被拒。
    func testCeruV1UndeclaredAmRequestRejectedBeforeNetwork() throws {
        let output = try runHarnessOutput(script: "ceru-v1-undeclared-am.js", scenario: "ceru-v1-undeclared-am-scenario.json")
        let events = try XCTUnwrap(output["events"] as? [[String: Any]])
        let replies = events.filter { $0["action"] as? String == "response" }.compactMap { $0["data"] as? [String: Any] }
        XCTAssertEqual(replies.count, 1)
        let reply = try XCTUnwrap(replies.first { $0["requestKey"] as? String == "host-am" })
        XCTAssertEqual(reply["status"] as? Bool, false)
        XCTAssertEqual(reply["errorMessage"] as? String, "Unsupported source or quality")
        let requests = events.filter { $0["action"] as? String == "request" }.compactMap { $0["data"] as? [String: Any] }
        XCTAssertTrue(requests.isEmpty, "未声明 am 的 Ceru 形态 am 请求不得产生任何网络事件")
    }

    // am-script-resolve T4（FR-006/BR-001/AC-007）守门：preload 运行时文本不含密钥端点/
    // DRM 解密处理痕迹。术语按词边界匹配，避免无关同名（privateKeyStart 等 PEM 常量、
    // utils.crypto 加密原语）误报；decrypt 按子串全量拦截（覆盖 rsa_decrypt 等桥名）。
    // 命中任何一项即 BR-001 违规：停下评审，不得自行放行。
    func testPreloadSourceHasNoKeyEndpointOrDecryptionHandling() throws {
        let source = try String(contentsOf: locateEngineResource("user-api-preload.js"), encoding: .utf8)
        let range = NSRange(source.startIndex..., in: source)
        for term in ["keyEndpoint", "ekey", "skd", "fairplay", "temari", "adamId"] {
            let regex = try NSRegularExpression(pattern: "\\b\(term)\\b", options: [.caseInsensitive])
            XCTAssertNil(regex.firstMatch(in: source, options: [], range: range),
                         "preload 含密钥术语 \(term)（BR-001 违规）")
        }
        XCTAssertFalse(source.lowercased().contains("decrypt"),
                       "preload 含解密处理痕迹（BR-001 违规）")
    }

    /// console.js format 会给字符串包引号：'RESULT {...}' → 取出内层 JSON 对象。
    private func supersetResult(_ events: [[String: Any]]) throws -> [String: Any] {
        for event in events {
            guard var log = event["log"] as? String, log.hasPrefix("'RESULT ") else { continue }
            log = String(log.dropFirst(1))
            if log.hasSuffix("'") { log = String(log.dropLast(1)) }
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(log.dropFirst("RESULT ".count).utf8)) as? [String: Any])
        }
        XCTFail("超集脚本未产出 RESULT 日志")
        return [:]
    }

    // 超集：btoa/atob（WHATWG latin1 语义）+ utils.zlib（桌面版 node zlib 语义，Promise/Uint8Array）。
    func testSupersetBtoaAtobAndZlib() throws {
        let events = try runHarness(script: "superset-extensions.js")
        let result = try supersetResult(events)
        XCTAssertEqual(result["btoaLx"] as? String, "bHg=")
        XCTAssertEqual(result["atobLx"] as? String, "lx")
        XCTAssertEqual(result["btoaCafe"] as? String, "Y2Fm6Q==")
        XCTAssertEqual(result["roundTripCafe"] as? String, "café")
        XCTAssertTrue((result["btoaNonLatin1"] as? String)?.hasPrefix("ERR:") ?? false, "btoa 应拒绝非 Latin1 字符")
        XCTAssertEqual(result["btoaUndefined"] as? String, "dW5kZWZpbmVk") // WHATWG：按字符串化处理
        XCTAssertEqual(result["atobUnpadded"] as? String, "lx") // 宽容解码：无填充可接受
        let vector = try JSONSerialization.jsonObject(with: Data(contentsOf: try fixture("Fixtures/userapi/zlib-vector.json"))) as! [String: String]
        XCTAssertEqual(result["inflateText"] as? String, vector["text"])
        XCTAssertEqual(result["inflateIsView"] as? Bool, true)
        XCTAssertEqual(result["roundTrip"] as? String, vector["text"])
        XCTAssertEqual(result["deflateIsZlib"] as? Bool, true, "deflate 应为带 zlib 头的包裹流（桌面版语义）")
        XCTAssertTrue((result["inflateGarbage"] as? String)?.hasPrefix("ERR:") ?? false, "非法流应 Promise reject")
    }

    // 超集：follow_max 信封透传（0/2 原样携带）；BR-007：未传 follow_max 的信封不引入新键。
    func testSupersetFollowMaxEnvelopePassthrough() throws {
        let events = try runHarness(script: "superset-extensions.js")
        var envelopes = [String: [String: Any]]()
        for event in events where (event["action"] as? String) == "request" {
            if let data = event["data"] as? [String: Any], let url = data["url"] as? String,
               let options = data["options"] as? [String: Any] { envelopes[url] = options }
        }
        XCTAssertEqual(number(envelopes["https://fixture.example/fm0"]?["follow_max"]), 0)
        XCTAssertEqual(number(envelopes["https://fixture.example/fm2"]?["follow_max"]), 2)
        XCTAssertNil(envelopes["https://fixture.example/nofm"]?["follow_max"])
    }

    func testTimerCancellationAndResourceLimits() throws {
        let output = try runHarnessOutput(script: "resource-limits.js")
        let metrics = try XCTUnwrap(output["timerMetrics"] as? [String: Any])
        XCTAssertEqual(number(metrics["scheduled"]), 9098)
        XCTAssertEqual(number(metrics["cancelled"]), 9098)
        XCTAssertEqual(number(metrics["active"]), 0)
        XCTAssertEqual(number(metrics["fired"]), 0)
        XCTAssertEqual(number(metrics["peakActive"]), 4096)
        XCTAssertEqual(number(metrics["maximumDelay"]), 2147483647)
        let result = try supersetResult(XCTUnwrap(output["events"] as? [[String: Any]]))
        XCTAssertEqual(result["limit"] as? Bool, true)
        XCTAssertEqual(number(result["invalid"]), 4)
        XCTAssertEqual(result["empty"] as? Bool, true)
        XCTAssertEqual(result["binary"] as? String, "0,127,128,255,192,1")
        XCTAssertEqual(result["inputLimit"] as? Bool, true)
    }
}
