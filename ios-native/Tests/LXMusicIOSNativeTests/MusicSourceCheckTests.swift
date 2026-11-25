import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LXMusicIOSNative

@MainActor private final class CheckHost: MusicScriptHosting {
    typealias Object = MusicScriptWire.Object
    var onScriptAction: ((Object) -> Void)?
    var name = ""
    var stopped = false
    var requests = 0
    var pending: Object?

    func event(_ action: String, _ body: Object) {
        onScriptAction?(["action": action, "data": try! MusicScriptWire.encode(body)])
    }
    func loadScript(scriptInfo: Object) {
        name = scriptInfo["name"] as! String
        let capability: Object = ["actions": ["musicUrl"], "qualitys": ["128k"]]
        event("init", ["status": true, "info": ["sources": ["kw": capability, "tx": capability]]])
    }
    func sendAction(action: String, info: String) {
        let envelope = try! MusicScriptWire.decode(info)
        if action == "response", let pending {
            event("response", ["requestKey": pending["requestKey"]!, "status": false, "errorMessage": "解析失败"])
            return
        }
        guard action == "request" else { return }
        requests += 1
        let data = envelope["data"] as! Object
        let site = data["source"] as! String
        if name == "limited" {
            pending = envelope
            event("request", ["requestKey": UUID().uuidString, "url": "https://check.example/limited", "options": [:]])
        } else if name == "bad" || (name == "partial" && site == "tx") {
            event("response", ["requestKey": envelope["requestKey"]!, "status": false, "errorMessage": "没有可用音频"])
        } else {
            event("response", ["requestKey": envelope["requestKey"]!, "status": true,
                               "result": ["source": site, "action": "musicUrl", "data": ["url": "https://audio.example/song.mp3"]]])
        }
    }
    func destroy() { stopped = true }
}

