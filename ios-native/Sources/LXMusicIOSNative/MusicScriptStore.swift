import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Combine)
import Combine
#endif

/// JS 会话交换与 am 原生解析共用的截止预算。
enum MusicSourceResolveDeadline {
    static let nanoseconds: UInt64 = 15_000_000_000
    static let timeoutMessage = "音源响应超时。"
}

@MainActor final class MusicScriptStore {
    private struct Archive: Codable {
        var scripts = [MusicScript]()
        /// 有序启用源池；列表顺序即换源优先级（池首 = 默认音源，BR-003，派生态不单独落盘）。
        var enabledIDs = [UUID]()

        init() {}

        private enum CodingKeys: String, CodingKey { case scripts, enabledIDs, activeID }

        /// 旧单 activeID 存档读取迁移：启用集合=[旧 activeID]；无 activeID 则全空。
        /// 新结构不再写入 activeID（「使用中」状态已移除）；旧存档遗留的该字段解码时直接忽略。
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            scripts = try container.decode([MusicScript].self, forKey: .scripts)
            if let enabled = try container.decodeIfPresent([UUID].self, forKey: .enabledIDs) {
                enabledIDs = enabled
            } else {
                let legacy = try container.decodeIfPresent(UUID.self, forKey: .activeID)
                enabledIDs = legacy.map { [$0] } ?? []
            }
        }

