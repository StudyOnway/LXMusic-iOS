import XCTest
import Foundation
@testable import LXMusicIOSNative

@MainActor private final class UpdateAlertProbeHost: MusicScriptHosting {
    typealias Object = MusicScriptWire.Object
    var onScriptAction: ((Object) -> Void)?
    func loadScript(scriptInfo: Object) {
        let source: Object = ["actions": ["musicUrl", "lyric"], "qualitys": ["320k"], "type": "music"]
        let data: Object = ["status": true, "info": ["sources": ["kg": source] as Object] as Object]
        onScriptAction?(["action": "init", "data": try! MusicScriptWire.encode(data)] as Object)
    }
    func sendAction(action: String, info: String) {}
    func destroy() {}
    func emit(_ action: String, _ data: Object) {
        onScriptAction?(["action": action, "data": try! MusicScriptWire.encode(data)] as Object)
    }
}

/// T1 / BR-008：updateAlert 宿主链路——会话侧幂等转发与 updateUrl 校验、store 侧门控队列、偏好持久化（默认开）。
@MainActor final class MusicScriptUpdateAlertTests: XCTestCase {
    typealias Object = MusicScriptWire.Object

    private func location() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("store.json")
    }

    private func script(_ name: String) throws -> MusicScript {
        try MusicScript.preview(Data("/* @name \(name) */\nlx.on()".utf8), origin: "test.js")
    }

    private func alertEvent(log: String, updateUrl: String? = "https://fixture.example/update", name: String = "基线音源") -> Object {
        var data: Object = ["log": log, "name": name]
        if let updateUrl { data["updateUrl"] = updateUrl }
        return ["action": "showUpdateAlert", "data": try! MusicScriptWire.encode(data)] as Object
    }

    // 会话侧幂等：同一会话重复 showUpdateAlert 仅首次转发（preload once 之外的第二道闸，BR-008）。
    func testSessionDeliversFirstAlertOnly() throws {
        let host = UpdateAlertProbeHost()
        let session = MusicScriptSession(id: UUID(), host: host, http: MusicScriptHTTP.makeSession(), timeout: 5_000_000_000)
        var alerts = [MusicScriptUpdateAlert]()
        session.onUpdateAlert = { alerts.append($0) }
        let passthrough = host.onScriptAction
        host.onScriptAction = { event in passthrough?(event) }
        host.onScriptAction?(alertEvent(log: "第一"))
        host.onScriptAction?(alertEvent(log: "第二"))
        XCTAssertEqual(alerts.count, 1)
        let alert = try XCTUnwrap(alerts.first)
        XCTAssertEqual(alert.log, "第一")
        XCTAssertEqual(alert.scriptName, "基线音源")
        XCTAssertEqual(alert.scriptID, session.id)
    }

    // updateUrl 与 MusicScript.webURL 同类校验：仅 http/https、拒绝 userinfo；缺失/非法时 updateURL 为 nil，log 仍呈现。
    // 幂等按会话收口，每个用例独立会话。
    func testSessionValidatesUpdateURLLikeWebURL() throws {
        for (log, updateUrl, expectedURL) in [
            ("无链接", nil as String?, nil as URL?),
            ("ftp", "ftp://fixture.example/x", nil),
            ("带凭证", "https://user:pass@fixture.example/x", nil),
            ("合法", "https://fixture.example/update", URL(string: "https://fixture.example/update")),
        ] {
            let host = UpdateAlertProbeHost()
            let session = MusicScriptSession(id: UUID(), host: host, http: MusicScriptHTTP.makeSession(), timeout: 5_000_000_000)
            var alerts = [MusicScriptUpdateAlert]()
            session.onUpdateAlert = { alerts.append($0) }
            let passthrough = host.onScriptAction
            host.onScriptAction = { event in passthrough?(event) }
            host.onScriptAction?(alertEvent(log: log, updateUrl: updateUrl))
            let alert = try XCTUnwrap(alerts.first, log)
            XCTAssertEqual(alert.updateURL?.absoluteString, expectedURL?.absoluteString, log)
            XCTAssertEqual(alert.log, log)
        }
    }

    // store 层：门控关闭不入队；开启按事件顺序入队；dismissUpdateAlert 逐个弹出。
    func testStoreGatesQueuesAndDismissesAlerts() async throws {
        var enabled = false
        var hosts = [UpdateAlertProbeHost]()
        let store = MusicScriptStore(file: try location(), makeHost: {
            let host = UpdateAlertProbeHost(); hosts.append(host); return host
        }, updateAlertEnabled: { enabled })
        try await store.enable(script("S1"))
        try await store.enable(script("S2"))
        XCTAssertTrue(store.pendingUpdateAlerts.isEmpty)
        enabled = true
        hosts[1].emit("showUpdateAlert", ["log": "S2 的更新", "name": "S2"])
        hosts[0].emit("showUpdateAlert", ["log": "S1 的更新", "name": "S1"])
        XCTAssertEqual(store.pendingUpdateAlerts.map(\.log), ["S2 的更新", "S1 的更新"])
        store.dismissUpdateAlert()
        XCTAssertEqual(store.pendingUpdateAlerts.map(\.log), ["S1 的更新"])
        store.dismissUpdateAlert()
        XCTAssertTrue(store.pendingUpdateAlerts.isEmpty)
        store.dismissUpdateAlert() // 空队列 no-op
        XCTAssertTrue(store.pendingUpdateAlerts.isEmpty)
    }

    // 偏好「允许音源提示更新」：默认开、写盘持久化、静态读取（供 store 无实例门控）一致。
    func testAllowSourceUpdateAlertDefaultsOnAndPersists() throws {
        let name = "MusicScriptUpdateAlertTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertTrue(MusicPreferences.updateAlertEnabled(in: defaults))
        let preferences = MusicPreferences(defaults: defaults)
        XCTAssertTrue(preferences.allowSourceUpdateAlert)
        preferences.allowSourceUpdateAlert = false
        XCTAssertFalse(defaults.bool(forKey: "music.allowSourceUpdateAlert"))
        XCTAssertFalse(MusicPreferences.updateAlertEnabled(in: defaults))
        XCTAssertFalse(MusicPreferences(defaults: defaults).allowSourceUpdateAlert)
        preferences.allowSourceUpdateAlert = true
        XCTAssertTrue(MusicPreferences(defaults: defaults).allowSourceUpdateAlert)
    }
}
