import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LXMusicIOSNative

/// T1 follow_max（生态事实标准）：0=不跟随（30x 原样返回）、N=最多 N 次重定向、缺省=系统默认行为。
/// 用真实本地 HTTP 服务器驱动重定向链：Linux URLSession 对 URLProtocol 层提供的 302 不做任何
/// 重定向处理（实测 delegate 不回调、也不自动跟随），只有真实传输层才走完整重定向决策路径。
private final class RedirectTestServer {
    private let process = Process()
    let port: Int

    init() throws {
        let locate = Process()
        locate.executableURL = URL(fileURLWithPath: "/bin/sh")
        locate.arguments = ["-c", "command -v python3"]
        let located = Pipe()
        locate.standardOutput = located
        locate.standardError = Pipe()
        try locate.run()
        let pythonPath = String(decoding: located.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        locate.waitUntilExit()
        guard locate.terminationStatus == 0, !pythonPath.isEmpty, FileManager.default.isExecutableFile(atPath: pythonPath) else {
            throw MusicScriptError("python3 不可用")
        }
        let output = Pipe(), error = Pipe()
        process.executableURL = URL(fileURLWithPath: pythonPath)
        process.arguments = ["-u", "-c", Self.pythonSource]
        process.standardOutput = output
        process.standardError = error
        try process.run()
        var line = Data()
        while !String(decoding: line, as: UTF8.self).contains("\n") {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            line.append(chunk)
        }
        guard process.isRunning, let port = Int(String(decoding: line, as: UTF8.self)
            .split(separator: "\n").first.map({ $0.replacingOccurrences(of: "PORT ", with: "") }) ?? "") else {
            let message = String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.terminate()
            throw MusicScriptError("重定向测试服务器启动失败：\(message.prefix(500))")
        }
        self.port = port
    }

    func url(_ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    func stop() {
        process.terminate()
        process.waitUntilExit()
    }

    /// 路由：/zero/r1 一跳；/one/r1→r2 两跳；/two|chain/r1→r2→r3 三跳；叶子 200 回显 FINAL:路径。
    static let pythonSource = #"""
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        routes = {"/zero/r1": "/zero/r2",
                  "/one/r1": "/one/r2", "/one/r2": "/one/r3",
                  "/two/r1": "/two/r2", "/two/r2": "/two/r3",
                  "/chain/r1": "/chain/r2", "/chain/r2": "/chain/r3"}
        target = routes.get(self.path)
        if target:
            self.send_response(302)
            self.send_header("Location", target)
            self.end_headers()
        else:
            body = ("FINAL:" + self.path).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
    def log_message(self, *args):
        pass
server = http.server.HTTPServer(("127.0.0.1", 0), H)
print("PORT", server.server_address[1], flush=True)
server.serve_forever()
"""#
}

@MainActor private final class FollowMaxProbeHost: MusicScriptHosting {
    typealias Object = MusicScriptWire.Object
    var onScriptAction: ((Object) -> Void)?
    /// session→host 的 httpReply 信封（sendAction("response") 路径）。
    var replies = [Object]()
    func loadScript(scriptInfo: Object) {}
    func sendAction(action: String, info: String) {
        if let object = try? MusicScriptWire.decode(info) { replies.append(object) }
    }
    func destroy() {}
}

@MainActor final class MusicScriptFollowMaxTests: XCTestCase {
    typealias Object = MusicScriptWire.Object

    private func server() throws -> RedirectTestServer {
        do { return try RedirectTestServer() }
        catch { throw XCTSkip("本地重定向测试服务器不可用（\(error.localizedDescription)），跳过") }
    }

    private func fetch(_ url: URL, followMax: Int?) async throws -> (Data, HTTPURLResponse) {
        try await MusicScriptHTTP.fetch(URLRequest(url: url), session: MusicScriptHTTP.makeSession(), limit: 4096, followMax: followMax)
    }

    func testReceivedByteProgressFlowsFromHTTPIntoStreamChannel() async throws {
        let server = try server()
        defer { server.stop() }
        let file = StreamingMediaChannel.controlledCacheRoot().appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("progress.m4a")
        let (data, _) = try await MusicScriptHTTP.$receivedBytes.withValue({ count in
            StreamingMediaChannel.recordReceivedBytes(count, file: file)
        }) {
            try await fetch(server.url("/progress"), followMax: nil)
        }
        XCTAssertGreaterThan(data.count, 0)
        XCTAssertEqual(StreamingMediaChannel.receivedByteCount(for: file), Int64(data.count))
        XCTAssertEqual(StreamingMediaChannel.receivedByteCount(for: file.appendingPathExtension("other")), 0)
    }

    // follow_max=0：30x 响应原样返回给脚本（statusCode/Location 头保留），不发起跟随。
    func testFollowMaxZeroReturnsRedirectAsIs() async throws {
        let server = try server()
        defer { server.stop() }
        let (_, response) = try await fetch(server.url("/zero/r1"), followMax: 0)
        XCTAssertEqual(response.statusCode, 302)
        XCTAssertEqual(response.value(forHTTPHeaderField: "Location"), "/zero/r2")
    }

    // follow_max=N：最多跟随 N 次；N=2 覆盖整条三跳链，拿到 200 终响应。
    func testFollowMaxNCapsRedirectHops() async throws {
        let server = try server()
        defer { server.stop() }
        let (data, response) = try await fetch(server.url("/two/r1"), followMax: 2)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "FINAL:/two/r3")
    }

    // follow_max=1：跟随 1 次后在第二个 30x 处停止并原样返回（计数上限生效）。
    func testFollowMaxOneStopsAfterFirstHop() async throws {
        let server = try server()
        defer { server.stop() }
        let (_, response) = try await fetch(server.url("/one/r1"), followMax: 1)
        XCTAssertEqual(response.statusCode, 302)
        XCTAssertEqual(response.value(forHTTPHeaderField: "Location"), "/one/r3")
    }

    // BR-007：缺省 follow_max 与既有 fetch（无重定向控制）行为一致（系统默认自动跟随整条链）。
    func testAbsentFollowMaxMatchesLegacyFetchBehavior() async throws {
        let server = try server()
        defer { server.stop() }
        let (data, response) = try await fetch(server.url("/chain/r1"), followMax: nil)
        let (legacyData, legacyResponse) = try await MusicScriptHTTP.fetch(URLRequest(url: server.url("/chain/r1")), session: MusicScriptHTTP.makeSession(), limit: 4096)
        XCTAssertEqual(response.statusCode, legacyResponse.statusCode)
        XCTAssertEqual(data, legacyData)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "FINAL:/chain/r3")
    }

    // 脚本 request 信封 options.follow_max 一路透传到重定向控制（receive → fetch）。
    func testScriptRequestEnvelopeCarriesFollowMaxToRedirectControl() async throws {
        let server = try server()
        defer { server.stop() }
        let host = FollowMaxProbeHost()
        let session = MusicScriptSession(id: UUID(), host: host, http: MusicScriptHTTP.makeSession(), timeout: 10_000_000_000)
        let envelope = try MusicScriptWire.encode(["requestKey": "fm-host-1", "url": server.url("/zero/r1").absoluteString,
                                                   "options": ["follow_max": 0.0] as Object] as Object)
        host.onScriptAction?(["action": "request", "data": envelope] as Object)
        for _ in 0..<200 {
            if host.replies.contains(where: { ($0["requestKey"] as? String) == "fm-host-1" }) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let reply = try XCTUnwrap(host.replies.first { ($0["requestKey"] as? String) == "fm-host-1" })
        let response = try XCTUnwrap(reply["response"] as? Object)
        XCTAssertEqual(response["statusCode"] as? Int, 302) // follow_max=0 → 30x 原样回包
        let headers = try XCTUnwrap(response["headers"] as? Object)
        XCTAssertEqual(headers["location"] as? String, "/zero/r2")
    }
}
