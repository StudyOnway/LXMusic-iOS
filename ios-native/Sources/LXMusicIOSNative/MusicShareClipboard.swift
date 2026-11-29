import Foundation

// MARK: 纯逻辑（离线单测覆盖）：检测→待确认命中、确认框文案、条目还原、延迟重读编排

// MARK: 诊断日志（T18）：subsystem com.snowfall.music.share；只记长度/指纹/布尔，绝不记
// 剪贴板原文/口令全文。os Logger 仅 Apple 平台可用（Linux 单测工具链无 os 模块）：
// 离线编译走同签名 no-op 桩。
#if canImport(os)
import os

enum ShareClipboardLog {
    private static let logger = Logger(subsystem: "com.snowfall.music.share", category: "clipboard")

    /// 检测触发环节（foreground=冷启动/回前台，reread=延迟重读/剪贴板变更通知，url=scheme 打开）。
    static func triggered(source: StaticString) {
        logger.notice("detect triggered source=\(source, privacy: .public)")
    }

    /// 读得文本长度（绝不记原文）。
    static func readText(length: Int) {
        logger.notice("pasteboard text length=\(length, privacy: .public)")
    }

    /// 口令解析（extract）命中与否。
    static func extract(hit: Bool, length: Int) {
        logger.notice("extract hit=\(hit, privacy: .public) length=\(length, privacy: .public)")
    }

    /// 去重放行/拦截（指纹=site:kind:key，不含口令原文）。
    static func dedupe(passed: Bool, fingerprint: String) {
        logger.notice("dedupe pass=\(passed, privacy: .public) fingerprint=\(fingerprint, privacy: .public)")
    }

    /// 待确认命中置位（确认框将弹出）。
    static func pendingSet(fingerprint: String) {
        logger.notice("pendingHit set fingerprint=\(fingerprint, privacy: .public)")
    }

    /// 待确认命中清除（confirm=用户确认执行，cancel=用户取消）。
    static func pendingCleared(reason: StaticString) {
        logger.notice("pendingHit cleared reason=\(reason, privacy: .public)")
    }

    /// 确认动作延迟执行开始（脱离 alert 消失动画后落地；kind=play/album，指纹不含口令原文）。
    static func confirmAction(kind: StaticString, fingerprint: String) {
        logger.notice("confirm action start kind=\(kind, privacy: .public) fingerprint=\(fingerprint, privacy: .public)")
    }
}
#else
/// Linux 单测桩：与 iOS 侧同签名、无输出。
enum ShareClipboardLog {
    static func triggered(source: StaticString) {}
    static func readText(length: Int) {}
    static func extract(hit: Bool, length: Int) {}
    static func dedupe(passed: Bool, fingerprint: String) {}
    static func pendingSet(fingerprint: String) {}
    static func pendingCleared(reason: StaticString) {}
    static func confirmAction(kind: StaticString, fingerprint: String) {}
}
#endif

/// 剪贴板/URL 口令检测（FR-013/BR-001）：只产出"待确认"命中，绝不自动播放或导航；
/// 执行只发生在用户点确认之后（confirm，见下方 App 层）。
enum MusicShareClipboard {
    /// 文本 → 解析 + 去重过滤后的待确认命中；未命中/已提示过（同一口令只提示一次）返回 nil。
    /// BR-002 已按用户 2026-11-20 现场修订：本会话刚生成（自分享）的口令不再免提示——
    /// shouldPrompt 只看已提示集。命中后由调用方 markPrompted（用户看到确认框即记入
    /// "已提示"，只提示一次）。检测链逐环节打诊断日志（只记长度/指纹/布尔）。
    static func pendingHit(from text: String, dedupe: TokenDedupe) -> ShareTokenHit? {
        guard let hit = ShareToken.extract(from: text) else {
            ShareClipboardLog.extract(hit: false, length: text.count)
            return nil
        }
        ShareClipboardLog.extract(hit: true, length: text.count)
        guard dedupe.shouldPrompt(hit.fingerprint) else {
            ShareClipboardLog.dedupe(passed: false, fingerprint: hit.fingerprint)
            return nil
        }
        ShareClipboardLog.dedupe(passed: true, fingerprint: hit.fingerprint)
        return hit
    }

