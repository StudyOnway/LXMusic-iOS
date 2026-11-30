import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// T3 流式媒体通道：把 T2 引擎增量落盘的 fMP4（流式中途即可读，ftyp+moov 在前、
// 文件持续增长）喂给 AVPlayer。本文件是平台中立的服务逻辑（注册表、增长读取、
// Range 供给、路由/水位策略），在 Linux host 以 swift test 覆盖；Darwin 侧的
// AVAssetResourceLoaderDelegate 见 StreamingMediaResourceLoader.swift。
//
// 进程内通道按请求区间供给已有数据，并等待生产端继续写入。
// 注册表仅接受 Caches/LXAppleAudio/<会话>/ 内的路径，代理 URL 使用不透明 token。
//
// 增长文件读取语义（明确约定并测试）：
// - 请求起点已有数据：按当前可得长度分块应答（≤ maxChunkSize），满足请求长度
//   或抵达生产完成后的 EOF 即完成；生产期间读到当前 EOF 时等待增长。
// - 文件被删除（T2 失败/取消即删 partial）：供给以 fileGone 终止，加载请求以
//   错误完成 → AVPlayerItem 失败 → 引擎既有失败路径接管。
// - 无数据级超时：缓冲不足表现为原生卡顿（waitingToPlayAtSpecifiedRate），
//   数据到位后自动续播；供给任务随 loading request 取消（播放器拆除）而退出。
// - 交付方契约（T4 接线时遵守）：注册路径在播放期间必须保持稳定，不可在
//   播放中重命名或删除注册文件（供给端会把消失读作 fileGone 并使条目失败）。
enum StreamingMediaChannel {
    /// 代理 URL 的自定义 scheme（同 MusicSilenceRangeLoader 的 lx-silence 惯例）。
    static let scheme = "lx-stream"
    /// 生产期间的名义总长；完成后改用登记的真实长度。
    static let nominalContentLength: Int64 = 4 * 1024 * 1024 * 1024
    /// 向播放器请求的前向缓冲时长；实际缓冲行为由 AVPlayer 决定。
    static let streamingForwardBufferDuration: TimeInterval = 45
    /// 既有远程直连项水位（保持 T17 行为不变）。
    static let remoteForwardBufferDuration: TimeInterval = 10
    /// 单块应答上限；大区间按此分块，供给端逐块等待磁盘可得数据。
    static let maxChunkSize = 1_048_576
    /// 等待文件增长的轮询间隔。
    static let growthPollNanos: UInt64 = 50_000_000

    /// 受控缓存根：Caches/LXAppleAudio（与 AppleMusicPlayback 的会话目录同源）。
    static func controlledCacheRoot() -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LXAppleAudio", isDirectory: true)
    }

    /// C-001：只接受 <受控根>/<会话目录>/<文件> 一层会话布局的路径。
    static func isControlledCacheFile(_ url: URL) -> Bool {
        let root = controlledCacheRoot().standardizedFileURL.path
        let directory = url.deletingLastPathComponent().standardizedFileURL
        guard directory.path.hasPrefix(root + "/") else { return false }
        let session = directory.lastPathComponent
        return !session.isEmpty && directory.path == root + "/" + session
    }

    /// 注册流式文件并返回代理 URL；同一路径复用同一 token。注册即白名单。
    static func register(file: URL, format: PlaybackAudioDiagnostics? = nil) -> URL? {
        guard isControlledCacheFile(file) else { return nil }
        let standard = file.standardizedFileURL
        let token = registry.token(for: standard.path) ?? UUID().uuidString
        registry.add(token: token, file: standard, format: format)
        return proxyURL(token: token)
    }

    /// 播放侧查询：文件是否已注册为流式（决定路由与水位）。
    static func proxyURL(for file: URL) -> URL? {
        guard let token = registry.token(for: file.standardizedFileURL.path) else { return nil }
        return proxyURL(token: token)
    }

    /// 供给侧解析：仅注册表内的 token 可解析（白名单即注册表）。
    static func fileURL(for proxy: URL) -> URL? {
        guard proxy.scheme?.lowercased() == scheme, proxy.path == "/media", let token = proxy.host
        else { return nil }
        return registry.entry(forToken: token)?.file
    }

    static func startupFormat(for proxy: URL) -> PlaybackAudioDiagnostics? {
        guard proxy.scheme == scheme, proxy.path == "/media", let token = proxy.host else { return nil }
        return registry.entry(forToken: token)?.format
    }

    static func recordReceivedBytes(_ count: Int, file: URL) {
        registry.recordReceivedBytes(count, path: file.standardizedFileURL.path)
    }

    static func receivedByteCount(for file: URL) -> Int64 {
        registry.receivedByteCount(path: file.standardizedFileURL.path)
    }

    static func complete(file: URL) {
        guard let length = GrowingFileByteSource(url: file).availableByteCount() else { return }
        registry.complete(path: file.standardizedFileURL.path, length: length)
    }

    static func completedLength(for file: URL) -> Int64? {
        registry.completedLength(path: file.standardizedFileURL.path)
    }

    static func unregister(file: URL) {
        registry.remove(path: file.standardizedFileURL.path)
    }

    private static func proxyURL(token: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = token
        parts.path = "/media"
        return parts.url
    }

    private static let registry = StreamingMediaRegistry()

    // MARK: - 供给语义

    enum ServeOutcome: Equatable {
        case completed
        case cancelled
        case fileGone
        case invalidRange
    }

    /// 顺序供给 [offset, offset+length) 区间：已有数据立即分块应答，未写到的
    /// 部分轮询等待增长；文件消失返回 fileGone，isCancelled 为真（loading
    /// request 被播放器取消）返回 cancelled；生产完成后抵达真实 EOF 即完成。
    static func serveBytes(offset: Int64, length: Int, source: GrowingFileByteSource,
                           deliver: @escaping @Sendable (Data) -> Void,
                           isCancelled: @escaping @Sendable () -> Bool,
                           pollNanos: UInt64 = growthPollNanos) async -> ServeOutcome {
        guard offset >= 0, length >= 0 else { return .invalidRange }
        var sent: Int64 = 0
        while sent < Int64(length) {
            if isCancelled() { return .cancelled }
            guard let available = source.availableByteCount() else { return .fileGone }
            let (position, overflow) = offset.addingReportingOverflow(sent)
            guard !overflow else { return .invalidRange }
            if let end = completedLength(for: source.url), position >= end { return .completed }
            if position < available {
                let want = min(Int64(length) - sent, available - position, Int64(maxChunkSize))
                if let chunk = source.read(offset: position, maxLength: Int(want)) {
                    if !chunk.isEmpty {
                        deliver(chunk)
                        sent += Int64(chunk.count)
                        continue
                    }
                } else { return .fileGone }
            }
            do { try await Task.sleep(nanoseconds: pollNanos) } catch { return .cancelled }
        }
        return .completed
    }
}