        /// 显式编码：只写 scripts/enabledIDs，不落任何 activeID（使用中）字段。
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(scripts, forKey: .scripts)
            try container.encode(enabledIDs, forKey: .enabledIDs)
        }
    }
    #if canImport(Combine)
    @Published
    #endif
    private var archive = Archive()
    var scripts: [MusicScript] { archive.scripts }
    /// 有序启用源池（列表顺序 = 换源优先级；池首 = 默认音源）。
    var enabledIDs: [UUID] { archive.enabledIDs }
    var enabledScripts: [MusicScript] {
        archive.enabledIDs.compactMap { id in archive.scripts.first { $0.id == id } }
    }
    private(set) var loadError: String?
    /// BR-008：updateAlert 呈现队列（门控在入队处收口；UI 呈现队首，dismiss 弹出）。
    #if canImport(Combine)
    @Published
    #endif
    private(set) var pendingUpdateAlerts = [MusicScriptUpdateAlert]()

    private let file: URL
    private let http: URLSession
    private let makeHost: @MainActor () throws -> MusicScriptHosting
    private let timeout: UInt64
    private let applePlayback: AppleMusicPlayback
    /// updateAlert 呈现门控（默认读「允许音源提示更新」，可注入覆写供测试）。
    private let updateAlertEnabled: () -> Bool
    /// 每个启用源一个常驻引擎会话（懒启动）；轮换直接复用，删除/停用即停。
    private var engines = [UUID: MusicScriptSession]()
    /// 最近一次解析成功（播放/下载/歌词）使用的源标记——仅内存、不落盘、不外泄；
    /// 该源被停用/删除时据此触发播放联动（AC-007）。
    private var playbackSourceID: UUID?
    /// 最近播放源被停用/删除时的播放联动钩子（MusicSession 注入，AC-007）。
    /// 参数：被移出的最近播放源、按 `nextEnabledSource(after:)` 语义的接续源（nil = 无其他启用源，播放方应停止）。
    var onActiveSourceRemoved: ((MusicScript, MusicScript?) -> Void)?

    convenience init() {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.init(file: root.appendingPathComponent("LXMusic/music-scripts.json"))
    }

    // updateAlertEnabled 置于 makeHost 之后（尾闭包前向扫描先命中 makeHost，既有调用点不受影响）。
    init(file: URL, http: URLSession = MusicScriptHTTP.makeSession(), timeout: UInt64 = MusicSourceResolveDeadline.nanoseconds,
         applePlayback: AppleMusicPlayback = .shared,
         makeHost: @escaping @MainActor () throws -> MusicScriptHosting = {
             #if canImport(CommonCrypto) && canImport(JavaScriptCore)
             return UserApiEngineHost()
             #else
             throw MusicScriptError("此平台没有原生音源引擎。")
             #endif
         },
         updateAlertEnabled: @escaping () -> Bool = { MusicPreferences.updateAlertEnabled() }) {
        self.file = file
        self.http = http
        self.timeout = timeout
        self.applePlayback = applePlayback
        self.makeHost = makeHost
        self.updateAlertEnabled = updateAlertEnabled
        do {
            var saved = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: file))
            guard Set(saved.scripts.map(\.id)).count == saved.scripts.count else {
                throw MusicScriptError("音源记录无效。")
            }
            // 启用池对脚本集合做一致性清洗：不抛错、不丢脚本。
            var seen = Set<UUID>()
            saved.enabledIDs = saved.enabledIDs.filter { id in
                seen.insert(id).inserted && saved.scripts.contains(where: { $0.id == id })
            }
            archive = saved
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // First launch.
        } catch { loadError = "无法读取音源库；已保留原文件。\(error.localizedDescription)" }
    }

    func preview(link: String) async throws -> MusicScript {
        let url = try MusicScript.webURL(link.trimmingCharacters(in: .whitespacesAndNewlines))
        let fetched: (Data, HTTPURLResponse)
        do { fetched = try await MusicScriptHTTP.fetch(MusicScriptHTTP.defaultRequest(url, timeout: 30), session: http, limit: MusicScript.byteLimit) }
        catch { throw MusicPlaybackFailure.stage("获取脚本失败", error) }
        let (data, response) = fetched
        guard (200..<300).contains(response.statusCode) else { throw MusicScriptError("获取脚本失败：HTTP \(response.statusCode)。") }
        return try MusicScript.preview(data, origin: response.url?.absoluteString ?? url.absoluteString)
    }

    /// 音源自动更新下载（T8 FR-010）：沿用链接导入同一通道与限额（仅 http/https、无凭据、30 秒超时、
    /// 2 MiB、2xx）取回更新正文；错误文案沿用既有「获取脚本失败」结构，不携带地址（可能含密钥，SPEC §12）。
    func fetchUpdateBody(_ link: String) async throws -> Data {
        let url = try MusicScript.webURL(link.trimmingCharacters(in: .whitespacesAndNewlines))
        let fetched: (Data, HTTPURLResponse)
        do { fetched = try await MusicScriptHTTP.fetch(MusicScriptHTTP.defaultRequest(url, timeout: 30), session: http, limit: MusicScript.byteLimit) }
        catch { throw MusicPlaybackFailure.stage("获取脚本失败", error) }
        guard (200..<300).contains(fetched.1.statusCode) else { throw MusicScriptError("获取脚本失败：HTTP \(fetched.1.statusCode)。") }
        return fetched.0
    }

    func preview(document: URL) async throws -> MusicScript {
        guard document.isFileURL else { throw MusicScriptError("请选择本地脚本文件。") }
        return try await Task.detached(priority: .userInitiated) {
            #if canImport(Darwin)
            let scoped = document.startAccessingSecurityScopedResource()
            defer { if scoped { document.stopAccessingSecurityScopedResource() } }
            #endif
            return try MusicScript.preview(MusicScript.read(document, limit: MusicScript.byteLimit), origin: document.lastPathComponent)
        }.value
    }

    private func save(_ next: Archive) throws {
        if let loadError { throw MusicScriptError(loadError) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        archive = next
    }

    func importDisabled(_ script: MusicScript) throws {
        guard !scripts.contains(where: { $0.id == script.id }) else { return }
        var next = archive
        next.scripts.append(script)
        try save(next)
    }

    private func session(_ id: UUID) throws -> MusicScriptSession {
        let engine = try MusicScriptSession(id: id, host: makeHost(), http: http, timeout: timeout)
        // BR-008（T1）：updateAlert 按设置门控后入队呈现队列（幂等在会话侧收口）。
        engine.onUpdateAlert = { [weak self] alert in
            guard let self, self.updateAlertEnabled() else { return }
            if alert.updateURL == nil {
                self.pendingUpdateAlerts.append(alert)
                return
            }
            Task { @MainActor [weak self] in
                await self?.handleUpdateAlert(alert)
            }
        }
        return engine
    }

    private func handleUpdateAlert(_ alert: MusicScriptUpdateAlert) async {
        guard updateAlertEnabled(), let current = scripts.first(where: { $0.id == alert.scriptID }),
              enabledIDs.contains(alert.scriptID) else { return }
        guard let updateURL = alert.updateURL else {
            pendingUpdateAlerts.append(alert)
            return
        }
        let decision = await MusicScriptUpdate.decide(current: current, link: updateURL.absoluteString) { [weak self] link in
            guard let self else { throw MusicScriptError("音源更新失败。") }
            return try await self.fetchUpdateBody(link)
        }
        guard case .replace(let replacement) = decision else {
            if case .fallback = decision { pendingUpdateAlerts.append(alert) }
            return
        }
        do { try await replace(replacement) }
        catch { pendingUpdateAlerts.append(alert) }
    }

    /// Replace an enabled source in place. The new session must handshake first;
    /// the old session remains registered until its accepted requests are idle.
    private func replace(_ replacement: MusicScript) async throws {
        guard let index = archive.scripts.firstIndex(where: { $0.id == replacement.id }),
              archive.enabledIDs.contains(replacement.id) else { throw CancellationError() }
        let newEngine = try session(replacement.id)
        try await newEngine.start(replacement)
        guard archive.enabledIDs.contains(replacement.id), archive.scripts.indices.contains(index),
              archive.scripts[index].id == replacement.id else {
            newEngine.stop(); throw CancellationError()
        }
        var next = archive
        next.scripts[index] = replacement
        do { try save(next) }
        catch { newEngine.stop(); throw error }
        let old = engines[replacement.id]
        if let old { await old.waitUntilIdle() }
        applePlayback.invalidate(sourceID: replacement.id)
        engines[replacement.id] = newEngine
        old?.stop()
    }

    /// 引擎懒启动：池内源首次解析或显式启用时握手；失败即弃。
    private func runningEngine(for script: MusicScript) async throws -> MusicScriptSession {
        try Task.checkCancellation()
        let engine: MusicScriptSession
        if let existing = engines[script.id] { engine = existing }
        else {
            engine = try session(script.id)
            // 先登记再等待握手，让并发的播放、歌词和下载共享同一次启动。
            engines[script.id] = engine
        }
        do {
            try await engine.start(script)
            guard engines[script.id] === engine else { throw CancellationError() }
            return engine
        } catch {
            // 单个调用者取消不能停止其他调用者仍在等待的共享引擎。
            if !(error is CancellationError), engines[script.id] === engine {
                engines.removeValue(forKey: script.id)
                engine.stop()
            }
            throw error
        }
    }

    /// BR-008：UI 呈现完队首 updateAlert 后调用，弹出队首（空队列 no-op）。
    func dismissUpdateAlert() {
        guard !pendingUpdateAlerts.isEmpty else { return }
        pendingUpdateAlerts.removeFirst()
    }

    /// 仅重建超时会话，业务失败与用户取消继续沿用原引擎。
    nonisolated static func triggersEngineRebuild(_ error: Error) -> Bool {
        (error as? MusicScriptError)?.message == MusicSourceResolveDeadline.timeoutMessage
    }

    /// 身份守卫避免并发超时误注销已替换的会话；后台握手不阻塞当前换源。
    private func retireHungEngine(for script: MusicScript, engine failed: MusicScriptSession) {
        guard engines[script.id] === failed else { return }
        engines.removeValue(forKey: script.id)
        failed.destroyForRebuild()
        Task { await rebuildEngine(for: script) }
    }

    /// 先登记再等待握手，使并发请求共享新会话；启动失败后留给下一请求重试。
    private func rebuildEngine(for script: MusicScript) async {
        guard enabledIDs.contains(script.id), engines[script.id] == nil else { return }
        guard let fresh = try? session(script.id) else { return }
        engines[script.id] = fresh
        do {
            try await fresh.start(script)
            guard engines[script.id] === fresh else { fresh.stop(); return }
        } catch {
            if engines[script.id] === fresh {
                engines.removeValue(forKey: script.id)
                fresh.stop()
            }
        }
    }

    // Called only after consent. A failed handshake never enters the pool; other sources' running engines stay untouched.
    func enable(_ script: MusicScript, makeDefault: Bool = false) async throws {
        if let loadError { throw MusicScriptError(loadError) }
        let engine = try session(script.id)
        do {
            try await engine.start(script)
            var next = archive
            if !next.scripts.contains(where: { $0.id == script.id }) { next.scripts.append(script) }
            if !next.enabledIDs.contains(script.id) { next.enabledIDs.append(script.id) }
            if makeDefault {
                next.enabledIDs.removeAll { $0 == script.id }
                next.enabledIDs.insert(script.id, at: 0)
            }
            try save(next)
            engines[script.id]?.stop()
            engines[script.id] = engine
        } catch {
            engine.stop()
            throw error
        }
    }

    func setDefault(_ id: UUID) throws {
        guard archive.enabledIDs.contains(id) else { throw MusicScriptError("请先启用此音源。") }
        guard archive.enabledIDs.first != id else { return }
        var next = archive
        next.enabledIDs.removeAll { $0 == id }
        next.enabledIDs.insert(id, at: 0)
        try save(next)
    }

    /// 检测不得复用播放会话或更新最近使用源。
    func makeCheckSession(for script: MusicScript, network: MusicSourceCheckNetwork) throws -> MusicScriptSession {
        let engine = try MusicScriptSession(id: script.id, host: makeHost(), http: http, timeout: 90_000_000_000)
        engine.checkTransport = { request, limit, redirects in
            try await network.fetch(request, limit: limit, followMax: redirects)
        }
        return engine
    }

    /// 停用全部启用源：清空启用池并停止引擎；脚本保留（可重新启用）。
    func disable() throws {
        var next = archive
        next.enabledIDs = []
        try save(next)
        playbackSourceID = nil
        for engine in engines.values { engine.stop() }
        engines.removeAll()
        applePlayback.invalidate()
    }

    /// 停用单个源：移出启用池并停其引擎，脚本保留（可重新启用）。
    /// 若停用的是最近播放使用的源：清播放标记，并按 `nextEnabledSource(after:)` 语义返回接续源
    /// （nil = 无其他启用源，播放方应停止播放）；停用其他源返回 nil。
    @discardableResult
    func disable(_ id: UUID) throws -> MusicScript? {
        guard let index = archive.enabledIDs.firstIndex(of: id) else { return nil }
        let replacement = nextEnabledSource(after: id) // 池变更前计算（向后 + 回绕）
        let removed = archive.scripts.first { $0.id == id }
        let wasPlaying = playbackSourceID == id
        var next = archive
        next.enabledIDs.remove(at: index)
        try save(next)
        engines.removeValue(forKey: id)?.stop()
        applePlayback.invalidate(sourceID: id)
        if wasPlaying {
            playbackSourceID = nil
            if let removed { onActiveSourceRemoved?(removed, replacement) }
        }
        return wasPlaying ? replacement : nil
    }

    /// 启用池内上移一位（换源优先级提前）；仅池内源生效，池首为 no-op；持久化。
    func moveUp(_ id: UUID) throws {
        guard let index = archive.enabledIDs.firstIndex(of: id), index > 0 else { return }
        var next = archive
        next.enabledIDs.swapAt(index, index - 1)
        try save(next)
    }

    /// 启用池内下移一位；仅池内源生效，池尾为 no-op；持久化。
    func moveDown(_ id: UUID) throws {
        guard let index = archive.enabledIDs.firstIndex(of: id), index + 1 < archive.enabledIDs.count else { return }
        var next = archive
        next.enabledIDs.swapAt(index, index + 1)
        try save(next)
    }

    func remove(_ id: UUID) throws {
        let wasPlaying = playbackSourceID == id
        let replacement = wasPlaying ? nextEnabledSource(after: id) : nil // 池变更前计算
        let removed = wasPlaying ? archive.scripts.first { $0.id == id } : nil
        var next = archive
        next.scripts.removeAll { $0.id == id }
        next.enabledIDs.removeAll { $0 == id }
        try save(next)
        if let engine = engines.removeValue(forKey: id) { engine.stop() }
        applePlayback.invalidate(sourceID: id)
        if wasPlaying {
            playbackSourceID = nil
            if let removed { onActiveSourceRemoved?(removed, replacement) }
        }
    }

    /// 删除/停用 `id` 后应接续的启用源：列表顺序向后取下一个，到头回绕到开头；
    /// 无其他启用源返回 nil（调用方应停止播放）。
    func nextEnabledSource(after id: UUID) -> MusicScript? {
        let pool = enabledScripts
        guard let index = pool.firstIndex(where: { $0.id == id }) else { return pool.first }
        return (pool[(index + 1)...] + pool[...index]).first { $0.id != id }
    }

    /// 解析成功即记录最近播放源（仅内存；「使用中」状态不再持久化、不外泄）。
    func markUsed(_ id: UUID) {
        playbackSourceID = id
    }

    /// 启用池解析：按列表顺序从第一个启用源依次尝试（BR-001）；池为空抛「尚未启用音源」（BR-002）；
    /// `allowRotation=false`（「自动换源」关，BR-003）只试第一个；全部穷尽抛最后一个错误
    /// （已按源名归因包装，FR-011；localizedDescription 保持底层原因），由 MusicSession 回落内置站搜索兜底。
    /// 取链失败（解析失败/病态/加密）先在同源 init 声明的 qualitys 集合内沿固定链
    /// flac24bit→flac→320k→128k 自动降档重试（FR-010/BR-001），穷尽后才轮换下一启用源；
    /// 成功携带（用户请求档→回包协商档）降档信息。取消（停用/删除/用户停止）立即中断不降档不轮换。
    /// `startingFrom` 指定起试源（停用/删除最近播放源后的接续切换，AC-007）：按池序回绕轮换；
    /// 指定源不在池中则维持池序。
    private func resolve(_ action: String, item: CatalogItem, quality: String = "128k", allowRotation: Bool, startingFrom preferred: MusicScript? = nil, markAsUsed: Bool = true, negativeCache: MusicSourceNegativeCache? = nil, shareableOnly: Bool = false, completeFile: Bool = false, textLyrics: Bool = false) async throws -> (value: String, type: String?, lxlyric: String?, source: MusicScript, downgrade: (from: String, to: String)?) {
        if let loadError { throw MusicScriptError(loadError) }
        var pool = enabledScripts
        if let preferred, let index = pool.firstIndex(where: { $0.id == preferred.id }) {
            pool = Array(pool[index...]) + pool[..<index]
        }
        // 播放会话级负缓存（FR-005/BR-003，T3）：调用侧注入的已失败（条目,音源）组合不参与本轮轮换，
        // 全组合已失败则零请求抛出。仅注入时生效；池序与「从池首开始」既有契约（无注入路径）不变。
        if let negativeCache {
            pool = pool.filter { !negativeCache.hasFailed(itemID: item.id, sourceID: $0.id) }
            if pool.isEmpty { throw MusicScriptError("本次播放已试音源均失败。") }
        }
        guard let first = pool.first else { throw MusicScriptError("尚未启用音源。") }
        var lastError: Error?
        for script in allowRotation ? pool : [first] {
            let started = DispatchTime.now().uptimeNanoseconds
            do {
                let engine = try await runningEngine(for: script)
                var tierError: Error?
                for tier in attemptTiers(action: action, requested: quality, site: item.site, engine: engine) {
                    do {
                        try Task.checkCancellation()
                        // 握手与降档共享源预算，避免每一档重新获得完整等待时间。
                        let elapsed = DispatchTime.now().uptimeNanoseconds - started
                        let remaining = !completeFile && !shareableOnly ? timeout - min(timeout, elapsed) : nil
                        if remaining == 0 { throw MusicScriptError(MusicSourceResolveDeadline.timeoutMessage) }
                        let reply: (value: String, type: String?, lxlyric: String?)
                        let nativeLyrics = textLyrics && !engine.declaresLyrics(for: .am)
                        let native = item.site == .am && (action == "musicUrl" || nativeLyrics)
                            ? AppleMusicBackend(script: script, session: http) : nil
                        if let native, nativeLyrics {
                            let seconds = Double(remaining ?? timeout) / 1_000_000_000
                            reply = (try await native.lyric(songID: item.key, timeout: seconds), nil, nil)
                        } else if let native {
                            let resource: AppleMusicPlayback.Resource
                            if shareableOnly {
                                let media = try await native.media(songID: item.key, quality: tier)
                                guard !media.isHLS else { throw MusicScriptError("此歌曲没有可分享的播放链接。") }
                                try await native.validateDirect(media)
                                resource = .init(url: media.url, quality: media.quality)
                            } else if completeFile {
                                // 下载意图（T6/FR-010）：独立整文件准备产出传统 M4A（不共享、
                                // 不等待在播流）；直连媒体返回远程 URL，由入库的下载分支拉取。
                                resource = try await applePlayback.download(script: script, songID: item.key,
                                    quality: tier, backend: native)
                            } else {
                                // 播放路径在首分片就绪时返回通道代理 URL，整曲后台续流。
                                resource = try await applePlayback.resolve(script: script, songID: item.key,
                                    quality: tier, backend: native, timeout: remaining)
                            }
                            reply = (resource.url.absoluteString, resource.quality, nil)
                        } else {
                            do { reply = try await engine.resolve(action, item: item, quality: tier, timeout: remaining) }
                            catch {
                                if Self.triggersEngineRebuild(error) { retireHungEngine(for: script, engine: engine) }
                                throw error
                            }
                        }
                        try Task.checkCancellation()
                        // 回包抵达前源被停用/删除则作废（与既有 disable 语义一致）。
                        guard engines[script.id] === engine, enabledIDs.contains(script.id),
                              scripts.first(where: { $0.id == script.id })?.code == script.code else { throw CancellationError() }
                        // BR-003/T2/T3：取链结果双重闸——webURL 管 scheme/host/userinfo（既有文案），
                        // 增量闸接管裸域名/无资源/加密容器；musicUrl 失败即同源降档重试（FR-010），
                        // 不落缓存、不落地播放。歌词回包是文本，不参与 URL 闸门。
                        // 本机播放产物（会话缓存成品文件 URL、流式通道代理 URL）由 native 通道自证，不参与闸门。
                        if action == "musicUrl", !(native != nil && URL(string: reply.value).map({
                            AppleMusicPlayback.contains($0) || StreamingMediaChannel.fileURL(for: $0) != nil
                        }) == true) {
                            _ = try MusicScript.webURL(reply.value)
                            try MusicLinkValidator.gate(reply.value)
                        }
                        if markAsUsed { markUsed(script.id) }
                        let delivered = reply.type ?? tier
                        let downgrade = action == "musicUrl" && MusicQuality.downgrades(from: quality).contains(delivered)
                            ? (from: quality, to: delivered) : nil
                        return (reply.value, reply.type, reply.lxlyric, script, downgrade)
                    } catch {
                        if error is CancellationError { throw error }
                        if Self.triggersEngineRebuild(error) { throw error }
                        // 已注销的会话不能继续降档；当前截止不能被上一档业务错误覆盖。
                        guard engines[script.id] === engine else { throw error }
                        tierError = error
                    }
                }
                throw tierError ?? MusicScriptError("音源没有可用音质。") // 同源链穷尽 → 池轮换
            } catch {
                if error is CancellationError { throw error }
                lastError = Self.attributed(sourceName: script.name, error)
                negativeCache?.record(itemID: item.id, sourceID: script.id) // 会话内不再重试该组合（取消不入缓存）
            }
        }
        throw lastError ?? MusicScriptError("尚未启用音源。")
    }

    /// FR-010/FR-018/BR-002：单源降档尝试序列——首试档（请求档按该源声明协商的结果）+ 固定链
    /// master→atmos_plus→atmos→hires→flac24bit→flac→320k→128k 中位于其下且被该源声明
    /// （init qualitys）的档；未声明的档跳过。
    /// 非 musicUrl（歌词）或声明内无已知档时单档尝试（协商语义交给 session 既有实现）。
    private func attemptTiers(action: String, requested: String, site: MusicSite, engine: MusicScriptSession) -> [String] {
        guard action == "musicUrl" else { return [requested] }
        let declared = engine.declaredQualities(for: site)
        guard let start = MusicQuality.resolve(requested: requested, supported: declared) else { return [requested] }
        return [start] + MusicQuality.downgrades(from: start).filter { declared.contains($0) }
    }

    /// FR-011：源池内失败按源名归因包装；localizedDescription 保持底层原因（既有文案契约不变），
    /// 源名由 `MusicFallbackNotice.attributed` 组装进用户可见文案。
    private static func attributed(sourceName: String, _ error: Error) -> Error {
        if let validation = error as? MusicLinkValidationError {
            return MusicLinkValidationError(verdict: validation.verdict, sourceName: sourceName)
        }
        return MusicSourceFailure(sourceName: sourceName, underlying: error)
    }

    /// 在线播放路径：直链 + 协商档（回包 data 的 type，非内容测量）+ 实际使用的启用源（供切换播报）
    /// + 同源降档信息（供降档成功提示，FR-010）。
    /// 启用池轮换受 `allowRotation`（preferences.autoSwitchSource 总控）；
    /// `startingFrom` 接续切换起试源（停用/删除最近播放源后的播放联动，AC-007）；
    /// `negativeCache` 播放会话级（条目,音源）失败负缓存（FR-005/BR-003，T3，调用侧注入）。
    func musicURLInfo(for item: CatalogItem, quality: String = "128k", allowRotation: Bool = true, startingFrom preferred: MusicScript? = nil, markAsUsed: Bool = true, negativeCache: MusicSourceNegativeCache? = nil, shareableOnly: Bool = false, completeFile: Bool = false) async throws -> (url: URL, type: String?, source: MusicScript, downgrade: (from: String, to: String)?) {
        let reply = try await resolve("musicUrl", item: item, quality: quality, allowRotation: allowRotation, startingFrom: preferred, markAsUsed: markAsUsed, negativeCache: negativeCache, shareableOnly: shareableOnly, completeFile: completeFile)
        return (try resolvedURL(reply.value), reply.type, reply.source, reply.downgrade)
    }

    /// 下载路径兼容包装：只需直链，不关心音质 type；固定池首源不轮换；同源降档链同样适用。
    /// `completeFile`（T6）：am 走独立整文件准备（传统 M4A 成品文件 URL，不依赖/不等待
    /// 播放流）；下载入库只接受已登记的完整产物。
    func musicURL(for item: CatalogItem, quality: String = "128k") async throws -> URL {
        try resolvedURL(await resolve("musicUrl", item: item, quality: quality, allowRotation: false,
                                      completeFile: true).value)
    }

    private func resolvedURL(_ value: String) throws -> URL {
        if let url = URL(string: value) {
            // 本机播放产物：会话缓存成品（真实文件 URL）与流式通道代理 URL。
            if AppleMusicPlayback.contains(url) || StreamingMediaChannel.fileURL(for: url) != nil { return url }
        }
        return try MusicScript.webURL(value)
    }

    /// 歌词路径：默认只试池首源不轮换（下载持久化与逐字歌词脚本通道的既有口径）；`allowRotation`
    /// （播放页按「自动换源」传入，FR-017/BR-005）为真时按换源优先级逐个尝试声明了该站歌词的
    /// 已启用音源，全部未命中抛最后一个错误（由 LyricSource 回退内置站点）。
    func lyric(for item: CatalogItem, allowRotation: Bool = false) async throws -> String {
        try await resolve("lyric", item: item, allowRotation: allowRotation, markAsUsed: false, textLyrics: true).value
    }

    /// 歌词回包容器（FR-033 脚本通道）：`lyric` 逐行文本 + `lxlyric` 官方预留字级 JSON
    /// （老音源不回传该字段时为 nil）。
    struct LyricPayload { let lyric: String; let lxlyric: String? }

    /// 取词不标记最近播放源：`resolve` 默认 `markAsUsed` 会把答词的源记为 playbackSourceID，
    /// 改变停用／删除「最近播放源」时的播放联动（AC-007），歌词路径固定传 false。
    func lyricPayload(for item: CatalogItem, allowRotation: Bool = false) async throws -> LyricPayload {
        let reply = try await resolve("lyric", item: item, allowRotation: allowRotation, markAsUsed: false)
        return LyricPayload(lyric: reply.value, lxlyric: reply.lxlyric)
    }
}