    /// 确认框正文（T15）：显示解析结果——歌名/歌手来自 URL 旧格式参数或口令纯文本回填；
    /// 有歌手才追加 "- 歌手"；专辑只显示专辑名（链接/纯文本均不携带艺人）。
    static func confirmationMessage(for hit: ShareTokenHit) -> String {
        switch hit {
        case .song(let link):
            link.singer.isEmpty
                ? "检测到外部分享的歌曲《\(link.name)》"
                : "检测到外部分享的歌曲《\(link.name)》- \(link.singer)"
        case .album(let link): "检测到外部分享的专辑《\(link.name)》"
        case .stream(let link): "播放分享的歌曲《\(link.name)》\(link.singer.isEmpty ? "" : " - " + link.singer)？临时链接可能过期。"
        }
    }

    /// 确认按钮文案（T15）：统一「确定」——歌曲现场解析播放，专辑进入详情页。
    static func confirmationActionTitle(for hit: ShareTokenHit) -> String {
        switch hit {
        case .song, .album, .stream: "确定"
        }
    }
}

extension SongTokenLink {
    /// 还原成目录条目（保留平台必需解析参数），交给 MusicSession 既有 play 流程；
    /// songmid 缺省取 key（瘦身口令不携带 songmid——kw/tx/wy 的 songmid==key 可推导；
    /// MusicScript/BuiltinLyrics 亦按 fields["songmid"] ?? key 取值）；
    /// 解析/播放失败沿用 playbackError 错误条（play 内部已处理）。
    var catalogItem: CatalogItem {
        var restored = fields
        restored["songmid"] = fields["songmid"] ?? key
        return CatalogItem(site: site, kind: .song, key: key, title: name, subtitle: singer, fields: restored)
    }
}

extension AlbumTokenLink {
    /// 还原成专辑目录条目；曲目由详情页按 site+key 重新拉取（链接不携带曲目）。
    var catalogItem: CatalogItem {
        CatalogItem(site: site, kind: .album, key: key, title: name,
                    fields: storefront.map { ["storefront": $0] } ?? [:])
    }
}

/// 延迟重读编排（T15 真机修复的可注入部分）：iOS 16+ 程序化读 UIPasteboard.general
/// 触发系统「允许粘贴」弹窗，弹窗期间同步读取返回 nil，用户放行后没有任何重读机会，
/// 导致冷启动/回前台首次检测永不命中。补偿策略：未命中后在约 0.9s 与 2s 各补读一次；
/// 命中或场景再次变化即作废未决批次（代数比对，旧延迟任务唤醒后自动失效，不堆积）。
/// 延迟执行由 runner 注入：App 侧 Task.sleep，单测手动触发（重读只更新待确认态，
/// 绝不自动执行——BR-001 不变；同一口令重复读由 TokenDedupe 已提示集拦截，
/// 只提示一次——BR-002 修订版不变）。
@MainActor
final class PasteboardRereadCoordinator {
    /// 补读延迟（纳秒）：约 0.9s（用户通常已点允许）与 2s（用户迟一点放行）。
    static let delaysNanoseconds: [UInt64] = [900_000_000, 2_000_000_000]

    private let runner: (_ delayNanoseconds: UInt64, _ work: @escaping @MainActor () -> Void) -> Void
    /// 当前有效批次代数；schedule/cancelPending 都使其递增，旧闭包唤醒后代数不匹配即失效。
    private(set) var generation = 0

    init(runner: @escaping (_ delayNanoseconds: UInt64, _ work: @escaping @MainActor () -> Void) -> Void) {
        self.runner = runner
    }

    /// App 侧默认 runner：Task.sleep 延迟后回主线程执行（nonisolated：作为普通函数值
    /// 注入 runner 槽位，不携带 MainActor 隔离）。
    nonisolated static func taskSleepRunner(delayNanoseconds: UInt64, work: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            work()
        }
    }

    /// 检测未命中：开启新批次（自动作废旧批次），在每个延迟点安排一次重读。
    func schedule(_ work: @escaping @MainActor () -> Void) {
        generation += 1
        let batch = generation
        for delay in Self.delaysNanoseconds {
            runner(delay) { [weak self] in
                guard let self, self.generation == batch else { return }
                work()
            }
        }
    }

    /// 命中：作废未决重读。
    func cancelPending() { generation += 1 }
}