/// 不透明 token ↔ 受控文件映射（进程内存活，NSLock 串行化；注册表即白名单）。
/// 全部字段访问在 lock 内，@unchecked Sendable 仅豁免编译器核验。
private final class StreamingMediaRegistry: @unchecked Sendable {
    private let lock = NSLock()
    typealias Entry = (file: URL, format: PlaybackAudioDiagnostics?)
    private var filesByToken: [String: Entry] = [:]
    private var tokensByPath: [String: String] = [:]
    private var networkBytesByPath: [String: Int64] = [:]
    private var completedLengths: [String: Int64] = [:]

    func complete(path: String, length: Int64) {
        lock.lock(); defer { lock.unlock() }
        completedLengths[path] = length
    }

    func completedLength(path: String) -> Int64? {
        lock.lock(); defer { lock.unlock() }
        return completedLengths[path]
    }

    func remove(path: String) {
        lock.lock(); defer { lock.unlock() }
        if let token = tokensByPath.removeValue(forKey: path) { filesByToken.removeValue(forKey: token) }
        networkBytesByPath.removeValue(forKey: path)
        completedLengths.removeValue(forKey: path)
    }

    func recordReceivedBytes(_ count: Int, path: String) {
        guard count > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        networkBytesByPath[path, default: 0] += Int64(count)
    }

    func receivedByteCount(path: String) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        return networkBytesByPath[path, default: 0]
    }

    func token(for path: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return tokensByPath[path]
    }

    func entry(forToken token: String) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        return filesByToken[token]
    }

    func add(token: String, file: URL, format: PlaybackAudioDiagnostics?) {
        lock.lock(); defer { lock.unlock() }
        filesByToken[token] = (file, format ?? filesByToken[token]?.format)
        tokensByPath[file.path] = token
    }
}

/// 增长文件的字节读取端：availableByteCount 为当前长度（nil 即文件已删除），
/// read 最多返回当前可得字节（短读合法），增长等待由 serveBytes 负责。
struct GrowingFileByteSource: Sendable {
    let url: URL

    func availableByteCount() -> Int64? {
        guard let values = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = values[.size] as? NSNumber else { return nil }
        return size.int64Value
    }

    /// pread 语义：不移动共享文件游标，天然可并发；EOF 处返回空 Data。
    func read(offset: Int64, maxLength: Int) -> Data? {
        guard offset >= 0, maxLength > 0 else { return nil }
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var buffer = Data(count: maxLength)
        let received = buffer.withUnsafeMutableBytes { raw -> Int in
            pread(fd, raw.baseAddress, maxLength, off_t(offset))
        }
        guard received > 0 else { return received == 0 ? Data() : nil }
        buffer.removeLast(maxLength - received)
        return buffer
    }
}

/// 播放路由：已注册的流式文件走通道（代理 URL + 流式水位），其余保持既有
/// 行为（文件 0s、远程 10s）。NativePlaybackEngine.makePlayer 按此构造
/// AVPlayerItem。
enum PlaybackStreamRoute: Equatable {
    case proxied(URL)
    case direct(URL)

    static func resolve(_ url: URL) -> PlaybackStreamRoute {
        // T4 播放链路直接传入通道代理 URL（首分片即播的解析产物）。
        if url.scheme?.lowercased() == StreamingMediaChannel.scheme { return .proxied(url) }
        if let proxy = StreamingMediaChannel.proxyURL(for: url) { return .proxied(proxy) }
        return .direct(url)
    }

    var startupBufferDuration: TimeInterval {
        if case .proxied = self { return 1 }
        return forwardBufferDuration
    }

    var forwardBufferDuration: TimeInterval {
        switch self {
        case .proxied: return StreamingMediaChannel.streamingForwardBufferDuration
        case .direct(let url):
            return url.isFileURL ? 0 : StreamingMediaChannel.remoteForwardBufferDuration
        }
    }
}