#if canImport(Combine)
extension MusicScriptStore: ObservableObject {}
#endif

/// FR-011 源名归因载荷：源池内取链失败包装（localizedDescription 委托底层原因，既有契约不变）。
struct MusicSourceFailure: LocalizedError {
    let sourceName: String
    let underlying: Error
    var errorDescription: String? { underlying.localizedDescription }
}

/// 用户可见文案组装（纯函数，离线可测；MusicSession 负责接线呈现）。
/// T2/BR-002 成功换源/换站/降档静默后，`attributed` 仅由终态失败与下载失败接线；
/// `downgrade` 文案暂无接线点，保留为纯函数（含既有文案规格测试）。
enum MusicFallbackNotice {
    /// 降档成功提示：含源名、失败档（Y）与实际交付档（Z）；`action` 为「播放」/「下载」。
    /// 文案对照 AC-010 样例：「聆澜音源暂不提供 24bit 档，已用无损档播放」。
    static func downgrade(sourceName: String, from: String, to: String, action: String) -> String {
        "\(sourceName)暂不提供 \(MusicQuality.displayName(from)) 档，已用\(MusicQuality.displayName(to))档\(action)"
    }

    /// 失败原因注入音源名归因（「源名：原因」）；未归因错误原样透传。
    static func attributed(_ error: Error) -> String {
        if let validation = error as? MusicLinkValidationError, !validation.sourceName.isEmpty {
            return "\(validation.sourceName)：\(validation.localizedDescription)"
        }
        if let failure = error as? MusicSourceFailure {
            return "\(failure.sourceName)：\(failure.localizedDescription)"
        }
        return error.localizedDescription
    }
}