private final class CheckURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var starts: [TimeInterval] = []
    static func reset() { lock.lock(); defer { lock.unlock() }; starts = [] }
    static var times: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return starts }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.starts.append(ProcessInfo.processInfo.systemUptime); Self.lock.unlock()
        let limited = request.url!.lastPathComponent == "limited"
        let body = request.url!.lastPathComponent == "html" ? Data("<html>not audio</html>".utf8) : Data("ID3".utf8) + Data(repeating: 0, count: 8192)
        let response = HTTPURLResponse(url: request.url!, statusCode: limited ? 429 : 200, httpVersion: nil,
                                      headerFields: ["Retry-After": "31", "Content-Length": String(body.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor final class MusicSourceCheckTests: XCTestCase {
    private func location() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("scripts.json")
    }
    private func script(_ name: String) throws -> MusicScript {
        try MusicScript.preview(Data("/* @name \(name) */\nlx.on()".utf8), origin: "test.js")
    }
    private func sample(_ site: MusicSite) -> CatalogItem {
        CatalogItem(site: site, kind: .song, key: "first", title: "First result")
    }
    private func http() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CheckURLProtocol.self]
        return URLSession(configuration: config)
    }

    func testDefaultSelectionPersistsAndDisabledSelectionDoesNotChangePool() async throws {
        let file = try location()
        let store = MusicScriptStore(file: file) { CheckHost() }
        let a = try script("good"), b = try script("partial"), c = try script("disabled")
        try await store.enable(a); try await store.enable(b); try store.importDisabled(c)
        try store.setDefault(b.id)
        XCTAssertEqual(store.enabledIDs, [b.id, a.id])
        XCTAssertEqual(MusicScriptStore(file: file).enabledIDs, [b.id, a.id])
        XCTAssertThrowsError(try store.setDefault(c.id))
        XCTAssertEqual(store.enabledIDs, [b.id, a.id])
        try await store.enable(c, makeDefault: true)
        XCTAssertEqual(MusicScriptStore(file: file).enabledIDs, [c.id, b.id, a.id])
    }

    func testChecksFirstSampleOncePerSiteWithoutRotationOrEnablingDisabledSources() async throws {
        let store = MusicScriptStore(file: try location()) { CheckHost() }
        let good = try script("good"), bad = try script("bad"), partial = try script("partial"), disabled = try script("disabled")
        for item in [good, bad, partial] { try await store.enable(item) }
        try store.importDisabled(disabled)
        var searches: [MusicSite: Int] = [:]
        let check = MusicSourceCheck()
        await check.run(store: store, keyword: "song", includeDisabled: true, search: { site, _ in
            searches[site, default: 0] += 1
            return self.sample(site)
        }, probe: { _ in })
        XCTAssertEqual(searches, [.kw: 1, .tx: 1])
        XCTAssertEqual(store.enabledIDs, [good.id, partial.id])
        XCTAssertEqual(check.results.count, 4)
        XCTAssertTrue(check.results.first { $0.id == bad.id }!.disabled)
        XCTAssertEqual(check.results.first { $0.id == partial.id }!.sites.map(\.verdict), [.passed, .failed])
        XCTAssertFalse(check.results.first { $0.id == disabled.id }!.disabled)
    }

    func testDefaultScopeAndNoSamplesDoNotDisableOrRunDisabledSources() async throws {
        let store = MusicScriptStore(file: try location()) { CheckHost() }
        let bad = try script("bad"), disabled = try script("disabled")
        try await store.enable(bad); try store.importDisabled(disabled)
        let check = MusicSourceCheck()
        await check.run(store: store, keyword: "missing", includeDisabled: false, search: { _, _ in nil }, probe: { _ in XCTFail() })
        XCTAssertEqual(store.enabledIDs, [bad.id])
        XCTAssertEqual(check.results.map(\.id), [bad.id])
        XCTAssertTrue(check.results[0].sites.allSatisfy { $0.verdict == .uncertain })
    }

    func testOfflineProbeDoesNotDisableAndCheckDoesNotChangePlaybackMarker() async throws {
        let store = MusicScriptStore(file: try location()) { CheckHost() }
        let playing = try script("good"), other = try script("partial")
        try await store.enable(playing); try await store.enable(other)
        _ = try await store.musicURLInfo(for: sample(.kw))
        var removed: UUID?
        store.onActiveSourceRemoved = { script, _ in removed = script.id }
        let check = MusicSourceCheck()
        await check.run(store: store, keyword: "song", includeDisabled: false, search: { site, _ in self.sample(site) },
                        probe: { _ in throw URLError(.notConnectedToInternet) })
        XCTAssertEqual(store.enabledIDs, [playing.id, other.id])
        try store.disable(playing.id)
        XCTAssertEqual(removed, playing.id)
    }

    func testCancelAfterFailureDoesNotApplyPartialDisable() async throws {
        let store = MusicScriptStore(file: try location()) { CheckHost() }
        let bad = try script("bad")
        try await store.enable(bad)
        let check = MusicSourceCheck()
        let work = Task {
            await check.run(store: store, keyword: "song", includeDisabled: false, search: { site, _ in
                if site == .tx { try await Task.sleep(nanoseconds: 10_000_000_000) }
                return self.sample(site)
            }, probe: { _ in })
        }
        while check.results.first?.sites.count != 1 { await Task.yield() }
        work.cancel()
        await work.value
        XCTAssertEqual(store.enabledIDs, [bad.id])
        XCTAssertFalse(check.running)
        XCTAssertTrue(check.progress.contains("取消"))
    }

    func testRateLimitedScriptHTTPIsUncertainEvenIfScriptRewritesError() async throws {
        CheckURLProtocol.reset()
        let store = MusicScriptStore(file: try location()) { CheckHost() }
        let limited = try script("limited")
        try await store.enable(limited)
        let check = MusicSourceCheck()
        await check.run(store: store, keyword: "song", includeDisabled: false,
                        network: MusicSourceCheckNetwork(session: http(), interval: 0),
                        search: { site, _ in self.sample(site) }, probe: { _ in XCTFail() })
        XCTAssertEqual(store.enabledIDs, [limited.id])
        XCTAssertTrue(check.results[0].sites.allSatisfy { $0.verdict == .uncertain })
        XCTAssertEqual(CheckURLProtocol.times.count, 1, "Long Retry-After prevents subsequent test requests")
    }

    func testAudioProbeAcceptsServerIgnoringRangeAndRejectsHTML() async throws {
        let network = MusicSourceCheckNetwork(session: http(), interval: 0)
        try await network.probe(URL(string: "https://check.example/audio")!)
        do {
            try await network.probe(URL(string: "https://check.example/html")!)
            XCTFail("HTML cannot pass the audio probe")
        } catch { XCTAssertFalse(MusicSourceCheck.isUncertain(error)) }
        let (data, _) = try await MusicScriptHTTP.fetch(URLRequest(url: URL(string: "https://check.example/audio")!),
                                                       session: http(), limit: 16, prefixOnly: true)
        XCTAssertEqual(data.count, 16)
    }

    func testConcurrentNetworkStartsAreSpacedAndWaitCanBeCancelled() async throws {
        CheckURLProtocol.reset()
        let network = MusicSourceCheckNetwork(session: http(), interval: 0.04)
        let request = URLRequest(url: URL(string: "https://check.example/audio")!)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<3 {
                group.addTask { _ = try await network.fetch(request, limit: 16, prefixOnly: true) }
            }
            try await group.waitForAll()
        }
        let times = CheckURLProtocol.times
        XCTAssertEqual(times.count, 3)
        XCTAssertGreaterThanOrEqual(times[1] - times[0], 0.03)
        XCTAssertGreaterThanOrEqual(times[2] - times[1], 0.03)
        let waiting = Task { try await network.waitForRequest() }
        waiting.cancel()
        do { try await waiting.value; XCTFail("Cancelled waiter must not start a request") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(MusicSourceCheckNetwork.retryDelay("24"), 24)
        XCTAssertEqual(MusicSourceCheckNetwork.retryDelay(nil), 2)
        let date = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(MusicSourceCheckNetwork.retryDelay("Thu, 01 Jan 1970 00:00:10 GMT", now: date), 10)
    }
}
