import Foundation

/// Completed files are kept for this process so clearing a lookup cannot unlink an AVPlayer resource.
@MainActor final class AppleMusicPlayback {
    struct Resource: Sendable {
        let url: URL
        let quality: String
    }
    /// 首分片就绪信号（引用语义）：prepare 在首分片完整落盘时经 `fire()` 触发恰好
    /// 一次（引擎侧保证），播放层据此提前交付播放资源并继续后台续流。
    final class FirstFragmentSignal: @unchecked Sendable {
        private let handler: @Sendable (PlaybackAudioDiagnostics?) -> Void
        init(handler: @escaping @Sendable (PlaybackAudioDiagnostics?) -> Void) { self.handler = handler }
        func fire(_ format: PlaybackAudioDiagnostics? = nil) { handler(format) }
    }
    /// 流式准备闭包：闭包返回即整曲流完（HLS 返回落定最终路径的 destination，直连
    /// 媒体立即返回远程 URL，不触发信号）。
    typealias Prepare = @Sendable (AppleMusicBackend, String, String, URL, FirstFragmentSignal) async throws -> Resource
    /// 下载入库准备闭包（T6）：整文件准备完成返回成品——HLS 为传统 M4A 成品文件 URL
    /// （AppleMusicPreparation 非流式路径），直连媒体为远程 URL。
    typealias DownloadPrepare = @Sendable (AppleMusicBackend, String, String, URL) async throws -> Resource
    private struct Key: Hashable {
        let source: UUID
        let code: String
        let song: String
        let quality: String
    }
    /// 一次解析工作：`task` 覆盖整条流生命周期（成功登记缓存、失败/取消清理产物）；
    /// `live` 等待首分片交付（播放路径）；`early` 是首分片就绪后发放的播放资源
    /// （通道代理 URL，永不进缓存注册表）。下载入库不共享此工作（见 download）。
    private struct Work {
        let id: UUID
        let task: Task<Void, Error>
        var live: [UUID: CheckedContinuation<Resource, Error>] = [:]
        var early: Resource?
    }
    static let shared = AppleMusicPlayback()
    private static var completed = Set<URL>()
    private let directory: URL
    private let prepare: Prepare
    private let prepareDownload: DownloadPrepare
    private let byteLimit: Int
    /// 源解析截止（FR-201）：等首分片/成品的交付在截止内未发生即按源解析失败退还等待者。
    private let resolveDeadline: UInt64
    private var completedBytes = 0
    private var cached = [Key: Resource]()
    private var pending = [Key: Work]()

    init(directory: URL? = nil, byteLimit: Int = 2 * 1024 * 1024 * 1024,
         resolveDeadline: UInt64 = MusicSourceResolveDeadline.nanoseconds,
         prepare: @escaping Prepare = AppleMusicPlayback.prepareMedia,
         prepareDownload: @escaping DownloadPrepare = AppleMusicPlayback.prepareDownloadMedia) {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LXAppleAudio", isDirectory: true)
        self.directory = directory ?? base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        self.byteLimit = byteLimit
        self.resolveDeadline = resolveDeadline
        self.prepare = prepare
        self.prepareDownload = prepareDownload
        if directory == nil {
            let current = self.directory
            Task.detached(priority: .utility) {
                let fm = FileManager.default
                // This singleton owns one session directory; no delivered file is evicted mid-playback.
                for old in (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? [] where old != current {
                    try? fm.removeItem(at: old)
                }
            }
        }
    }

    static func contains(_ url: URL) -> Bool {
        guard completed.contains(url), url.isFileURL,
              url.standardizedFileURL == url.resolvingSymlinksInPath().standardizedFileURL,
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) > 0 else { return false }
        return true
    }

