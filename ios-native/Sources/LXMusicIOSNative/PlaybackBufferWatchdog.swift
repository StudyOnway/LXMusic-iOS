import Foundation

/// T5 缓冲看门狗（FR-203/AC-203/BR-201）：`.buffering` 零推进窗口判定纯逻辑。
/// 时钟由调用方注入（arm/observe/stalled 全部显式传时间戳），Linux swift test
/// 覆盖零推进触发/持续推进不触发两态；Darwin 侧 NativePlaybackEngine 按
/// pollInterval 轮询采样，判定死链后经既有失败路径（failPlayback → onFailure →
/// MusicSession 恢复预算机）触发恢复，不另起一套（C-004）。
/// 进展定义遵循 BR-201：网络字节接收/解密输出/落盘推进任一活跃即有进展；
/// 直链场景以 loadedTimeRanges 前沿推进等价表达——「未出声」不参与判定，
/// 大首分片（10-30MB）下载推进不误伤。
struct PlaybackBufferWatchdog {
    /// 零推进即判死链的窗口（AC-203：10s 内无任一信号活动）。
    static let stallTimeout: TimeInterval = 10
    /// 轮询采样间隔（引擎接线参数；1s → 窗口内 10 次采样）。
    static let pollInterval: TimeInterval = 1

    /// 一次进展采样；nil 表示该信号本场景不可观测，按 0 参与比较（缺失=尚无字节/范围）。
    struct Sample {
        var networkBytes: Int64? = nil   // 网络字节接收累计
        var decryptedBytes: Int64? = nil // 解密输出累计
        var diskBytes: Int64? = nil      // 落盘推进（受控流式文件当前长度）
        var loadedSeconds: Double? = nil // AVPlayer loadedTimeRanges 前沿（直链可观测信号）

        /// 任一信号相对上一次采样严格增长即算推进；首样按全零基线比较，
        /// 回退/持平/负值与非有限值不算推进（异常读数按 0 兜底）。
        func advances(from previous: Sample?) -> Bool {
            let base = previous ?? Sample()
            func bytes(_ value: Int64?) -> Int64 { value.map { max(0, $0) } ?? 0 }
            func seconds(_ value: Double?) -> Double {
                guard let value, value.isFinite, value > 0 else { return 0 }
                return value
            }
            return bytes(networkBytes) > bytes(base.networkBytes)
                || bytes(decryptedBytes) > bytes(base.decryptedBytes)
                || bytes(diskBytes) > bytes(base.diskBytes)
                || seconds(loadedSeconds) > seconds(base.loadedSeconds)
        }
    }

    private(set) var armed = false
    private var lastSample: Sample?
    /// 最近一次推进（或武装）时刻；零推进窗口自该时刻起算。
    private var windowStart: TimeInterval = 0

    /// 进入缓冲时武装：窗口自此刻起算。
    mutating func arm(at now: TimeInterval) {
        armed = true
        lastSample = nil
        windowStart = now
    }

    mutating func disarm() {
        armed = false
        lastSample = nil
    }

    /// 采样：观测到推进即重置窗口，返回是否推进；未武装时采样无效。
    @discardableResult
    mutating func observe(_ sample: Sample, at now: TimeInterval) -> Bool {
        guard armed else { return false }
        let progressed = sample.advances(from: lastSample)
        if progressed { windowStart = now }
        lastSample = sample
        return progressed
    }

    /// 零推进窗口判定：距最近推进（或武装）已达 stallTimeout 仍无推进。
    func stalled(at now: TimeInterval) -> Bool {
        guard armed else { return false }
        return now >= windowStart + Self.stallTimeout
    }
}

/// resolveResource 的 urlCache 优先命中判定（原 MusicAppView 内联逻辑，T5 提取为
/// 平台中立单元供 Linux 单测）：条目缺失或链接形态不可播返回 nil，调用方落回
/// 脚本重取。看门狗判死链清缓存后本判定必须返回 nil——重解析不得直接返回
/// 原失败 URL（FR-204/AC-204）。
enum PlaybackCachedLinkGate {
    static func resource(from cache: MusicURLCache, item: CatalogItem, quality: String,
                         sourceIDs: [UUID]) -> MusicPlaybackResource? {
        guard let cached = cache.entry(for: item, quality: quality, sourceIDs: sourceIDs),
              MusicLinkValidator.classify(cached.url).isPlayable else { return nil }
        return MusicPlaybackResource(url: cached.url, quality: cached.type, sourceID: cached.sourceID)
    }
}
