import Foundation
#if canImport(UIKit)
import SwiftUI
#endif

// MARK: - 可测逻辑（Linux host swift test 亦编译；单测见 MusicLyricsSheetTests）

/// 歌词行复制（T7/FR-303 可注入模型）：复制单行**整行文本**（卡拉OK行同样取整行 text，
/// 不带时间戳）写入剪贴板，并经 SystemAccessibilityAnnouncer 播报结果。剪贴板与播报以
/// 闭包注入——单测用内存记录断言不碰系统剪贴板，运行时用 `live`。
@MainActor
struct LyricLineCopier {
    var write: (String) -> Void
    var announce: (String) -> Void

    /// 复制结果播报文案（与分享复制「…已复制」同款式）。
    static let announcement = "已复制歌词"

    #if canImport(UIKit)
    static let live = LyricLineCopier(
        write: { UIPasteboard.general.string = $0 },
        announce: { SystemAccessibilityAnnouncer().announce($0) })
    #endif

    func copyLine(_ line: BuiltinLyrics.LyricLine) {
        copy([line])
    }

    func copy(_ lines: [BuiltinLyrics.LyricLine]) {
        write(LyricExport.plainText(lines))
        announce(Self.announcement)
    }
}

/// 当前歌曲入口跟随播放；其他歌曲仅浏览选中的歌词。
struct LyricsEntry: Identifiable {
    let item: CatalogItem
    let pendingID: String?
    let playingID: String?
    var id: String { item.id }

    // Only follow subsequent tracks when the selected row was already the settled track.
    func displayedItem(playing: CatalogItem?) -> CatalogItem {
        if pendingID == nil, playingID == id, let playing { return playing }
        return item
    }
}

/// 独立歌词页滚动决策（T7 纯函数）：返回自动滚动目标行（nil = 不滚动）。用户拖动后暂停
/// 跟随；VoiceOver 不自动滚动定位（焦点经 accessibilityFocused 跟行）。行索引由
/// LyricPlaybackTimeline 提供（+0.3s 提前量），校准偏移在装配侧生效。
enum LyricsScrollPolicy {
    static func autoScrollTarget(followsPlayback: Bool, voiceOver: Bool, currentIndex: Int?) -> Int? {
        guard followsPlayback, !voiceOver else { return nil }
        return currentIndex
    }
}

/// 歌词校准（T8/FR-103 纯函数）：菜单当前值文案、归零目标偏移与装配标识。装配沿用
/// sheet 既有 task(id:) 机制——归零写入使标识变化（值变化即可）→ 立即按 0 偏移重装配。
enum LyricCalibration {
    /// 「校准 +1.5s / 校准 -1.5s / 校准 0.0s」三态参数文案（正 = 提前，负 = 延后）。
    static func displayText(_ offset: Double) -> String {
        let value = String(format: "%.1f", offset)
        return "校准 \(offset > 0 ? "+" : "")\(value)s"
    }

    /// 归零目标偏移：恒 0（写入 session.lyricOffsetSeconds，didSet 持久化到 UserDefaults）。
    static func reset(_ offset: Double) -> Double { 0 }

    /// 装配 task id（沿用「item#偏移」既有格式）：偏移变化即变化 → 立即重装配。
    static func assemblyIdentifier(itemID: String, offset: Double) -> String {
        "\(itemID)#\(offset)"
    }
}

/// 行「翻译」动作决策（T9/FR-304 纯函数）：官方/离线已有译文 → 定位该行译文行；
/// 无译文且离线翻译可用 → 触发该行离线翻译；不可离线 → 播报不可用（行保持原文）；
/// 正在翻译 → 无需动作（nil）。
enum LyricTranslationActionPolicy {
    enum Action: Equatable {
        case locate
        case translateOffline
        case unavailable
    }

    static func resolve(state: LyricTranslations.State, translatorAvailable: Bool) -> Action? {
        switch state {
        case .official, .offline: .locate
        case .loading: nil
        case .original: translatorAvailable ? .translateOffline : .unavailable
        }
    }
}

