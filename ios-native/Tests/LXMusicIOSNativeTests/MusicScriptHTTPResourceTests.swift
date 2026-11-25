import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LXMusicIOSNative

private final class ResourceHTTPProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let headers = url.path == "/declared-large" ? ["Content-Length": "1000000"] : [:]
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // These responses never finish: a bounded receiver must cancel them without waiting for EOF.
        if url.path == "/declared-large" || url.path == "/waiting" { return }
        for byte: UInt8 in [65, 66, 67] {
            client?.urlProtocol(self, didLoad: Data(repeating: byte, count: 1024))
        }
        if url.path != "/stream-large" { client?.urlProtocolDidFinishLoading(self) }
    }
    override func stopLoading() {}
}

@MainActor final class MusicScriptHTTPResourceTests: XCTestCase {
    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResourceHTTPProtocol.self]
        return URLSession(configuration: configuration)
    }

    func testChunksPreserveBytesAndAllowExactLimit() async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        let (data, response) = try await MusicScriptHTTP.fetch(
            URLRequest(url: URL(string: "https://fixture.example/chunks")!), session: session, limit: 3072)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(data, Data(repeating: 65, count: 1024) + Data(repeating: 66, count: 1024) + Data(repeating: 67, count: 1024))
    }

    func testBackgroundResponseEncodingPreservesBinaryEnvelope() async throws {
        let http = HTTPURLResponse(url: URL(string: "https://fixture.example/binary")!, statusCode: 206,
                                   httpVersion: "HTTP/1.1", headerFields: ["X-Test": "value"])!
        let json = try await MusicScriptHTTP.encodedResponse(key: "binary-1", http: http, bytes: Data([0, 127, 255]), binary: true)
        let envelope = try MusicScriptWire.decode(json)
        XCTAssertEqual(envelope["requestKey"] as? String, "binary-1")
        XCTAssertTrue(envelope["error"] is NSNull)
        let response = try XCTUnwrap(envelope["response"] as? [String: Any])
        XCTAssertEqual(response["statusCode"] as? Int, 206)
        XCTAssertEqual((response["headers"] as? [String: String])?["x-test"], "value")
        let body = try XCTUnwrap(response["body"] as? [String: Any])
        XCTAssertEqual(body["type"] as? String, "Buffer")
        XCTAssertEqual(body["data"] as? [Int], [0, 127, 255])
    }

    func testOversizedResponsesFailBeforeEndOfBody() async {
        for path in ["declared-large", "stream-large"] {
            let session = session()
            let done = expectation(description: path)
            let work = Task {
                do {
                    _ = try await MusicScriptHTTP.fetch(URLRequest(url: URL(string: "https://fixture.example/\(path)")!),
                                                        session: session, limit: 2048)
                    XCTFail("Accepted oversized response")
                } catch { XCTAssertEqual(error.localizedDescription, "响应超过大小限制。") }
                done.fulfill()
            }
            await fulfillment(of: [done], timeout: 2)
            work.cancel()
            session.invalidateAndCancel()
            await work.value
        }
    }

    func testCancellationReleasesWaitingRequest() async {
        let session = session()
        defer { session.invalidateAndCancel() }
        let done = expectation(description: "cancelled request completed")
        let work = Task {
            do {
                _ = try await MusicScriptHTTP.fetch(URLRequest(url: URL(string: "https://fixture.example/waiting")!),
                                                    session: session, limit: 2048)
                XCTFail("Cancelled request succeeded")
            } catch {
                XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled)
            }
            done.fulfill()
        }
        await Task.yield()
        work.cancel()
        await fulfillment(of: [done], timeout: 2)
        await work.value
    }

    func testScriptRequestFloodIsRejectedAndStopReleasesCapacity() async throws {
        let http = session()
        defer { http.invalidateAndCancel() }
        let host = ResourceHost()
        let script = MusicScriptSession(id: UUID(), host: host, http: http, timeout: 1_000_000_000)
        for index in 0..<33 {
            host.onScriptAction?(["action": "request", "data": try MusicScriptWire.encode([
                "requestKey": "request-\(index)", "url": "https://fixture.example/waiting"
            ])])
        }
        XCTAssertEqual(host.replies.count, 1)
        XCTAssertEqual(host.replies.first?["requestKey"] as? String, "request-32")
        XCTAssertEqual(host.replies.first?["error"] as? String, "音源并发网络请求过多，请稍后重试。")
        script.stop()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(host.replies.count, 1, "Stopped sessions must not send late responses")
        XCTAssertTrue(host.destroyed)
    }
}

@MainActor private final class ResourceHost: MusicScriptHosting {
    var onScriptAction: (([String: Any]) -> Void)?
    var replies = [[String: Any]]()
    var destroyed = false
    func loadScript(scriptInfo: [String: Any]) {}
    func sendAction(action: String, info: String) {
        if let reply = try? MusicScriptWire.decode(info) { replies.append(reply) }
    }
    func destroy() { destroyed = true }
}
