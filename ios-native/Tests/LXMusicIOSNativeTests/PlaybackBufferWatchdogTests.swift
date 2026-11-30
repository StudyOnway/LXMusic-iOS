import XCTest
@testable import LXMusicIOSNative

// T5 缓冲看门狗（FR-203/AC-203/FR-204/AC-204/BR-201）：零推进窗口判定与死链
// 不复用恢复路径。时钟经参数注入（时间戳显式传递，秒），Linux swift test 可跑；
// Darwin 侧 NativePlaybackEngine 的轮询采样与 failPlayback 上报是本纯逻辑的薄封装。
final class PlaybackBufferWatchdogTests: XCTestCase {
    private func song(_ key: String, site: MusicSite = .kw) -> CatalogItem {
        CatalogItem(site: site, kind: .song, key: key, title: "测试歌曲", subtitle: "歌手")
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = "PlaybackBufferWatchdogTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }

    /// 全信号持平为零推进采样。
    private func flat(_ bytes: Int64 = 0) -> PlaybackBufferWatchdog.Sample {
        .init(networkBytes: bytes, decryptedBytes: bytes, diskBytes: bytes, loadedSeconds: Double(bytes))
    }

    // MARK: 零推进窗口判定（FR-203/AC-203）

    func testStallWindowIsTenSeconds() {
        XCTAssertEqual(PlaybackBufferWatchdog.stallTimeout, 10)
        XCTAssertEqual(PlaybackBufferWatchdog.pollInterval, 1)
    }

    func testZeroProgressForTenSecondsTriggersStallAndReloadBudget() {
        var watchdog = PlaybackBufferWatchdog()
        var recovery = MusicPlaybackRecovery()
        watchdog.arm(at: 100)
        for tick in 1...9 {
            watchdog.observe(flat(0), at: 100 + Double(tick))
            XCTAssertFalse(watchdog.stalled(at: 100 + Double(tick)))
        }
        watchdog.observe(flat(0), at: 109.999)
        XCTAssertFalse(watchdog.stalled(at: 109.999))
        XCTAssertTrue(watchdog.stalled(at: 110))
        // 看门狗触发走既有恢复预算机（C-004）：首个死链发放重取。
        XCTAssertEqual(recovery.next(isLocal: false, isShared: false, allowSwitch: true), .reload)
    }

    func testContinuousProgressNeverTriggersStall() {
        // 持续推进（字节/解密/落盘/时间范围同步增长）不触发。
        var watchdog = PlaybackBufferWatchdog()
        watchdog.arm(at: 0)
        for tick in 1...60 {
            let t = Double(tick)
            watchdog.observe(.init(networkBytes: Int64(tick) * 4_000_000, decryptedBytes: Int64(tick) * 4_000_000,
                                   diskBytes: Int64(tick) * 4_000_000, loadedSeconds: t), at: t)
            XCTAssertFalse(watchdog.stalled(at: t))
        }
        // 大首分片（10-30MB）下载中：仅落盘持续推进同样不误伤（BR-201）。
        var largeFragment = PlaybackBufferWatchdog()
        largeFragment.arm(at: 0)
        for tick in 1...60 {
            let t = Double(tick)
            largeFragment.observe(.init(diskBytes: Int64(tick) * 500_000), at: t)
            XCTAssertFalse(largeFragment.stalled(at: t))
        }
    }

    func testProgressResetsStallWindow() {
        // 零推进 9.5s 时出现一次推进 → 窗口重置，再等满 10s 才触发。
        var watchdog = PlaybackBufferWatchdog()
        watchdog.arm(at: 0)
        watchdog.observe(flat(0), at: 9)
        watchdog.observe(.init(diskBytes: 1_000_000), at: 9.5)
        XCTAssertFalse(watchdog.stalled(at: 19.4))
        XCTAssertTrue(watchdog.stalled(at: 19.5))
    }

    func testAnySingleSignalAdvanceCountsAsProgress() {
        // BR-201：网络字节/解密输出/落盘/时间范围任一持续推进即有进展。
        let generators: [(Int) -> PlaybackBufferWatchdog.Sample] = [
            { .init(networkBytes: Int64($0) * 1024) },
            { .init(decryptedBytes: Int64($0) * 1024) },
            { .init(diskBytes: Int64($0) * 1024) },
            { .init(loadedSeconds: Double($0) * 1.5) },
        ]
        for generate in generators {
            var watchdog = PlaybackBufferWatchdog()
            watchdog.arm(at: 0)
            for tick in 1...30 {
                let t = Double(tick)
                watchdog.observe(generate(tick), at: t)
                XCTAssertFalse(watchdog.stalled(at: t))
            }
        }
    }

    func testRegressionAndInvalidSignalsAreNotProgress() {
        // 回退（loadedTimeRanges 回跳）不算推进：窗口仍自最近推进（t=1 首现 5s）起算。
        var watchdog = PlaybackBufferWatchdog()
        watchdog.arm(at: 0)
        watchdog.observe(.init(loadedSeconds: 5), at: 1)
        watchdog.observe(.init(loadedSeconds: 3), at: 2)
        XCTAssertFalse(watchdog.stalled(at: 10.9))
        XCTAssertTrue(watchdog.stalled(at: 11))
        // 负值与非有限值按 0 兜底：全零基线零推进照常触发。
        var blank = PlaybackBufferWatchdog()
        blank.arm(at: 0)
        blank.observe(.init(diskBytes: -100, loadedSeconds: .nan), at: 1)
        XCTAssertTrue(blank.stalled(at: 10))
    }

    func testDisarmStopsStallDetectionAndObserveWhileDisarmedIsInert() {
        var watchdog = PlaybackBufferWatchdog()
        watchdog.arm(at: 0)
        watchdog.disarm()
        XCTAssertFalse(watchdog.armed)
        XCTAssertFalse(watchdog.stalled(at: 100))
        watchdog.observe(flat(0), at: 100)
        XCTAssertFalse(watchdog.stalled(at: 100))
    }

    // MARK: 恢复动作路径与死链不复用（FR-204/AC-204，C-004 沿用预算机）

    func testStallRecoveryClearsCacheEntryAndReparseBypassesDeadURL() throws {
        let cache = MusicURLCache(defaults: try makeDefaults())
        let item = song("dead-link")
        let source = UUID()
        let deadURL = URL(string: "https://cdn.example/dead.m4a?token=1")!
        let freshURL = URL(string: "https://cdn.example/fresh.m4a?token=2")!
        cache.store(url: deadURL, item: item, quality: "128k", type: "128k",
                    sourceID: source, sourceIDs: [source])

        // 现状语义：resolveResource 的 urlCache 优先命中返回缓存直链。
        XCTAssertEqual(PlaybackCachedLinkGate.resource(from: cache, item: item, quality: "128k",
                                                       sourceIDs: [source])?.url, deadURL)

        // 看门狗零推进 10s 判死链（注入时钟）。
        var watchdog = PlaybackBufferWatchdog()
        watchdog.arm(at: 0)
        for tick in 1...10 { watchdog.observe(flat(0), at: Double(tick)) }
        XCTAssertTrue(watchdog.stalled(at: 10))

        // 既有恢复路径（C-004）：预算机发放重取 → 先清该 item 的 urlCache 条目 → 重解析。
        var recovery = MusicPlaybackRecovery()
        XCTAssertEqual(recovery.next(isLocal: false, isShared: false, allowSwitch: true), .reload)
        cache.clear(item: item)
        // 死链不复用（AC-204）：缓存命中判定返回 nil，重解析落回脚本重取，
        // 不得直接返回原失败 URL。
        XCTAssertNil(PlaybackCachedLinkGate.resource(from: cache, item: item, quality: "128k",
                                                     sourceIDs: [source]))
        // 脚本重取的新直链照常回填缓存并命中。
        cache.store(url: freshURL, item: item, quality: "128k", type: "128k",
                    sourceID: source, sourceIDs: [source])
        XCTAssertEqual(PlaybackCachedLinkGate.resource(from: cache, item: item, quality: "128k",
                                                       sourceIDs: [source])?.url, freshURL)
    }

    func testWatchdogStallSharesRecoveryBudgetAcrossRecoveryAttempts() {
        // 看门狗触发与既有失败路径共用同一预算机：重取 1 次 → 换源 1 次 → 穷尽。
        var recovery = MusicPlaybackRecovery()
        for _ in 0..<2 {
            var watchdog = PlaybackBufferWatchdog()
            watchdog.arm(at: 0)
            for tick in 1...10 { watchdog.observe(flat(0), at: Double(tick)) }
            XCTAssertTrue(watchdog.stalled(at: 10))
            XCTAssertNotNil(recovery.next(isLocal: false, isShared: false, allowSwitch: true))
        }
        // 第三次零推进：预算穷尽不再触发恢复（报错 + 保留断点语义由调用方处理）。
        var watchdog = PlaybackBufferWatchdog()
        watchdog.arm(at: 0)
        for tick in 1...10 { watchdog.observe(flat(0), at: Double(tick)) }
        XCTAssertTrue(watchdog.stalled(at: 10))
        XCTAssertNil(recovery.next(isLocal: false, isShared: false, allowSwitch: true))
    }
}