/// 系统离线翻译器装配入口（T9/FR-305，iOS 侧）：iOS 18+ 返回 Translation 框架网关
/// （实现见 SystemLyricTranslator.swift，canImport(Translation) 门控），其余 nil = 仅官方轨。
#if canImport(UIKit)
enum LyricTranslatorFactory {
    static var live: (any LyricTranslator)? {
        #if canImport(Translation)
        if #available(iOS 18.0, *) { return SystemLyricTranslator() }
        #endif
        return nil
    }
}

/// 系统翻译会话挂载点（T9/FR-305）：注入了 iOS 18 系统网关时经门控宿主建立简体中文
/// 翻译会话；其余（旧系统/fake 注入/无 Translation 框架）直通，与不挂载等价。
struct LyricsTranslationHook<Content: View>: View {
    let translator: (any LyricTranslator)?
    @ViewBuilder let content: () -> Content

    var body: some View {
        #if canImport(Translation)
        if #available(iOS 18.0, *), let gateway = translator as? SystemLyricTranslator {
            SystemLyricTranslationHost(gateway: gateway, content: content)
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}
#endif

#if canImport(UIKit)

/// 歌曲行的独立歌词页：纯浏览页——打开/关闭/浏览/复制零播放
/// 状态变更（不调 play/pause/seek），行不可跳播（点行 seek 已移除）。随播放滚动高亮沿用
/// LyricPlaybackTimeline（+0.3s 提前量），校准偏移经 task(id:) 重装配；卡拉OK逐字渲染
/// 保留（VoiceOver 自动降级逐行，FR-035）；每行长按或具名辅助功能动作「复制」复制整行
/// 文本并播报、「翻译」定位该行译文行（无官方轨时触发该行离线翻译）；「歌词校准」菜单
/// 迁入本页，右上角更多菜单容器供后续任务叠加（分享/下载歌词）。无歌词占位沿用
/// 「正在载入歌词/暂无歌词」；打开期间切歌随当前曲目变化刷新。
/// 翻译轨（T9/FR-304/305）：优先官方翻译轨（脚本 lxlyric/酷狗 krc 翻译块自带 + 网易
/// tlyric/QQ trans 直连），一行原文一行译文交替（译文行在对应原文行之后，纯文本不可
/// 交互）；官方轨全空且 iOS 18+ 时系统离线翻译逐句兜底（目标简体中文，失败/不可用行
/// 保持原文 + 播报）；BR-302 翻译仅展示层——不写回歌词缓存/持久化，译文结果仅进本页
/// 内存状态与会话内缓存。
struct LyricsSheet: View {
    @ObservedObject var session: MusicSession
    let player: NativePlaybackEngine
    let entry: LyricsEntry
    /// 行复制注入点（单测内存实现；生产 .live）。
    var copier = LyricLineCopier.live
    /// 系统离线翻译器注入点（T9）：生产 LyricTranslatorFactory.live（iOS 18+ 网关，
    /// 其余 nil = 仅官方轨）；单测可注入内存 fake。
    @State var translator: (any LyricTranslator)? = LyricTranslatorFactory.live
    @State private var lyricLines: [BuiltinLyrics.LyricLine] = []
    @State private var lyricsUnavailable = false
    @State private var timeline = LyricPlaybackTimeline([])
    @State private var currentLyricIndex: Int?
    @State private var followsPlayback = true
    @State private var scrollRequest = 0
    /// 逐字卡拉OK（T9/FR-033/034）：字级时间轴（脚本 lxlyric 优先、原生 yrc 兜底，
    /// 见 MusicSession.karaokeLyrics）；nil = 未命中 → 全部行回退既有逐行高亮。
    @State private var karaokeTimeline: KaraokeTimeline?
    /// 字级原文（已应用校准偏移，与 karaokeTimeline 同源）：字级自带官方译文的匹配源。
    @State private var karaokeSource: KaraokeLyrics?
    /// 逐行译文状态（原文+译文交替渲染输入；BR-302 仅内存）。
    @State private var translations = LyricTranslations(originals: 0)
    /// 官方轨会话内记忆（item.id → 译文轨；[] = 已确认无官方轨）：校准重装配不重复请求。
    @State private var officialTracks: [String: [BuiltinLyrics.LyricLine]] = [:]
    /// 装配代际（切歌/行集重置递增）：取消在途离线翻译回填误写新行集。
    @State private var translationGeneration = 0
    /// 离线翻译调度（会话内复用：译文内存缓存跨切歌/校准重装配生效）。
    @State private var offlineScheduler: LyricOfflineTranslationScheduler?
    @State private var translationLocateIndex: Int?
    @State private var translationLocateToken = 0
    /// 播放进度插值（字级点亮驱动）：随 player.$position 逐拍更新。
    @State private var playbackPosition: Double = 0
    @State private var loadedItemID: String?
    @State private var sharing: LyricExportFile?
    @State private var document: LyricLineCache.Entry?
    @State private var downloadError: String?
    @AccessibilityFocusState private var focusedLyric: Int?
    @AccessibilityFocusState private var focusedTranslation: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    private var currentItem: CatalogItem { entry.displayedItem(playing: session.playing) }
    private var followsCurrentSong: Bool { currentItem.id == session.playing?.id }

