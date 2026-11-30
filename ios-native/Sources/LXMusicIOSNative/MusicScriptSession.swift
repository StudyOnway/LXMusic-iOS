import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 脚本 updateAlert（BR-008）宿主呈现载荷：updateUrl 经 MusicScript.webURL 同类校验后携带（非法为 nil）。
struct MusicScriptUpdateAlert: Identifiable {
    let id = UUID()
    let scriptID: UUID
    let scriptName: String
    let log: String
    let updateURL: URL?
}

@MainActor protocol MusicScriptHosting: AnyObject {
    var onScriptAction: (([String: Any]) -> Void)? { get set }
    func loadScript(scriptInfo: [String: Any])
    func sendAction(action: String, info: String)
    func destroy()
}

#if canImport(CommonCrypto) && canImport(JavaScriptCore)
extension UserApiEngineHost: MusicScriptHosting {}
#endif

@MainActor final class MusicScriptSession {
    typealias Object = MusicScriptWire.Object
    private let host: MusicScriptHosting
    private let http: URLSession
    private let timeout: UInt64
    let id: UUID
    private var startup: Task<Void, Error>?
    private var stopped = false
    private var sources = [String: Object]()
    private var pending = [String: CheckedContinuation<String, Error>]()
    private var requests = [String: Task<Void, Never>]()
    private static let maximumConcurrentRequests = 32
    /// updateAlert 转出钩子（store 注入，呈现前由 store 按设置门控）。
    var onUpdateAlert: ((MusicScriptUpdateAlert) -> Void)?
    /// 检测会话使用独立、限速的传输；正常播放保持原有传输。
    var checkTransport: (@Sendable (URLRequest, Int, Int?) async throws -> (Data, HTTPURLResponse))?
    /// BR-008 宿主侧幂等：同一会话重复 showUpdateAlert 仅首次转发（preload once 之外的第二道闸）。
    private var updateAlertDelivered = false

    init(id: UUID, host: MusicScriptHosting, http: URLSession, timeout: UInt64) {
        self.id = id
        self.host = host
        self.http = http
        self.timeout = timeout
        host.onScriptAction = { [weak self] event in self?.receive(event) }
    }

    func start(_ script: MusicScript) async throws {
        if startup == nil {
            startup = Task {
                let json = try await exchange("init") { host.loadScript(scriptInfo: script.scriptInfo) }
                let initData = try MusicScriptWire.decode(json)
                guard initData["status"] as? Bool == true, let info = initData["info"] as? Object,
                      let sources = info["sources"] as? [String: Object], sources.contains(where: { entry in
                          guard MusicSite(rawValue: entry.key) != nil, let actions = entry.value["actions"] as? [String] else { return false }
                          return actions.contains("lyric") || (actions.contains("musicUrl") && !(entry.value["qualitys"] as? [String] ?? []).isEmpty)
                      }) else { throw MusicScriptError(initData["errorMessage"] as? String ?? "音源未声明支持的站点或操作。") }
                self.sources = sources
            }
        }
        try await startup?.value
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
    }

