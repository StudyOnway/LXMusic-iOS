import XCTest
import Foundation
@testable import LXMusicIOSNative

/// T4 冒烟矩阵工具离线单测：解析（脚本头声明）与握手（真实 preload 交集语义）经 node 工具驱动。
/// - fixtures 为合成最小脚本（Fixtures/smokematrix/，无混淆体、无凭据，脚本域固定 fixture.example）；
///   混淆真源的运行时覆盖由本地联网冒烟（tools/smoke-matrix）完成，脚本本体不入库。
/// - node 或引擎资源缺失时 XCTSkip（环境能力探测，不计失败、需如实报告）。
final class SmokeMatrixToolTests: XCTestCase {
    private func fixtureURL(_ relative: String) throws -> URL {
        let url = Bundle.module.bundleURL.appendingPathComponent("Fixtures/smokematrix/\(relative)")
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
        throw XCTSkip("引擎资源不可达（\(name)），跳过冒烟矩阵工具测试")
    }

    /// 工具位于仓库根 tools/smoke-matrix/（与 Tests 源文件相对定位：../../../tools/smoke-matrix，
    /// 即 Tests/LXMusicIOSNativeTests → Tests → ios-native → 仓库根）。
    /// 工具属仓库内交付物，缺失按失败处理（node/引擎资源才是环境跳过项）。
    private func locateTool() throws -> URL {
        let sourceDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let candidate = sourceDirectory.appendingPathComponent("../../../tools/smoke-matrix/smoke-matrix.cjs")
            .standardizedFileURL
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            throw MusicScriptError("冒烟矩阵工具不可达（\(candidate.path)）")
        }
        return candidate
    }

    /// 跑一次工具单源通道（decl=声明 shim 探测 / runtime=真实 preload 握手+探针）并回读结果 JSON。
    private func runPass(fixture: String, pass: String, extra: [String] = []) throws -> [String: Any] {
        guard let node = locateNode() else { throw XCTSkip("node 不可用，跳过冒烟矩阵工具测试") }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("lx-smoke-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: output) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: node)
        process.arguments = [
            try locateTool().path,
            "--one", try fixtureURL(fixture).path,
            "--pass", pass,
            "--out", output.path,
            "--preload", try locateEngineResource("user-api-preload.js").path,
            "--console", try locateEngineResource("console.js").path,
        ] + extra
        let errorPipe = Pipe()
        process.standardError = errorPipe
        process.standardOutput = Pipe()
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw MusicScriptError("工具通道失败：\(message.prefix(2000))")
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: output)) as? [String: Any])
    }

    private func string(_ value: Any?, _ key: String) -> String? { (value as? [String: Any])?[key] as? String }
    private func strings(_ value: Any?, _ key: String) -> [String] { (value as? [String: Any])?[key] as? [String] ?? [] }
    private func object(_ value: Any?, _ key: String) -> [String: Any]? { (value as? [String: Any])?[key] as? [String: Any] }

    // ---- 导入层：头部 @name/@version/@author/@description/@homepage 解析 + 内容指纹 ----
    func testHeaderImportParsing() throws {
        let result = try runPass(fixture: "basic-kw.js", pass: "decl")
        let header = try XCTUnwrap(object(result, "header"))
        XCTAssertEqual(header["name"] as? String, "冒烟基础源")
        XCTAssertEqual(header["version"] as? String, "1.0.0")
        XCTAssertEqual(header["author"] as? String, "lxmusic-ios")
        XCTAssertEqual(header["description"] as? String, "T4 冒烟矩阵基础 fixture：标准声明 + musicUrl 应答")
        XCTAssertEqual(header["homepage"] as? String, "https://fixture.example/smoke")
        let md5 = try XCTUnwrap(result["md5"] as? String)
        XCTAssertEqual(md5.count, 32)
        XCTAssertTrue(md5.allSatisfy { $0.isHexDigit }, "md5 应为 hex 指纹")
        XCTAssertGreaterThan((result["bytes"] as? Int) ?? 0, 0)
    }

    // ---- 声明层：shim 探测记录脚本原始声明（未经交集过滤） ----
    func testDeclarationCaptureRawSources() throws {
        let result = try runPass(fixture: "basic-kw.js", pass: "decl")
        let declaration = try XCTUnwrap(object(result, "declaration"))
        XCTAssertEqual(declaration["status"] as? String, "declared")
        let sources = try XCTUnwrap(object(declaration, "sources"))
        let kw = try XCTUnwrap(object(sources, "kw"))
        XCTAssertEqual(kw["name"] as? String, "酷我(冒烟)")
        XCTAssertEqual(strings(kw, "qualitys"), ["128k", "320k"])
        XCTAssertEqual(strings(kw, "actions"), ["musicUrl", "lyric"])
        XCTAssertEqual(declaration["requestHandlerRegistered"] as? Bool, true)
        XCTAssertEqual(strings(declaration, "nonstandardEvents"), [])
    }

    // ---- 握手层 vs 声明层：hires 已支持，未知 future 档仍按交集过滤（两层分离） ----
    func testAcceptedMatrixIntersectionDiffersFromDeclaration() throws {
        let decl = try runPass(fixture: "declare-extra-quality.js", pass: "decl")
        let declaration = try XCTUnwrap(object(decl, "declaration"))
        let declaredKw = try XCTUnwrap(object(try XCTUnwrap(object(declaration, "sources")), "kw"))
        XCTAssertEqual(declaredKw["qualitys"] as? [String], ["128k", "hires", "320k", "future"], "声明层应原样保留全部档位")
        let runtime = try runPass(fixture: "declare-extra-quality.js", pass: "runtime")
        let handshake = try XCTUnwrap(object(runtime, "handshake"))
        XCTAssertEqual(handshake["status"] as? String, "inited")
        XCTAssertEqual(handshake["initStatus"] as? Bool, true)
        let acceptedSources = try XCTUnwrap(object(handshake, "acceptedSources"))
        let acceptedKw = try XCTUnwrap(object(acceptedSources, "kw"))
        XCTAssertEqual(acceptedKw["qualitys"] as? [String], ["128k", "320k", "hires"], "接受层按支持表交集过滤（顺序随支持表），未知 future 档被滤除")
    }

    // ---- 握手层：坏声明（缺 actions）→ init status=false + errorMessage 如实记录 ----
    func testBadInitRecordsFailure() throws {
        let runtime = try runPass(fixture: "bad-init.js", pass: "runtime")
        let handshake = try XCTUnwrap(object(runtime, "handshake"))
        XCTAssertEqual(handshake["status"] as? String, "error")
        XCTAssertEqual(handshake["initStatus"] as? Bool, false)
        XCTAssertFalse((string(handshake, "errorMessage") ?? "").isEmpty, "应记录 preload handleInit 捕获的errorMessage")
        XCTAssertNil(object(handshake, "acceptedSources"), "失败握手不应产出接受矩阵")
    }

    // ---- 握手层：从不发送 inited → not-inited 结论形态 ----
    func testMissingInitRecorded() throws {
        let runtime = try runPass(fixture: "no-init.js", pass: "runtime")
        let handshake = try XCTUnwrap(object(runtime, "handshake"))
        XCTAssertEqual(handshake["status"] as? String, "not-inited")
        XCTAssertTrue(handshake["initStatus"] is NSNull, "not-inited 时 initStatus 应为 JSON null")
    }

    // ---- 取链探测：离线默认跳过 ----
    func testOfflineProbeSkippedByDefault() throws {
        let runtime = try runPass(fixture: "basic-kw.js", pass: "runtime")
        let probe = try XCTUnwrap(object(runtime, "probe"))
        XCTAssertEqual(probe["status"] as? String, "skipped")
        XCTAssertEqual(probe["reason"] as? String, "offline")
    }

    // ---- 取链探测：离线强探针（--probe-force）记录失败形态（桥按离线设备语义回错） ----
    func testForcedOfflineProbeRecordsFailureShape() throws {
        let runtime = try runPass(fixture: "offline-probe.js", pass: "runtime", extra: ["--probe-force"])
        let probe = try XCTUnwrap(object(runtime, "probe"))
        XCTAssertEqual(probe["status"] as? String, "failed")
        XCTAssertEqual(probe["site"] as? String, "kw")
        XCTAssertEqual(probe["quality"] as? String, "128k")
        let requests = try XCTUnwrap(probe["httpRequests"] as? [[String: Any]])
        XCTAssertEqual(requests.first?["host"] as? String, "fixture.example")
        XCTAssertTrue((requests.first?["error"] as? String ?? "").contains("offline"), "HTTP 桥离线错误应进入记录")
        XCTAssertFalse((string(probe, "errorMessage") ?? "").isEmpty, "探针失败原因应进入记录")
        XCTAssertNil(object(probe, "url"), "失败探针不应产出 URL 形态")
    }

    // ---- 握手层：updateAlert 顺带发送应被捕获（幂等首转语义的真实 preload 路径） ----
    func testUpdateAlertCapturedDuringHandshake() throws {
        let runtime = try runPass(fixture: "update-alert.js", pass: "runtime")
        let handshake = try XCTUnwrap(object(runtime, "handshake"))
        XCTAssertEqual(handshake["status"] as? String, "inited")
        let alert = try XCTUnwrap(object(handshake, "updateAlert"))
        XCTAssertEqual(alert["shown"] as? Bool, true)
        XCTAssertTrue((string(alert, "logHead") ?? "").contains("[smoke]"))
        XCTAssertEqual(alert["updateUrl"] as? String, "https://fixture.example/update")
    }

    // ---- 扩展事件：showConfigView（素音形态）声明层记录非标准事件，运行时握手不受影响但记警告 ----
    func testNonstandardEventRecorded() throws {
        let decl = try runPass(fixture: "extend-event.js", pass: "decl")
        let declaration = try XCTUnwrap(object(decl, "declaration"))
        XCTAssertEqual(strings(declaration, "nonstandardEvents"), ["showConfigView"], "声明层应记录非标准事件引用")
        XCTAssertEqual(strings(declaration, "unsupportedEventCalls"), ["showConfigView"], "lx.on 收到非标准事件应记录")
        let runtime = try runPass(fixture: "extend-event.js", pass: "runtime")
        let handshake = try XCTUnwrap(object(runtime, "handshake"))
        XCTAssertEqual(handshake["status"] as? String, "inited", "非标准事件不应阻断握手")
        XCTAssertTrue(strings(handshake, "warnings").contains { $0.contains("not supported") },
                      "运行时 on(未支持事件) 的拒绝应进入 warnings")
    }
}