    var body: some View {
        LyricsTranslationHook(translator: translator) {
            lyricsArea(currentItem)
                .task(id: LyricCalibration.assemblyIdentifier(itemID: currentItem.id, offset: session.lyricOffsetSeconds)) {
                    await load(currentItem)
                }
        }
        .navigationTitle("歌词")
        .navigationBarTitleDisplayMode(.inline)
        // 右上角更多菜单容器（T7）：现有歌词校准迁入；分享/下载歌词由后续任务叠加。
        .toolbar { ToolbarItem(placement: .navigationBarTrailing) { optionsMenu } }
        .sheet(item: $sharing) { file in
            Group {
                if file.saveToFiles { LyricsSavePicker(url: file.url) }
                else { MusicAudioFileShare(url: file.url) }
            }.onDisappear { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        }
        .alert("导出歌词失败", isPresented: Binding(get: { downloadError != nil }, set: { if !$0 { downloadError = nil } })) {
            Button("好", role: .cancel) { downloadError = nil }
        } message: { Text(downloadError ?? "") }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("歌词")
        .onReceive(player.$position) { position in
            playbackPosition = position
            let next = followsCurrentSong ? timeline.index(at: position) : nil
            if currentLyricIndex != next { currentLyricIndex = next }
        }
    }

    // MARK: 歌词手动校准（T22/T8）：音源歌词数据本身偏移（无 offset 标签可解析）时人工
    // ±0.5s 步进校正，±10s 封顶，全局记忆（UserDefaults，不分歌）。写入 session 的
    // lyricOffsetSeconds（正 = 歌词提前，与 LRC offset 同向），立即按新偏移重装配；
    // 菜单标题展示当前校准值，「归零」一键复位（复用同一重装配机制）。

    private var optionsMenu: some View {
        Menu {
            Section(LyricCalibration.displayText(session.lyricOffsetSeconds)) {
                Button("延后 0.5 秒") {
                    session.lyricOffsetSeconds = LyricSource.clampedLyricOffset(session.lyricOffsetSeconds - 0.5)
                }
                Button("提前 0.5 秒") {
                    session.lyricOffsetSeconds = LyricSource.clampedLyricOffset(session.lyricOffsetSeconds + 0.5)
                }
                Button("归零") {
                    session.lyricOffsetSeconds = LyricCalibration.reset(session.lyricOffsetSeconds)
                }
            }
            Button("复制全部歌词") { copier.copy(lyricLines) }
                .disabled(loadedItemID != currentItem.id || lyricLines.isEmpty)
            Menu("分享歌词") { formatButtons(saveToFiles: false) }
                .disabled(loadedItemID != currentItem.id || lyricLines.isEmpty)
            Menu("下载歌词") { formatButtons(saveToFiles: true) }
                .disabled(loadedItemID != currentItem.id || lyricLines.isEmpty)
            Button("定位当前歌词") { followsPlayback = true; scrollRequest += 1 }
        } label: {
            Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("歌词选项")
        .accessibilityValue(LyricCalibration.displayText(session.lyricOffsetSeconds))
    }

    @ViewBuilder private func formatButtons(saveToFiles: Bool) -> some View {
        ForEach(LyricExport.allCases, id: \.self) { format in
            Button(format.rawValue.uppercased()) {
                guard let document, loadedItemID == currentItem.id else { return }
                do {
                    if saveToFiles && format == .lrc {
                        try session.library.saveLyrics(for: currentItem, text: document.raw)
                    }
                    sharing = LyricExportFile(url: try format.write(document, for: currentItem), saveToFiles: saveToFiles)
                } catch {
                    downloadError = error.localizedDescription
                    copier.announce(error.localizedDescription)
                }
            }.disabled(format == .lrc && !lyricLines.contains { $0.time != nil })
        }
    }

    // MARK: 装配（打开/切歌/校准变化）

    private func load(_ item: CatalogItem) async {
        translationGeneration += 1
        // 打开/切歌/校准变化即加载歌词；先清空旧行让滚动基线归零。
        // 校准沿用缓存行，不清空当前列表与焦点；真正切歌才显示载入占位。
        if loadedItemID != item.id {
            document = nil
            lyricLines = []; timeline = LyricPlaybackTimeline([]); currentLyricIndex = nil
            lyricsUnavailable = false; followsPlayback = true
            karaokeTimeline = nil
            karaokeSource = nil
            translations = LyricTranslations(originals: 0)

        }
        let loaded = await session.lyricDocument(for: item)
        guard !Task.isCancelled else { return }
        loadedItemID = item.id
        document = loaded
        if let loaded {
            let lines = LyricSource.applying(offset: session.lyricOffsetSeconds, to: loaded.lines)
            lyricLines = lines; timeline = LyricPlaybackTimeline(lines)
            currentLyricIndex = followsCurrentSong ? timeline.index(at: player.position) : nil
            lyricsUnavailable = false
            // 字级探测独立于逐行链结果（命中失败自动回退逐行，FR-033）；
            // VoiceOver 下数据照常缓存，仅渲染决策降级（FR-035，运行时切换即生效）。
            // 与逐行链同向校准（T22，正 = 提前）：字级时刻在 session 侧原样缓存，这里
            // 按「有效时刻 = 原时刻 − 偏移」对齐行高亮与逐字点亮，改校准经 task(id:) 重装配。
            karaokeSource = nil; karaokeTimeline = nil
            if let karaoke = await session.karaokeLyrics(for: item) {
                guard !Task.isCancelled else { return }
                let offset = session.lyricOffsetSeconds
                let shifted = offset == 0 ? karaoke.lines : karaoke.lines.map { line in
                    KaraokeLine(start: line.start - offset, end: line.end - offset, text: line.text,
                                words: line.words.map { KaraokeWord(start: $0.start - offset, end: $0.end - offset, word: $0.word) },
                                translation: line.translation)
                }
                karaokeSource = KaraokeLyrics(lines: shifted)
                karaokeTimeline = KaraokeTimeline(shifted)
            }
            // 翻译轨装配（T9/FR-304/305）：官方轨（字级自带 + 直连）→ 交替展示；官方轨
            // 全空且离线可用 → 系统离线翻译逐句兜底。
            guard !Task.isCancelled else { return }
            await loadTranslations(item, lines)
        } else {
            document = nil
            lyricLines = []; timeline = LyricPlaybackTimeline([]); currentLyricIndex = nil
            translations = LyricTranslations(originals: 0)
            lyricsUnavailable = true
        }
    }

    // MARK: 翻译轨（T9/FR-304/305/BR-302）

    /// 官方轨装配 + 离线兜底调度：官方轨取词带会话内记忆（校准重装配不重复请求），
    /// 与逐行链同向校准（正 = 提前）后按时间容差匹配；字级自带翻译（lxlyric/酷狗 krc
    /// 翻译块）经 KaraokeTimeline 行匹配优先对齐；官方轨全空且注入了系统翻译器时逐句
    /// 离线兜底（译文仅进本页内存状态，不写回歌词缓存/持久化）。
    private func loadTranslations(_ item: CatalogItem, _ lines: [BuiltinLyrics.LyricLine]) async {
        let generation = translationGeneration
        var track = officialTracks[item.id]
        if track == nil {
            track = (try? await BuiltinLyrics().translationTrack(for: item)) ?? []
            guard !Task.isCancelled, generation == translationGeneration else { return }
            officialTracks[item.id] = track
        }
        let matched = LyricOfficialTranslation.resolve(
            lines: lines,
            karaoke: karaokeSource,
            directTrack: LyricSource.applying(offset: session.lyricOffsetSeconds, to: track ?? []))
        translations = LyricTranslations(matched: matched)

    }

    /// 离线翻译调度复用实例：译文内存缓存跨切歌/校准重装配生效（会话内，不持久）。
    private func ensureOfflineScheduler() -> LyricOfflineTranslationScheduler? {
        guard let translator else { return nil }
        if offlineScheduler == nil {
            offlineScheduler = LyricOfflineTranslationScheduler(translator: translator, announce: copier.announce)
        }
        return offlineScheduler
    }

    /// 行「翻译」动作（FR-304）：官方/离线已有译文 → 定位该行译文行；无译文且可离线 →
    /// 触发该行离线翻译；不可离线 → 播报不可用（行保持原文，无错误弹窗）。
    private func handleTranslationAction(_ index: Int, _ line: BuiltinLyrics.LyricLine) {
        switch LyricTranslationActionPolicy.resolve(state: translations[index], translatorAvailable: translator != nil) {
        case .locate:
            translationLocateIndex = index
            translationLocateToken += 1
        case .translateOffline:
            guard let scheduler = ensureOfflineScheduler() else { return }
            let generation = translationGeneration
            Task {
                await scheduler.translateOnRequest(index: index, text: line.text) { [generation] index, state in
                    guard generation == translationGeneration else { return } // 切歌后在途回填作废
                    translations.set(index, state)
                }
                if generation == translationGeneration, translations[index].text != nil {
                    translationLocateIndex = index; translationLocateToken += 1
                }
            }
        case .unavailable:
            copier.announce(LyricOfflineTranslationScheduler.unavailableAnnouncement)
        case nil:
            break
        }
    }

    // MARK: 纯浏览滚动区（Apple Music 式：随播放高亮，不带时间戳、不可点播）

    private func lyricsArea(_ item: CatalogItem) -> some View {
        Group {
            // 占位态（载入/暂无歌词）不进滚动容器，撑满整页居中显示。
            if lyricLines.isEmpty {
                placeholder
            } else {
                ScrollView {
                    ScrollViewReader { proxy in
                        lyricSection
                            // 滚动分支首次出现（载入完成/切歌重建）即定位到当前行（无动画）；
                            // 行集变化经占位态重建必然先过 onAppear，onChange 兜底行集原位更新。
                            .onAppear {
                                guard let index = LyricsScrollPolicy.autoScrollTarget(
                                    followsPlayback: followsPlayback, voiceOver: voiceOver,
                                    currentIndex: currentLyricIndex) else { return }
                                proxy.scrollTo("lyric\(index)", anchor: .center)
                            }
                            .onChange(of: scrollRequest) { _ in
                                if let index = currentLyricIndex {
                                    proxy.scrollTo("lyric\(index)", anchor: .center)
                                    Task { @MainActor in
                                        await Task.yield()
                                        focusedLyric = index
                                    }
                                }
                            }
                            .onChange(of: translationLocateToken) { _ in
                                // 行「翻译」动作（官方/离线已有译文）：定位到该行的译文行。
                                if let index = translationLocateIndex {
                                    followsPlayback = false
                                    proxy.scrollTo("translation\(index)", anchor: .center)
                                    focusedTranslation = index
                                }
                            }
                            .onChange(of: currentLyricIndex) { index in
                                guard let index = LyricsScrollPolicy.autoScrollTarget(
                                    followsPlayback: followsPlayback, voiceOver: voiceOver,
                                    currentIndex: index) else { return }
                                if reduceMotion {
                                    proxy.scrollTo("lyric\(index)", anchor: .center)
                                } else {
                                    withAnimation(.easeInOut) { proxy.scrollTo("lyric\(index)", anchor: .center) }
                                }
                            }
                    }
                }
                .simultaneousGesture(DragGesture(minimumDistance: 10).onChanged { _ in
                    if followsPlayback { followsPlayback = false }
                })
            }
        }
    }

    private var placeholder: some View {
        Group {
            if lyricsUnavailable {
                Text("暂无歌词").font(.subheadline).foregroundStyle(.secondary)
            } else {
                ProgressView("正在载入歌词")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var lyricSection: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(lyricLines.indices, id: \.self) { index in
                self.lyricRow(lyricLines[index], at: index)
                // 译文行（T9/FR-304 交替展示）：紧跟对应原文行之后；加载/失败态不渲染
                // （行保持原文），失败经播报反馈。
                if let text = translations[index].text {
                    self.translationRow(text, at: index)
                }
            }
        }.padding().frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func lyricRow(_ line: BuiltinLyrics.LyricLine, at index: Int) -> some View {
        let isCurrent = followsCurrentSong && index == currentLyricIndex
        // 逐字卡拉OK（FR-034）：当前行命中字级数据按字渐进点亮；字级缺失或 VoiceOver
        // 一律回退既有逐行样式（FR-033 回退 / FR-035 降级，决策纯函数见 KaraokeTimeline.rowHighlight）。
        let karaoke: KaraokeLine? = if case let .words(karaokeLine)? =
            karaokeTimeline?.rowHighlight(for: line, isCurrent: isCurrent, voiceOver: voiceOver) { karaokeLine } else { nil }
        Group {
            if let karaoke {
                karaokeLabel(karaoke)
            } else {
                lyricLabel(line.text, isCurrent: isCurrent)
            }
        }
        .id("lyric\(index)")
        // 纯浏览（FR-302）：行不可点播（seek 已移除）；长按或具名辅助功能动作「复制」
        // 复制整行文本（卡拉OK行同取整行 text）并播报；「翻译」定位/触发该行译文（T9）。
        .contextMenu {
            Button("复制") { copier.copyLine(line) }
            Button("翻译") { handleTranslationAction(index, line) }
        }
        .accessibilityLabel(line.text)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityFocused($focusedLyric, equals: index)
        .accessibilityAction(named: Text("复制")) { copier.copyLine(line) }
        .accessibilityAction(named: Text("翻译")) { handleTranslationAction(index, line) }
    }

    /// 译文行（T9/FR-304 交替展示）：纯文本不可交互，样式弱化于原文行；无障碍 label
    /// 带「翻译：」前缀整行朗读。
    private func translationRow(_ text: String, at index: Int) -> some View {
        Text(verbatim: text)
            .font(.callout)
            .foregroundStyle(Color.secondary)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .id("translation\(index)")
            .accessibilityLabel("翻译：" + text)
            .accessibilityFocused($focusedTranslation, equals: index)
    }

    private func lyricLabel(_ text: String, isCurrent: Bool) -> some View {
        Text(verbatim: text)
            .font(isCurrent ? .body.bold() : .body)
            .foregroundStyle(isCurrent ? Color.primary : Color.secondary)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
    }

    /// 逐字行渲染（FR-034）：播放进度 ≥ 字起始即点亮（含演唱中的当前字），亮字沿用当前
    /// 行强调样式、未亮字用非当前行弱化样式。进度经 onReceive(player.$position) 逐拍驱动，
    /// 拖动进度变化自然联动（同一 playbackPosition）；VoiceOver 由外层 accessibilityLabel
    /// 整行朗读，逐字样式不进朗读（FR-035）。
    private func karaokeLabel(_ karaoke: KaraokeLine) -> some View {
        let flags = karaoke.litFlags(at: playbackPosition)
        var text = Text(verbatim: "")
        for (word, lit) in zip(karaoke.words, flags) {
            text = text + Text(verbatim: word.word)
                .font(lit ? Font.body.bold() : Font.body)
                .foregroundColor(lit ? Color.primary : Color.secondary)
        }
        return text
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
    }
}
#endif