    /// 返回 (value, type, lxlyric)：musicUrl 的 type 是协议协商档，预载脚本通常回填请求值，
    /// 不能据此证明内容编码；lyric 回包无 type，置 nil。`lxlyric` 为 lyric 回包里官方
    /// 预留的字级歌词 JSON 字段（FR-033 脚本通道），老音源不回传该字段时置 nil。
    func resolve(_ action: String, item: CatalogItem, quality: String = "128k", timeout remaining: UInt64? = nil) async throws -> (value: String, type: String?, lxlyric: String?) {
        let site = item.site.rawValue
        guard item.kind == .song, !item.key.isEmpty else { throw MusicScriptError("请选择歌曲。") }
        guard let capability = sources[site], (capability["actions"] as? [String])?.contains(action) == true else {
            throw MusicScriptError(action == "lyric" ? "当前音源不提供该站点的歌词。" : "当前音源不支持该站点的播放地址。")
        }
        var type = "music"
        if action == "musicUrl" {
            guard let qualities = capability["qualitys"] as? [String],
                  let selected = MusicQuality.resolve(requested: quality, supported: qualities) else {
                throw MusicScriptError("音源没有可用音质。")
            }
            type = selected
        }
        let key = UUID().uuidString
        let data: Object = ["source": site, "action": action, "info": ["type": type, "musicInfo": MusicScriptWire.musicInfo(item)] as Object]
        let envelope = try MusicScriptWire.encode(["requestKey": key, "data": data])
        let json = try await exchange(key, timeout: remaining) { host.sendAction(action: "request", info: envelope) }
        let reply = try MusicScriptWire.decode(json)
        guard reply["status"] as? Bool == true else { throw MusicScriptError(reply["errorMessage"] as? String ?? "请求失败。") }
        guard let result = reply["result"] as? Object, result["source"] as? String == site,
              result["action"] as? String == action, let data = result["data"] as? Object,
              let value = data[action == "musicUrl" ? "url" : "lyric"] as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw MusicScriptError("音源返回了无效或空的结果。") }
        return (value, data["type"] as? String, data["lxlyric"] as? String)
    }

    func declaresLyrics(for site: MusicSite) -> Bool {
        (sources[site.rawValue]?["actions"] as? [String])?.contains("lyric") == true
    }

    /// 该源 init 握手声明的站点可用音质集合（供 store 同源降档链在声明集合内降档，BR-002）；
    /// 未声明该站点时为空。
    func declaredQualities(for site: MusicSite) -> [String] {
        (sources[site.rawValue]?["qualitys"] as? [String]) ?? []
    }

    var playableSites: [MusicSite] {
        MusicSite.allCases.filter {
            (sources[$0.rawValue]?["actions"] as? [String])?.contains("musicUrl") == true &&
            !declaredQualities(for: $0).isEmpty
        }
    }

    private func exchange(_ key: String, timeout remaining: UInt64? = nil, send: () -> Void) async throws -> String {
        let timer = Task {
            try await Task.sleep(nanoseconds: min(timeout, remaining ?? timeout))
            pending.removeValue(forKey: key)?.resume(throwing: MusicScriptError(MusicSourceResolveDeadline.timeoutMessage))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if stopped || Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                pending[key] = continuation
                send()
            }
        } onCancel: {
            Task { @MainActor in self.pending.removeValue(forKey: key)?.resume(throwing: CancellationError()) }
        }
    }

    /// 重建时以截止错误恢复请求，避免把源故障误判为用户取消。
    func stop(inFlightError: Error = CancellationError()) {
        guard !stopped else { return }
        stopped = true
        host.onScriptAction = nil
        host.destroy()
        startup?.cancel()
        for waiter in pending.values { waiter.resume(throwing: inFlightError) }
        pending.removeAll()
        for task in requests.values { task.cancel() }
        requests.removeAll()
    }

    /// 立即注销宿主并恢复等待者；原生上下文在旧脚本返回后回收。
    func destroyForRebuild() {
        stop(inFlightError: MusicScriptError(MusicSourceResolveDeadline.timeoutMessage))
    }

    /// Wait until requests already accepted by this session have delivered a response.
    /// The store uses this before handing the source id to a replacement engine.
    func waitUntilIdle() async {
        while !pending.isEmpty {
            if Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func receive(_ event: Object) {
        // 脚本 console.log 事件（{ action: "log", type, log }，无 data 字段）不参与协议握手，
        // 写入系统日志便于真机排障（工具：pymobiledevice3 syslog）。
        if event["action"] as? String == "log" {
            let type = event["type"] as? String ?? "log"
            let message = event["log"] as? String ?? ""
            NSLog("%@", "[LXMusic script][\(type)] \(message)")
        }
        guard !stopped, let json = event["data"] as? String else { return }
        switch event["action"] as? String {
        case "init":
            let waiter = pending.removeValue(forKey: "init")
            if let error = event["errorMessage"] as? String, !error.isEmpty { waiter?.resume(throwing: MusicScriptError(error)) }
            else { waiter?.resume(returning: json) }
        case "response":
            guard let reply = try? MusicScriptWire.decode(json), let key = reply["requestKey"] as? String,
                  key != "init" else { return }
            pending.removeValue(forKey: key)?.resume(returning: json)
        case "request":
            guard let message = try? MusicScriptWire.decode(json), let key = message["requestKey"] as? String,
                  requests[key] == nil else { return }
            guard requests.count < Self.maximumConcurrentRequests else {
                httpReply(key, error: "音源并发网络请求过多，请稍后重试。")
                return
            }
            let options = message["options"] as? Object ?? [:]
            do {
                let request = try MusicScriptHTTP.request(message["url"] as? String ?? "", options: options)
                let binary = options["binary"] as? Bool == true
                let followMax = MusicScriptHTTP.followMax(in: options)
                requests[key] = Task {
                    defer { requests.removeValue(forKey: key) }
                    do {
                        let (data, response): (Data, HTTPURLResponse)
                        if let checkTransport {
                            (data, response) = try await checkTransport(request, 4 * 1024 * 1024, followMax)
                        } else {
                            (data, response) = try await MusicScriptHTTP.fetch(request, session: http, limit: 4 * 1024 * 1024, followMax: followMax)
                        }
                        try Task.checkCancellation()
                        let json = try await MusicScriptHTTP.encodedResponse(key: key, http: response, bytes: data, binary: binary)
                        try Task.checkCancellation()
                        if !stopped { host.sendAction(action: "response", info: json) }
                    } catch { httpReply(key, error: MusicPlaybackFailure.scriptNetwork(error)) }
                }
            } catch { httpReply(key, error: error.localizedDescription) }
        case "cancelRequest":
            // Unlike the other event payloads, cancelRequest.data is a JSON string literal.
            if let key = try? JSONDecoder().decode(String.self, from: Data(json.utf8)) { requests[key]?.cancel() }
        case "showUpdateAlert":
            // BR-008（T1）：updateAlert 转出——宿主侧幂等仅首次；updateUrl 经 webURL 同类校验
            //（http/https、拒绝 userinfo），非法置 nil 但 log 仍呈现。
            guard !updateAlertDelivered, let message = try? MusicScriptWire.decode(json) else { return }
            updateAlertDelivered = true
            let updateURL = (message["updateUrl"] as? String).flatMap { try? MusicScript.webURL($0) }
            onUpdateAlert?(MusicScriptUpdateAlert(scriptID: id, scriptName: message["name"] as? String ?? "",
                                                  log: message["log"] as? String ?? "", updateURL: updateURL))
        default: break
        }
    }

    private func httpReply(_ key: String, response: Object? = nil, error: String? = nil) {
        guard !stopped, let json = try? MusicScriptWire.encode(["requestKey": key, "response": response as Any, "error": error as Any]) else { return }
        host.sendAction(action: "response", info: json)
    }
}
