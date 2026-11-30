import XCTest
@testable import LXMusicIOSNative

@MainActor private final class StartupHost: MusicScriptHosting {
    var onScriptAction: (([String: Any]) -> Void)?
    var onLoad: (() -> Void)?
    var holdStartup = false
    var destroyed = false
    func loadScript(scriptInfo: [String: Any]) {
        onLoad?()
        if !holdStartup { completeStartup() }
    }
    func completeStartup() {
        event("init", ["status": true, "info": ["sources": ["kg": ["actions": ["lyric"], "qualitys": []]]]])
    }
    func sendAction(action: String, info: String) {
        guard action == "request", let request = try? MusicScriptWire.decode(info) else { return }
        event("response", ["requestKey": request["requestKey"]!, "status": true,
                            "result": ["source": "kg", "action": "lyric", "data": ["lyric": "[00:01]text"]]])
    }
    private func event(_ action: String, _ data: [String: Any]) {
        onScriptAction?(["action": action, "data": try! MusicScriptWire.encode(data)])
    }
    func destroy() { destroyed = true }
}

@MainActor final class MusicScriptStartupTests: XCTestCase {
    private let item = CatalogItem(site: .kg, kind: .song, key: "test", title: "Test")

    private func savedStoreFile() async throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("scripts.json")
        let store = MusicScriptStore(file: file) { StartupHost() }
        try await store.enable(MusicScript.preview(Data("/* @name Test */\nlx.on()".utf8), origin: "test"))
        return file
    }

    func testConcurrentColdRequestsShareStartupAndBothComplete() async throws {
        let file = try await savedStoreFile()
        var hosts = [StartupHost]()
        let store = MusicScriptStore(file: file) {
            let host = StartupHost()
            host.holdStartup = true
            hosts.append(host)
            return host
        }
        let first = Task { try await store.lyric(for: item) }
        let second = Task { try await store.lyric(for: item) }
        // Both callers enter the main actor while the handshake remains suspended.
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(hosts.count, 1)
        for host in hosts { host.completeStartup() }
        let one = try await first.value, two = try await second.value
        XCTAssertEqual(one, "[00:01]text")
        XCTAssertEqual(two, one)
        try store.disable()
        XCTAssertTrue(hosts.allSatisfy(\.destroyed))
    }

    func testDisableDuringStartupDoesNotResurrectEngine() async throws {
        let file = try await savedStoreFile()
        let host = StartupHost()
        host.holdStartup = true
        let loaded = expectation(description: "startup entered")
        host.onLoad = { loaded.fulfill() }
        let store = MusicScriptStore(file: file) { host }
        let work = Task { try await store.lyric(for: item) }
        await fulfillment(of: [loaded], timeout: 2)
        try store.disable()
        host.completeStartup()
        do { _ = try await work.value; XCTFail("Disabled engine returned a result") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(host.destroyed)
        XCTAssertTrue(store.enabledIDs.isEmpty)
    }

    func testCancellingOneCallerKeepsSharedStartupAlive() async throws {
        let file = try await savedStoreFile()
        let host = StartupHost()
        host.holdStartup = true
        let store = MusicScriptStore(file: file) { host }
        let first = Task { try await store.lyric(for: item) }
        let second = Task { try await store.lyric(for: item) }
        for _ in 0..<20 { await Task.yield() }
        first.cancel()
        host.completeStartup()
        do { _ = try await first.value; XCTFail("Cancelled caller returned a result") }
        catch { XCTAssertTrue(error is CancellationError) }
        let result = try await second.value
        XCTAssertEqual(result, "[00:01]text")
        XCTAssertFalse(host.destroyed)
        try store.disable()
    }

    func testHangingColdStartupExpiresAndNextRequestUsesFreshHost() async throws {
        let file = try await savedStoreFile()
        var hosts = [StartupHost]()
        let store = MusicScriptStore(file: file, timeout: 50_000_000) {
            let host = StartupHost()
            host.holdStartup = hosts.isEmpty
            hosts.append(host)
            return host
        }
        do {
            _ = try await store.lyric(for: item)
            XCTFail("Hanging startup should expire")
        } catch {
            XCTAssertEqual(error.localizedDescription, MusicSourceResolveDeadline.timeoutMessage)
        }
        XCTAssertEqual(hosts.count, 1)
        XCTAssertTrue(hosts[0].destroyed)
        let lyric = try await store.lyric(for: item)
        XCTAssertEqual(lyric, "[00:01]text")
        XCTAssertEqual(hosts.count, 2)
        XCTAssertFalse(hosts[1].destroyed)
        try store.disable()
    }
}