#if canImport(UIKit)
import SwiftUI
import UIKit

// MARK: App 层宿主：冷启动/回前台读取 + 延迟重读 + 变更监听 + onOpenURL + 确认执行

/// 口令检测宿主（MusicAppView 挂载一次）：剪贴板与 URL scheme 复用同一条
/// 检测链（解析→去重→待确认）；确认对话框命中才弹，确认才执行（BR-001）。
@MainActor
final class MusicShareClipboardCenter: ObservableObject {
    @Published private(set) var pendingHit: ShareTokenHit?
    /// 未命中后的补偿性延迟重读（系统「允许粘贴」弹窗期间同步读为 nil）。
    private let reread = PasteboardRereadCoordinator(runner: PasteboardRereadCoordinator.taskSleepRunner)
    /// UIPasteboard.changedNotification 监听（活动期间的复制事件/系统放行后的变更）。
    /// nonisolated(unsafe)：deinit（非隔离）里移除监听用；注册与读值都在主线程。
    private nonisolated(unsafe) var changeObserver: NSObjectProtocol?
    /// 监听回调用的会话（随每次 checkPasteboard 刷新；weak，释放后通知只丢弃）。
    private weak var observationSession: MusicSession?

    /// 冷启动/回前台：幂等注册剪贴板变更监听，同步读一次走检测链；未命中（弹窗期间
    /// 读为 nil）安排 0.9s/2s 延迟重读。原文不落日志（诊断只记长度/指纹/布尔）。
    /// 用户 2026-11-24 指令：整个检测默认关，设置「检测分享口令」开启后才触发；
    /// 未开启时不读剪贴板、不注册变更监听、不安排延迟重读。onOpenURL 是用户主动
    /// 点开分享链接，属分享功能本身，不受此开关限制。
    func checkPasteboard(session: MusicSession) {
        guard MusicPreferences.shareClipboardDetectionEnabled() else {
            ShareClipboardLog.triggered(source: "disabled")
            return
        }
        observationSession = session
        registerPasteboardChangeObserverIfNeeded()
        ShareClipboardLog.triggered(source: "foreground")
        guard !check(UIPasteboard.general.string ?? "", session: session) else { return }
        reread.schedule { [weak self] in self?.rereadPasteboard() }
    }

    /// onOpenURL：口令链接文本走同一条检测链（BR-003 只认 lxmusic://）。
    func handleOpenURL(_ url: URL, session: MusicSession) {
        ShareClipboardLog.triggered(source: "url")
        check(url.absoluteString, session: session)
    }

    /// 延迟重读/变更通知共用：只在命中时更新待确认态（check 内部已作废未决重读）。
    private func rereadPasteboard() {
        guard let session = observationSession else { return }
        ShareClipboardLog.triggered(source: "reread")
        _ = check(UIPasteboard.general.string ?? "", session: session)
    }

    /// 检测链（解析→去重→待确认）；命中才 markPrompted（同一口令只提示一次）并作废未决重读。
    @discardableResult
    private func check(_ text: String, session: MusicSession) -> Bool {
        ShareClipboardLog.readText(length: text.count)
        guard let hit = MusicShareClipboard.pendingHit(from: text, dedupe: session.shareDedupe) else { return false }
        reread.cancelPending()
        session.shareDedupe.markPrompted(hit.fingerprint)
        pendingHit = hit
        ShareClipboardLog.pendingSet(fingerprint: hit.fingerprint)
        return true
    }