    /// 播放解析：会话缓存命中返回成品文件 URL（重播零网络等待）；流式路径在首分片
    /// 就绪时返回通道代理 URL（真实路径只进通道注册表，代理 URL 永不进缓存注册表），
    /// 整曲后台续流完成后以真实文件 URL 登记缓存。重复/并发解析沿用等待者去重；
    /// 下载入库走独立整文件准备（download），不共享、不等待此工作。
    func resolve(script: MusicScript, songID: String, quality: String, backend: AppleMusicBackend, timeout remaining: UInt64? = nil) async throws -> Resource {
        try Task.checkCancellation()
        let key = Key(source: script.id, code: script.code, song: songID, quality: quality)
        // 重播命中：返回登记的真实文件 URL（零网络等待）。播放路由仍走 T3 通道
        // （文件在流式播放时已注册且 token 稳定），fMP4 交付保持单一通路；撤销注册
        // 会打断可能仍在播的通道项（如交叉淡入淡出中的预备项），故不为重播改直连。
        // 缓存注册表（cached/completed/contains）始终只含真实文件 URL。
        if let resource = cached[key], Self.contains(resource.url) { return resource }
        let waiter = UUID()
        let work: Work
        if let existing = pending[key] {
            work = existing
        } else {
            // shortcut: retain delivered files for the session; use resource leases before adding live eviction.
            let reservation = min(byteLimit, 512 * 1024 * 1024)
            guard reservation <= byteLimit - completedBytes - pending.count * reservation else {
                throw MusicScriptError("Apple Music 临时空间已满，请重新启动应用。")
            }
            work = makeWork(key: key, songID: songID, quality: quality, backend: backend,
                            destination: directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("m4a"))
            pending[key] = work
        }
        // 首分片已交付的在途流：后来者直接拿同一播放资源（路径自始落定，不改名）。
        if let early = work.early { return early }
        // 解析截止（FR-201）：deadline 内未交付即按源解析失败退还该等待者（截止错误非取消——
        // 衔接负缓存与池轮换）；交付前失去全部等待者沿用既有 release/drop 路径取消在途流并清理，
        // 不留下永久 pending。正常交付或取消时计时器随 defer 撤销（已触发者经 waiter 归属校验自愈）。
        let deadline = min(resolveDeadline, remaining ?? resolveDeadline)
        let timer = Task { [weak self] in
            try await Task.sleep(nanoseconds: deadline)
            self?.release(key, workID: work.id, waiter: waiter, error: MusicScriptError("音源响应超时。"))
        }
        defer { timer.cancel() }
        // 注册与取消除 MainActor 串行化（withCheckedThrowingContinuation 的转换体同步执行）。
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard var current = pending[key], current.id == work.id else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                current.live[waiter] = continuation
                pending[key] = current
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.release(key, workID: work.id, waiter: waiter) }
        }
    }

    // MARK: 下载入库（T6）

    /// 下载入库入口（FR-010）：为下载意图独立执行既有整文件准备（AppleMusicPreparation
    /// 非流式路径，产出传统 M4A——moov 含完整样本表，非 fMP4 分片序列）。刻意不读播放
    /// 缓存（缓存成品可能是播放流写入的 fMP4，FR-010 要求入库为传统容器），也不共享、
    /// 不等待 pending 中的在播流——播放中下载各自独立，互不等待、互不取消。
    /// 成品（HLS）以真实文件 URL 经既有登记路径进入会话缓存白名单（completed 集合与
    /// 2GiB 记账沿用播放缓存同一 ledger：单一白名单使 contains 判定语义不变，下载占用
    /// 播放缓存预算是有意取舍——入库拷贝随会话清理，总量仍受 byteLimit 约束），供
    /// MusicLibraryStore 本地分支拷贝入库；直连媒体返回远程 URL，由入库的下载分支整文件
    /// 拉取（既有路径）。失败显式抛出并清理未完成产物（下载无等待者，与 T5 锁定的
    /// makeWork「先退还、后清理」顺序等价：报错在先、产物不残留）。
    func download(script: MusicScript, songID: String, quality: String,
                  backend: AppleMusicBackend) async throws -> Resource {
        try Task.checkCancellation()
        let key = Key(source: script.id, code: script.code, song: songID, quality: quality)
        let destination = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("m4a")
        let prepare = prepareDownload
        let task = Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                let result = try await prepare(backend, songID, quality, destination)
                try Task.checkCancellation()
                return result
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
        }
        let resource = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
        guard resource.url.isFileURL else { return resource } // 直连媒体：远程 URL 不登记（入库走下载分支）
        do {
            guard resource.url == destination else { throw MusicLibraryError.invalidURL }
            let size = try resource.url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard size.isRegularFile == true, let count = size.fileSize, count > 0,
                  count <= byteLimit - completedBytes else {
                throw MusicScriptError("Apple Music 临时文件超出空间限制。")
            }
            completedBytes += count
            Self.completed.insert(resource.url)
            cached[key] = resource
            return resource
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    /// 跳歌/切歌（BR-005）：取消仍在流式中的其它歌曲并清理未登记产物；已流完登记的
    /// 成品不受影响。传入正落地歌曲的 songID 时保留其自身的预取流。
    func cancelStreaming(except songID: String?) {
        for (key, work) in Array(pending) where songID == nil || key.song != songID {
            drop(key: key, work: work)
        }
    }

    func invalidate(sourceID: UUID? = nil, songID: String? = nil) {
        func matches(_ key: Key) -> Bool {
            (sourceID == nil || key.source == sourceID) && (songID == nil || key.song == songID)
        }
        for (key, work) in Array(pending) where matches(key) { drop(key: key, work: work) }
        cached = cached.filter { !matches($0.key) }
    }

    // MARK: 内部

    private func makeWork(key: Key, songID: String, quality: String, backend: AppleMusicBackend,
                          destination: URL) -> Work {
        let id = UUID()
        let prepare = self.prepare
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let owner = self
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                // 首分片已落盘：注册通道（稳定最终路径）并向播放等待者交付代理 URL。
                let signal = FirstFragmentSignal { format in
                    Task { @MainActor in
                        owner?.deliver(key: key, workID: id, destination: destination, quality: quality, format: format)
                    }
                }
                let result = try await MusicScriptHTTP.$receivedBytes.withValue({ count in
                    StreamingMediaChannel.recordReceivedBytes(count, file: destination)
                }) {
                    try await prepare(backend, songID, quality, destination, signal)
                }
                try Task.checkCancellation()
                if result.url == destination { StreamingMediaChannel.complete(file: destination) }
                else { StreamingMediaChannel.unregister(file: destination) }
                await owner?.settle(key: key, workID: id, result: result, destination: destination)
            } catch {
                // 先摘除登记并退还等待者（失败显式报错，不静默吞错），再兜底清理产物；
                // 流式引擎的 defer 亦会在任务失败时删除未完成产物。
                await owner?.fail(key: key, workID: id, error: error)
                StreamingMediaChannel.unregister(file: destination)
                try? FileManager.default.removeItem(at: destination)
            }
        }
        return Work(id: id, task: task)
    }

    /// 首分片就绪：有播放等待者时注册通道代理（受控目录之外退回真实路径，仅测试环境）
    /// 并交付播放资源；无等待者（已全部取消）不注册。
    private func deliver(key: Key, workID: UUID, destination: URL, quality: String, format: PlaybackAudioDiagnostics?) {
        guard var work = pending[key], work.id == workID, work.early == nil, !work.live.isEmpty else { return }
        let resource = Resource(url: StreamingMediaChannel.register(file: destination, format: format) ?? destination, quality: quality)
        work.early = resource
        let live = work.live
        work.live = [:]
        pending[key] = work
        resume(Array(live.values), resource, nil)
    }

    /// 整曲流完：以真实文件 URL 登记会话缓存（2GiB 上限记账不变），退还全部剩余等待者。
    private func settle(key: Key, workID: UUID, result: Resource, destination: URL) {
        guard let work = pending[key], work.id == workID else {
            if result.url.isFileURL, !Self.completed.contains(result.url) {
                StreamingMediaChannel.unregister(file: result.url)
                try? FileManager.default.removeItem(at: result.url)
            }
            return
        }
        pending.removeValue(forKey: key)
        var failure: Error?
        if result.url.isFileURL {
            do {
                guard result.url == destination else { throw MusicLibraryError.invalidURL }
                let size = try result.url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard size.isRegularFile == true, let count = size.fileSize, count > 0,
                      count <= byteLimit - completedBytes else {
                    throw MusicScriptError("Apple Music 临时文件超出空间限制。")
                }
                completedBytes += count
                Self.completed.insert(result.url)
                cached[key] = result
            } catch {
                failure = error
                StreamingMediaChannel.unregister(file: destination)
                try? FileManager.default.removeItem(at: destination)
            }
        }
        // 直连媒体没有首分片交付：等待者在流完时拿到远程 URL（既有行为）。
        resume(Array(work.live.values), failure == nil ? result : nil, failure)
    }

    private func fail(key: Key, workID: UUID, error: Error) {
        guard let work = pending[key], work.id == workID else { return }
        pending.removeValue(forKey: key)
        resume(Array(work.live.values), nil, error)
    }

    /// 等待者退出（取消或解析截止）：按给定错误退还；交付前失去全部等待者即取消流并清理。
    private func release(_ key: Key, workID: UUID, waiter: UUID, error: Error = CancellationError()) {
        guard var work = pending[key], work.id == workID else { return }
        let liveDrop = work.live.removeValue(forKey: waiter)
        if let liveDrop {
            liveDrop.resume(throwing: error)
            // 交付前失去全部等待者即取消流并清理（交付后的续流不再受等待者影响）。
            if work.early == nil, work.live.isEmpty {
                drop(key: key, work: work)
            } else {
                pending[key] = work
            }
        }
    }

    /// 取消在途流并退还全部等待者；未登记产物由工作任务的失败路径删除。
    private func drop(key: Key, work: Work) {
        pending.removeValue(forKey: key)
        work.task.cancel()
        resume(Array(work.live.values), nil, CancellationError())
    }

    private func resume(_ continuations: [CheckedContinuation<Resource, Error>],
                        _ result: Resource?, _ error: Error?) {
        for continuation in continuations {
            if let result { continuation.resume(returning: result) }
            else { continuation.resume(throwing: error ?? CancellationError()) }
        }
    }

    nonisolated private static func prepareMedia(_ backend: AppleMusicBackend, _ songID: String,
                                                 _ quality: String, _ destination: URL,
                                                 _ firstFragmentReady: FirstFragmentSignal) async throws -> Resource {
        // T2 分相计时：url 阶段（媒体地址解析）在本层打点，引擎内阶段经注入回调接线。
        let urlStart = DispatchTime.now()
        let media = try await backend.media(songID: songID, quality: quality)
        AppleMusicStreamTiming.emit(phase: "url", milliseconds: AppleMusicStreamTiming.milliseconds(since: urlStart))
        guard media.isHLS else {
            try await backend.validateDirect(media)
            return Resource(url: media.url, quality: media.quality)
        }
        // 播放走流式引擎：首分片就绪即可起播，整曲增量落盘至稳定最终路径（无改名）。
        try await AppleMusicStreamingPreparation.prepare(url: media.url, quality: media.quality, destination: destination,
            load: { try await backend.load(url: $0, range: $1, limit: $2) },
            template: { try await backend.template(media: media, uri: $0) },
            firstFragmentReady: { firstFragmentReady.fire($0) },
            timing: { AppleMusicStreamTiming.emit(phase: $0, milliseconds: $1) })
        return Resource(url: destination, quality: media.quality)
    }

    /// 下载入库的整文件准备（T6 默认实现）：HLS 经 AppleMusicPreparation（T2 非流式路径）
    /// 产出传统 M4A（全样本表 moov + 明文复制）；直连媒体经 validateDirect 后返回远程 URL
    /// （由入库的下载分支整文件拉取）。load/template 与播放流式引擎同源（backend 同一 seam）。
    nonisolated private static func prepareDownloadMedia(_ backend: AppleMusicBackend, _ songID: String,
                                                         _ quality: String, _ destination: URL) async throws -> Resource {
        let media = try await backend.media(songID: songID, quality: quality)
        guard media.isHLS else {
            try await backend.validateDirect(media)
            return Resource(url: media.url, quality: media.quality)
        }
        try await AppleMusicPreparation.prepare(url: media.url, quality: media.quality, destination: destination,
            load: { try await backend.load(url: $0, range: $1, limit: $2) },
            template: { try await backend.template(media: media, uri: $0) })
        return Resource(url: destination, quality: media.quality)
    }
}
