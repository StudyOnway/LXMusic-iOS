import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Combine)
import Combine
#endif

/// 所有检测会话、目录请求和音频探针共用一个节流器。
actor MusicSourceCheckNetwork {
    private let session: URLSession
    private let interval: TimeInterval
    private var nextRequest: TimeInterval = 0
    private var cooldownUntil: TimeInterval = 0
    private(set) var uncertainFailures = 0

    init(session: URLSession = MusicScriptHTTP.makeSession(), interval: TimeInterval = 1) {
        self.session = session
        self.interval = interval
    }

    func waitForRequest() async throws {
        while true {
            try Task.checkCancellation()
            let now = ProcessInfo.processInfo.systemUptime
            guard now >= cooldownUntil else {
                throw MusicSourceCheckError.uncertain("服务要求等待较长时间，请稍后重新检测。")
            }
            if now >= nextRequest {
                nextRequest = now + interval
                return
            }
            try await Task.sleep(nanoseconds: UInt64((nextRequest - now) * 1_000_000_000))
        }
    }

    func fetch(_ initial: URLRequest, limit: Int, followMax: Int? = nil, prefixOnly: Bool = false) async throws -> (Data, HTTPURLResponse) {
        var request = initial
        var redirects = 0
        var retried = false
        do {
            while true {
                try await waitForRequest()
                let (data, response) = try await MusicScriptHTTP.fetch(request, session: session, limit: limit,
                                                                      followMax: 0, prefixOnly: prefixOnly)
                if response.statusCode == 429 {
                    let delay = Self.retryDelay(response.value(forHTTPHeaderField: "Retry-After"))
                    let until = ProcessInfo.processInfo.systemUptime + delay
                    if delay > 30 { cooldownUntil = until }
                    else { nextRequest = max(nextRequest, until) }
                    if !retried {
                        retried = true
                        // 过长等待会越过脚本握手超时，保留限流结果供用户稍后重测。
                        if delay <= 30 {
                            continue
                        }
                    }
                    uncertainFailures += 1
                } else if response.statusCode >= 500 { uncertainFailures += 1 }
                if [301, 302, 303, 307, 308].contains(response.statusCode), redirects < (followMax ?? 10),
                   let location = response.value(forHTTPHeaderField: "Location"),
                   let target = URL(string: location, relativeTo: response.url)?.absoluteURL {
                    _ = try MusicScript.webURL(target.absoluteString)
                    if request.url?.host != target.host || request.url?.scheme != target.scheme || request.url?.port != target.port {
                        request.setValue(nil, forHTTPHeaderField: "Authorization")
                        request.setValue(nil, forHTTPHeaderField: "Cookie")
                    }
                    if response.statusCode == 303 || ([301, 302].contains(response.statusCode) && request.httpMethod == "POST") {
                        request.httpMethod = "GET"
                        request.httpBody = nil
                        request.setValue(nil, forHTTPHeaderField: "Content-Type")
                        request.setValue(nil, forHTTPHeaderField: "Content-Length")
                    }
                    request.url = target
                    redirects += 1
                    continue
                }
                return (data, response)
            }
        } catch {
            if !(error is CancellationError) { uncertainFailures += 1 }
            throw error
        }
    }

    static func retryDelay(_ value: String?, now: Date = Date()) -> TimeInterval {
        guard let value else { return 2 }
        if let seconds = Double(value), seconds.isFinite { return max(1, seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max(1, $0.timeIntervalSince(now)) } ?? 2
    }

    func probe(_ url: URL) async throws {
        var request = MusicScriptHTTP.defaultRequest(url, timeout: 20)
        request.setValue("bytes=0-4095", forHTTPHeaderField: "Range")
        let (data, response) = try await fetch(request, limit: 4096, prefixOnly: true)
        guard response.statusCode != 429, response.statusCode < 500 else {
            throw MusicSourceCheckError.uncertain("服务暂不可用或请求受限，请稍后重测。")
        }
        guard [200, 206].contains(response.statusCode) else {
            throw MusicScriptError("音频地址返回 HTTP \(response.statusCode)。")
        }
        switch MusicLinkValidator.sniff(data) {
        case .flac, .mp3, .wav, .m4a: return
        case .encryptedContainer: throw MusicScriptError("音源返回加密音频。")
        case .ogg, .ape: throw MusicScriptError("音源返回系统播放器不支持的音频格式。")
        case .unrecognized: throw MusicScriptError("响应不是可识别的音频，可能是错误页面。")
        }
    }
}

enum MusicSourceCheckError: LocalizedError {
    case uncertain(String)
    var errorDescription: String? { switch self { case .uncertain(let message): message } }
}

enum MusicSourceCheckVerdict: Equatable {
    case passed, failed, uncertain
    var title: String {
        switch self { case .passed: "通过"; case .failed: "失败"; case .uncertain: "未确定" }
    }
}

struct MusicSourceCheckResult: Identifiable {
    struct SiteResult: Identifiable {
        let site: MusicSite
        let song: String
        let verdict: MusicSourceCheckVerdict
        let detail: String
        var id: MusicSite { site }
    }
    let script: MusicScript
    var sites: [SiteResult] = []
    var message = ""
    var disabled = false
    var id: UUID { script.id }
    var shouldDisable: Bool { !sites.isEmpty && sites.allSatisfy { $0.verdict == .failed } }
}

@MainActor final class MusicSourceCheck {
    #if canImport(Combine)
    @Published
    #endif
    private(set) var results: [MusicSourceCheckResult] = []
    #if canImport(Combine)
    @Published
    #endif
    private(set) var progress = ""
    #if canImport(Combine)
    @Published
    #endif
    private(set) var running = false

    func run(store: MusicScriptStore, keyword: String, includeDisabled: Bool,
             network: MusicSourceCheckNetwork = MusicSourceCheckNetwork(),
             search: (@MainActor (MusicSite, String) async throws -> CatalogItem?)? = nil,
             probe: (@MainActor (URL) async throws -> Void)? = nil) async {
        guard !running else { return }
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { progress = "请输入检索词。"; return }
        let scripts = includeDisabled ? store.scripts : store.enabledScripts
        guard !scripts.isEmpty else { progress = "没有可检测的音源。"; return }
        running = true
        results = []
        defer { running = false }
        let catalog = NativeCatalog(transport: { request in
            let (data, response) = try await network.fetch(request, limit: 4 * 1024 * 1024)
            return (data, response)
        })
        var samples: [MusicSite: Result<CatalogItem?, Error>] = [:]
        do {
            for script in scripts {
                try Task.checkCancellation()
                results.append(MusicSourceCheckResult(script: script))
                let index = results.count - 1
                progress = "正在启动：\(script.name)"
                let engine = try store.makeCheckSession(for: script, network: network)
                defer { engine.stop() }
                do {
                    try await withTaskCancellationHandler {
                        try await engine.start(script)
                    } onCancel: { Task { @MainActor in engine.stop() } }
                }
                catch {
                    try Task.checkCancellation()
                    results[index].message = "无法启动，保持原状态：\(error.localizedDescription)"
                    continue
                }
                if engine.playableSites.isEmpty { results[index].message = "未声明可播放站点，保持原状态。" }
                for site in engine.playableSites {
                    try Task.checkCancellation()
                    progress = "\(script.name) · \(site.title)"
                    if samples[site] == nil {
                        do {
                            let item: CatalogItem?
                            if let search { item = try await search(site, keyword) }
                            else { item = try await catalog.searchPage(keyword, site: site, kind: .song).items.first }
                            samples[site] = .success(item)
                        } catch {
                            try Task.checkCancellation()
                            samples[site] = .failure(error)
                        }
                    }
                    let item: CatalogItem
                    do {
                        guard let found = try samples[site]!.get() else {
                            results[index].sites.append(.init(site: site, song: "", verdict: .uncertain, detail: "没有搜索结果，请更换检索词。"))
                            continue
                        }
                        item = found
                    } catch {
                        results[index].sites.append(.init(site: site, song: "", verdict: .uncertain, detail: "搜索失败：\(error.localizedDescription)"))
                        continue
                    }
                    let before = await network.uncertainFailures
                    do {
                        if site == .am, let backend = AppleMusicBackend(script: script, transport: { request, limit in
                            try await network.fetch(request, limit: limit, followMax: 0)
                        }) {
                            let quality = MusicQuality.resolve(requested: "320k", supported: engine.declaredQualities(for: .am)) ?? "320k"
                            let resource = try await AppleMusicPlayback.shared.resolve(script: script, songID: item.key,
                                                                                      quality: quality, backend: backend)
                            if resource.url.isFileURL {
                                guard AppleMusicPlayback.contains(resource.url) else { throw MusicLibraryError.invalidAudio }
                            } else if StreamingMediaChannel.fileURL(for: resource.url) != nil {
                                // 流式通道代理 URL：resolve 返回即代表清单/密钥/首分片解密已成功。
                            } else if let probe { try await probe(resource.url) }
                            else { try await network.probe(resource.url) }
                        } else {
                            let reply = try await engine.resolve("musicUrl", item: item, quality: "128k")
                            try MusicLinkValidator.gate(reply.value)
                            let url = try MusicScript.webURL(reply.value)
                            if let probe { try await probe(url) } else { try await network.probe(url) }
                        }
                        try Task.checkCancellation()
                        results[index].sites.append(.init(site: site, song: item.title, verdict: .passed, detail: "音频响应有效"))
                    } catch {
                        try Task.checkCancellation()
                        let uncertain = await network.uncertainFailures > before || Self.isUncertain(error)
                        results[index].sites.append(.init(site: site, song: item.title, verdict: uncertain ? .uncertain : .failed,
                                                         detail: error.localizedDescription))
                    }
                }
            }
            try Task.checkCancellation()
            // 整轮结束前不改启用状态；取消不会留下半轮自动停用。
            for index in results.indices where results[index].shouldDisable && store.enabledIDs.contains(results[index].id) {
                try store.disable(results[index].id)
                results[index].disabled = true
            }
            progress = "检测完成，已停用 \(results.filter(\.disabled).count) 个音源。"
        } catch {
            progress = Task.isCancelled || error is CancellationError ? "检测已取消，未自动停用音源。" : "检测未完成：\(error.localizedDescription)"
        }
    }

    static func isUncertain(_ error: Error) -> Bool {
        if error is URLError || error is MusicSourceCheckError || error is CancellationError { return true }
        if let backend = error as? AppleMusicBackendError {
            switch backend {
            case .network, .service: return true
            case .http(let code): return code == 429 || code >= 500
            default: break
            }
        }
        let message = error.localizedDescription.lowercased()
        return ["429", "502", "503", "限流", "频繁", "限制", "超时", "网络", "暂不可用", "timeout", "timed out", "network", "rate limit", "too many"]
            .contains { message.contains($0) }
    }
}

#if canImport(Combine)
extension MusicSourceCheck: ObservableObject {}
#endif
