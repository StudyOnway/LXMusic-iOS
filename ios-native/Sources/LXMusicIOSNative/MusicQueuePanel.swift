#if canImport(UIKit)
import SwiftUI

/// 待播清单面板（T4，Apple Music 式）：①模式药丸（随机/重复，读写 "music.playMode"，
/// 与播放页「更多」菜单共用同一存储联动）②当前曲目高亮区 ③待播列表（点按切播/
/// 左扫移除/拖动重排，VoiceOver 提供移除与上移下移具名动作）④清空队列 ⑤底部计数
/// 「共 N 首」；空态=当前曲目高亮+「暂无待播歌曲」。
/// 列表行坐标经每次渲染的 base 平移成整队列坐标调用 session 队列操作；当前播放曲目
/// 不在行区（左扫/移除对它天然不可达），session 侧再兜底拒绝，播放永不中断。
struct MusicQueuePanel: View {
    @ObservedObject var session: MusicSession
    @AppStorage("music.playMode") private var playMode = "list"

    private var currentItem: CatalogItem? { session.pending ?? session.playing }
    var body: some View {
        let queue = session.activeQueue
        let base = currentItem.flatMap { active in
            queue.firstIndex(where: { $0.id == active.id }).map { $0 + 1 }
        } ?? 0
        let rows = Array(queue.dropFirst(base))
        List {
            modeSection
            currentSection
            upcomingSection(rows: rows, base: base, queue: queue)
            clearSection(isEmpty: rows.isEmpty)
        }
        .navigationTitle("待播清单")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) { EditButton().disabled(rows.isEmpty) }
        }
    }

    // MARK: ① 模式药丸

    private var isShuffleOn: Bool { playMode == MusicPlayMode.random.rawValue }
    private var isRepeatAll: Bool { playMode == MusicPlayMode.listLoop.rawValue }
    private var isRepeatOne: Bool { playMode == MusicPlayMode.singleLoop.rawValue }
    private var isRepeatActive: Bool { isRepeatAll || isRepeatOne }

    private var modeSection: some View {
        Section {
            AdaptiveActionStack(spacing: 10) {
                pillButton(title: "随机播放", systemImage: "shuffle", active: isShuffleOn) {
                    session.setShuffle(!isShuffleOn)
                }
                .accessibilityValue(isShuffleOn ? "开" : "关")
                .accessibilityAddTraits(isShuffleOn ? [.isSelected] : [])

                pillButton(title: "重复播放", systemImage: isRepeatOne ? "repeat.1" : "repeat", active: isRepeatActive) {
                    session.cycleRepeatMode()
                }
                .accessibilityValue(isRepeatOne ? "单曲循环" : (isRepeatAll ? "列表循环" : "关"))
                .accessibilityAddTraits(isRepeatActive ? [.isSelected] : [])
                .accessibilityHint("在顺序播放、列表循环、单曲循环间切换")
            }
            .frame(minHeight: 44)
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            .listRowBackground(Color.clear)
        }
    }

    private func pillButton(title: String, systemImage: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Label(title, systemImage: systemImage)
                if active { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .font(.subheadline.weight(active ? .semibold : .regular))
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .tint(.primary)
    }

    // MARK: ② 当前曲目高亮区

    @ViewBuilder
    private var currentSection: some View {
        Section {
            if let item = currentItem {
                MusicQueueCurrentRow(item: item, artworkFile: session.library.artworkLocation(for: item),
                                     player: session.player, isLoading: session.pending != nil)
            }
        }
    }

    // MARK: ③⑤ 待播列表 + 底部计数（⑥ 空态内联）

    private func upcomingSection(rows: [CatalogItem], base: Int, queue: [CatalogItem]) -> some View {
        Section(header: Text("接下来播放"), footer: Text("共 \(rows.count) 首")) {
            if rows.isEmpty {
                Text("暂无待播歌曲")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .center)
            } else {
                ForEach(Array(rows.enumerated()), id: \.element.id) { offset, item in
                    queueRow(item, at: offset, base: base, count: rows.count, queue: queue)
                }
                .onDelete { offsets in
                    guard session.activeQueue == queue else { return }
                    for offset in offsets.sorted(by: >) { session.removeQueueItem(at: base + offset) }
                }
                .onMove { offsets, destination in
                    guard session.activeQueue == queue else { return }
                    var shifted = IndexSet()
                    offsets.forEach { shifted.insert($0 + base) }
                    session.reorderQueue(from: shifted, to: destination + base)
                }
            }
        }
    }

    private func queueRow(_ item: CatalogItem, at offset: Int, base: Int, count: Int, queue: [CatalogItem]) -> some View {
        let queueIndex = base + offset
        return Button {
            session.play(item, in: session.activeQueue)
        } label: {
            HStack(spacing: 12) {
                MusicArtwork(item: item, cachedFile: session.library.artworkLocation(for: item), size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(.body)
                    if !item.subtitle.isEmpty {
                        Text(item.subtitle).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel([item.title, item.subtitle].filter { !$0.isEmpty }.joined(separator: "，"))
        .accessibilityHint("播放这首歌曲")
        // 左扫移除/拖动重排的 VoiceOver 具名替代（拖动 alt：上移/下移逐位换行）。
        .accessibilityAction(named: "移除") { removeRow(at: queueIndex, queue: queue) }
        .accessibilityAction(named: "上移") { moveRow(offset: offset, by: -1, base: base, count: count, queue: queue) }
        .accessibilityAction(named: "下移") { moveRow(offset: offset, by: 1, base: base, count: count, queue: queue) }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                removeRow(at: queueIndex, queue: queue)
            } label: {
                Label("移除", systemImage: "trash")
            }
        }
    }

    /// 相邻行换位（VoiceOver 重排替代）：向下越行目标位按移除前坐标 +1。
    private func moveRow(offset: Int, by delta: Int, base: Int, count: Int, queue: [CatalogItem]) {
        let target = offset + delta
        guard (0..<count).contains(target), session.activeQueue == queue else { return }
        var shifted = IndexSet()
        shifted.insert(offset + base)
        session.reorderQueue(from: shifted, to: target + base + (delta > 0 ? 1 : 0))
    }

    private func removeRow(at index: Int, queue: [CatalogItem]) {
        guard session.activeQueue == queue else { return }
        session.removeQueueItem(at: index)
    }

    // MARK: ④ 清空队列

    private func clearSection(isEmpty: Bool) -> some View {
        Section {
            Button(role: .destructive) {
                session.clearQueue()
            } label: {
                Text("清空队列").frame(maxWidth: .infinity, minHeight: 44)
            }
            .disabled(isEmpty)
        }
    }
}

private struct MusicQueueCurrentRow: View {
    let item: CatalogItem
    let artworkFile: URL?
    let player: NativePlaybackEngine
    let isLoading: Bool
    @Environment(\.sizeCategory) private var size
    @State private var playbackState: PlaybackState?

    private var status: String {
        isLoading ? "正在载入" : PlaybackSnapshot(state: playbackState ?? player.state).accessibilityState
    }

    var body: some View {
        HStack(spacing: 12) {
            if !size.isAccessibilityCategory { MusicArtwork(item: item, cachedFile: artworkFile, size: 48) }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                if !item.subtitle.isEmpty {
                    Text(item.subtitle).font(.subheadline).foregroundStyle(.secondary)
                }
                Text(status).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel([item.title, item.subtitle].filter { !$0.isEmpty }.joined(separator: "，"))
        .accessibilityValue(status)
        .onReceive(player.$state.removeDuplicates()) { playbackState = $0 }
    }
}

#endif