    /// 幂等注册 UIPasteboard.changedNotification：覆盖应用活动期间的复制事件（含系统
    /// 放行后的变更）；回调经 Task 跳回主线程；center 释放时移除监听。
    private func registerPasteboardChangeObserverIfNeeded() {
        guard changeObserver == nil else { return }
        changeObserver = NotificationCenter.default.addObserver(
            forName: UIPasteboard.changedNotification, object: UIPasteboard.general, queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.rereadPasteboard() }
        }
    }

    deinit {
        if let observer = changeObserver { NotificationCenter.default.removeObserver(observer) }
    }

    /// 用户点确认（BR-001 唯一执行入口）：歌曲经现有 play 流程播放（失败落 playbackError），
    /// 专辑打开详情页（sheet）；确认后清空待确认态。实际动作延迟 350ms 两段式执行——
    /// iOS 在 alert 消失动画期间会静默丢弃同步呈现的 sheet/新 alert（专辑详情与"播放失败"
    /// 提示均受影响），延迟到动画结束后回主线程再落地。延迟任务只执行捕获的这一份命中，
    /// 期间重复 confirm 由 pendingHit 已清空的 guard 直接拦截。
    func confirm(session: MusicSession) {
        guard let hit = pendingHit else { return }
        pendingHit = nil
        ShareClipboardLog.pendingCleared(reason: "confirm")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            switch hit {
            case .song(let link):
                ShareClipboardLog.confirmAction(kind: "play", fingerprint: hit.fingerprint)
                let item = link.catalogItem
                session.play(item, in: [item])
            case .album(let link):
                ShareClipboardLog.confirmAction(kind: "album", fingerprint: hit.fingerprint)
                session.panel = .album(link.catalogItem)
            case .stream(let link):
                let item = link.catalogItem
                session.play(item, in: [item])
            }
        }
    }

    /// 取消：忽略本次命中（已记入"已提示"，不再重复弹）。
    func cancel() {
        guard pendingHit != nil else { return }
        pendingHit = nil
        ShareClipboardLog.pendingCleared(reason: "cancel")
    }
}

/// App 层接线（MusicAppView 根部挂载一次）：冷启动 onAppear + 回前台 scenePhase
/// 都触发剪贴板检测（未命中自动延迟重读）；onOpenURL 复用同一条链；确认框命中才弹出。
private struct MusicShareClipboardMonitor: ViewModifier {
    @ObservedObject var center: MusicShareClipboardCenter
    let session: MusicSession
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onAppear { center.checkPasteboard(session: session) }
            .onChange(of: scenePhase) { phase in
                guard phase == .active else { return }
                center.checkPasteboard(session: session)
            }
            .alert("检测到分享口令", isPresented: Binding(
                get: { center.pendingHit != nil },
                set: { if !$0 { center.cancel() } }),
                presenting: center.pendingHit) { hit in
                Button(MusicShareClipboard.confirmationActionTitle(for: hit)) { center.confirm(session: session) }
                Button("取消", role: .cancel) { center.cancel() }
            } message: { hit in
                Text(MusicShareClipboard.confirmationMessage(for: hit))
            }
    }
}

extension View {
    /// 挂载剪贴板口令检测（BR-001：检测只产出待确认，绝不自动播放/导航）。
    func musicShareClipboardMonitor(center: MusicShareClipboardCenter, session: MusicSession) -> some View {
        modifier(MusicShareClipboardMonitor(center: center, session: session))
    }
}

extension MusicSession {
    /// 在线歌曲解析新临时链接并复制歌名、歌手；纯本地音频走系统文件分享。
    func shareSong(_ item: CatalogItem) {
        if item.key.hasPrefix("local:") {
            guard let url = library.localURL(for: item) else {
                error = "音频文件不可用，无法分享。"
                SystemAccessibilityAnnouncer().announce(error!)
                return
            }
            panel = .shareFile(url)
            return
        }
        SystemAccessibilityAnnouncer().announce("正在获取分享链接")
        Task {
            do {
                let url: URL
                if let shared = MusicStreamShare.playbackURL(for: item) { url = shared }
                else { url = try await scripts.musicURLInfo(for: item, quality: preferences.playbackQuality,
                                                           allowRotation: preferences.autoSwitchSource, shareableOnly: true).url }
                guard let share = MusicStreamShare(name: item.title, singer: item.subtitle, url: url) else {
                    throw MusicLibraryError.invalidURL
                }
                UIPasteboard.general.string = share.text
                SystemAccessibilityAnnouncer().announce("歌曲和临时播放链接已复制")
            } catch {
                self.error = "分享失败：\(error.localizedDescription)"
                SystemAccessibilityAnnouncer().announce(self.error!)
            }
        }
    }
}
#endif
