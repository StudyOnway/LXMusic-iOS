#if canImport(UIKit)
import SwiftUI

/// 歌词覆盖层（T5 Apple Music 式）：从播放页信息区迁出（T3 内嵌于滚动区），
/// 由 PlayerScreen 在 showLyrics 时整体替换封面/信息区，自带滚动与顶部关闭控件
/// （点行 seek 逻辑不变）。解析/高亮/居中/seek 仍只有这一份实现；无歌词时居中
/// 显示「暂无歌词」占位。
struct LyricsArea: View {
    @ObservedObject var session: MusicSession
    let player: NativePlaybackEngine
    let item: CatalogItem
    /// 覆盖层关闭控件回调（PlayerScreen 传入收起覆盖层）。
    var onClose: (() -> Void)? = nil
    @State private var lyricLines: [BuiltinLyrics.LyricLine] = []
    @State private var lyricsUnavailable = false
    @State private var timeline = LyricPlaybackTimeline([])
    @State private var currentLyricIndex: Int?
    @State private var followsPlayback = true
    @State private var scrollRequest = 0
    /// 逐字卡拉OK（T9/FR-033/034）：字级时间轴（脚本 lxlyric 优先、原生 yrc 兜底，
    /// 见 MusicSession.karaokeLyrics）；nil = 未命中 → 全部行回退既有逐行高亮。
    @State private var karaokeTimeline: KaraokeTimeline?
    /// 播放进度插值（字级点亮驱动）：随 player.$position 逐拍更新。
    @State private var playbackPosition: Double = 0
    @AccessibilityFocusState private var focusedLyric: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    var body: some View {
        Group {
            // 占位态（载入/暂无歌词）不进滚动容器，撑满覆盖层居中显示。
            if lyricLines.isEmpty {
                placeholder
            } else {
                ScrollView {
                    ScrollViewReader { proxy in
                        lyricSection
                            // 滚动分支首次出现（载入完成/切歌重建）即定位到当前行（无动画）；
                            // 行集变化经占位态重建必然先过 onAppear，onChange 兜底行集原位更新。
                            .onAppear {
                                guard !voiceOver, followsPlayback, let index = currentLyricIndex else { return }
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
                            .onChange(of: currentLyricIndex) { index in
                                guard let index, !voiceOver, followsPlayback else { return }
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
        // 顶部固定栏（不随歌词滚动）：左侧手动校准（T22），右侧关闭控件，滚动区随之下探。
        .safeAreaInset(edge: .top, spacing: 0) {
            if let onClose {
                HStack(spacing: 12) {
                    Menu {
                        Section("歌词校准：\(offsetDescription)") {
                            Button("延后 0.5 秒") {
                                session.lyricOffsetSeconds = LyricSource.clampedLyricOffset(session.lyricOffsetSeconds - 0.5)
                            }
                            Button("提前 0.5 秒") {
                                session.lyricOffsetSeconds = LyricSource.clampedLyricOffset(session.lyricOffsetSeconds + 0.5)
                            }
                        }
                        Button("定位当前歌词") { followsPlayback = true; scrollRequest += 1 }
                    } label: {
                        Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("歌词选项")
                    .accessibilityValue(offsetDescription)
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("关闭歌词")
                }.padding(.horizontal)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("歌词")
        .onReceive(player.$position) { position in
            playbackPosition = position
            let next = session.playing?.id == item.id ? timeline.index(at: position) : nil
            if currentLyricIndex != next { currentLyricIndex = next }
        }
        // task id 含偏移（T22）：校准变化即重装配——session.lyricLines 返回时应用最新
        // 偏移，行集更新后高亮/滚动/点行 seek 消费同一份调整后的行。
        .task(id: "\(item.id)#\(session.lyricOffsetSeconds)") {
            // 打开/切歌/校准变化即加载歌词；先清空旧行让滚动基线归零。
            // 校准沿用缓存行，不清空当前列表与焦点；真正切歌才显示载入占位。
            if loadedItemID != item.id {
                lyricLines = []; timeline = LyricPlaybackTimeline([]); currentLyricIndex = nil
                lyricsUnavailable = false; followsPlayback = true
                karaokeTimeline = nil
            }
            let lines = await session.lyricLines(for: item)
            guard !Task.isCancelled else { return }
            loadedItemID = item.id
            if let lines, !lines.isEmpty {
                lyricLines = lines; timeline = LyricPlaybackTimeline(lines)
                currentLyricIndex = session.playing?.id == item.id ? timeline.index(at: player.position) : nil
                lyricsUnavailable = false
                // 字级探测独立于逐行链结果（命中失败自动回退逐行，FR-033）；
                // VoiceOver 下数据照常缓存，仅渲染决策降级（FR-035，运行时切换即生效）。
                // 与逐行链同向校准（T22，正 = 提前）：字级时刻在 session 侧原样缓存，这里
                // 按「有效时刻 = 原时刻 − 偏移」对齐行高亮与逐字点亮，改校准经 task(id:) 重装配。
                if let karaoke = await session.karaokeLyrics(for: item) {
                    guard !Task.isCancelled else { return }
                    let offset = session.lyricOffsetSeconds
                    karaokeTimeline = KaraokeTimeline(offset == 0 ? karaoke.lines : karaoke.lines.map { line in
                        KaraokeLine(start: line.start - offset, end: line.end - offset, text: line.text,
                                    words: line.words.map { KaraokeWord(start: $0.start - offset, end: $0.end - offset, word: $0.word) },
                                    translation: line.translation)
                    })
                }
            } else {
                lyricLines = []; timeline = LyricPlaybackTimeline([]); currentLyricIndex = nil
                lyricsUnavailable = true
            }
        }
    }
    @State private var loadedItemID: String?

    // MARK: 歌词手动校准（T22）：音源歌词数据本身偏移（无 offset 标签可解析）时人工
    // ±0.5s 步进校正，±10s 封顶，全局记忆（UserDefaults，不分歌）。写入 session 的
    // lyricOffsetSeconds（正 = 歌词提前，与 LRC offset 同向），立即按新偏移重装配。

    /// 当前校准状态文案：正偏移 = 歌词提前，负 = 延后，0 = 无偏移。
    private var offsetDescription: String {
        let offset = session.lyricOffsetSeconds
        guard offset != 0 else { return "无偏移" }
        let seconds = String(format: "%.1fs", abs(offset))
        return offset > 0 ? "提前 \(seconds)" : "延后 \(seconds)"
    }

    // MARK: 同步歌词（Apple Music 式：随播放高亮、点击跳转、不带时间戳）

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
            }
        }.padding().frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func lyricRow(_ line: BuiltinLyrics.LyricLine, at index: Int) -> some View {
        let isCurrent = index == currentLyricIndex
        // 逐字卡拉OK（FR-034）：当前行命中字级数据按字渐进点亮；字级缺失或 VoiceOver
        // 一律回退既有逐行样式（FR-033 回退 / FR-035 降级，决策纯函数见 KaraokeTimeline.rowHighlight）。
        let karaoke: KaraokeLine? = if case let .words(karaokeLine)? =
            karaokeTimeline?.rowHighlight(for: line, isCurrent: isCurrent, voiceOver: voiceOver) { karaokeLine } else { nil }
        if let time = line.time {
            Button { session.seek(time) } label: {
                if let karaoke {
                    karaokeLabel(karaoke)
                } else {
                    lyricLabel(line.text, isCurrent: isCurrent)
                }
            }.buttonStyle(.plain)
                .id("lyric\(index)")
                .accessibilityLabel(line.text)
                .accessibilityHint("跳转到这句歌词")
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
                .accessibilityFocused($focusedLyric, equals: index)
        } else {
            lyricLabel(line.text, isCurrent: false)
                .id("lyric\(index)")
                .accessibilityLabel(line.text)
        }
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
    /// 点行 seek 与拖动进度变化自然联动（同一 playbackPosition）；VoiceOver 由外层
    /// accessibilityLabel 整行朗读，逐字样式不进朗读（FR-035）。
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
