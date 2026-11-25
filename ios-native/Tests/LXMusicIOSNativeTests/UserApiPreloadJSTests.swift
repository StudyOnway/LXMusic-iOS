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
    private func runHarnessOutput(script: String) throws -> [String: Any] {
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

    // BR-007：官方 2.0.0 规范脚本（init/updateAlert/request + utils.crypto.md5 + utils.buffer）事件快照不变。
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
