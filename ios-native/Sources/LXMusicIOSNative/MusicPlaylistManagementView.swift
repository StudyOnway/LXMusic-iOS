#if canImport(UIKit)
import SwiftUI

/// 歌单管理页：本地歌单与资料库共用同一 MusicLibraryStore 数据源
/// （新建/删除/查看互通），是本地歌单的唯一管理入口。
@available(iOS 15, *)
@MainActor
struct MusicPlaylistManagementView: View {
    @EnvironmentObject private var session: MusicSession
    @ObservedObject var store: MusicLibraryStore

    var body: some View {
        List {
            Section("本地歌单") {
                if store.playlists.isEmpty {
                    Text("还没有本地歌单").font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(store.playlists) { playlist in
                    NavigationLink(destination: MusicLocalPlaylistDetailView(
                        store: store, playlistID: playlist.id,
                        playlistName: playlist.name, play: session.play(_:in:))) {
                        localPlaylistRow(playlist)
                    }
                    .accessibilityLabel(playlist.name)
                    .accessibilityValue("\(playlist.songs.count) 首歌曲")
                }
            }
            Section("在线歌单") {
                NavigationLink(destination: MusicPlaylistImportView(catalog: session.catalog, store: store)) {
                    Label("导入在线歌单", systemImage: "square.and.arrow.down.on.square")
                        .frame(minHeight: 44, alignment: .leading)
                }
                .accessibilityLabel("在线歌单")
                .accessibilityHint("粘贴 QQ 或网易云公开歌单分享链接，导入为本地歌单副本")
            }
            MusicCreatePlaylistButton(store: store, item: nil) { name in
                SystemAccessibilityAnnouncer().announce("已创建歌单：\(name)")
            }
        }
        .navigationTitle("歌单管理")
        .miniPlayerInset()
    }

    private func localPlaylistRow(_ playlist: MusicLibraryPlaylist) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "music.note.list").font(.title3).foregroundStyle(.secondary)
                .frame(width: 44, height: 44).accessibilityHidden(true)
            Text(playlist.name)
            Spacer()
            Text("\(playlist.songs.count) 首").font(.subheadline).foregroundStyle(.secondary)
        }.frame(minHeight: 44)
    }
}

/// 本地歌单歌曲页（歌单管理入口）：与资料库的本地歌单共用 MusicLibraryStore——
/// 播放/加入其他歌单/从本歌单移除/删除歌单全部走同一数据源，两侧互通。
@available(iOS 15, *)
@MainActor
struct MusicLocalPlaylistDetailView: View {
    @ObservedObject var store: MusicLibraryStore
    @EnvironmentObject private var session: MusicSession
    let playlistID: UUID
    let playlistName: String
    let play: (CatalogItem, [CatalogItem]) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.sizeCategory) private var size
    @Environment(\.scenePhase) private var scenePhase
    @State private var adding: CatalogItem?
    @State private var removing: CatalogItem?
    @State private var confirmDialog = false
    @State private var error: String?
    @AccessibilityFocusState private var focusedSong: String?
    @State private var returnFocus: String?
    @State private var availableFiles: Set<String>?
    @State private var checkedAudioFiles: [String: URL]?
    @State private var scanRevision = 0
    private struct FileScanRequest: Hashable {
        let audioFiles: [String: URL]
        let revision: Int
    }

    private var songs: [CatalogItem] {
        store.playlists.first { $0.id == playlistID }?.songs ?? []
    }

    var body: some View {
        let files = store.fileLocations
        let audioFiles = files.mapValues(\.audio)
        let availability = checkedAudioFiles == audioFiles ? availableFiles : nil
        let playable = songs.filter { !isMissing($0, availability: availability) }
        List {
            Button { session.playInOrder(playable) } label: {
                Label("顺序播放", systemImage: "play.fill")
                    .frame(minHeight: 44, alignment: .leading)
            }
            .disabled(playable.isEmpty)
            .accessibilityLabel("顺序播放歌单《\(playlistName)》")
            .accessibilityHint("从第一首开始，按歌单顺序播放")
            if songs.isEmpty { Text("暂无歌曲").font(.footnote).foregroundStyle(.secondary) }
            ForEach(songs) { item in songRow(item, files: files[item.id], availability: availability, playable: playable) }
            Button(role: .destructive) {
                returnFocus = "delete-playlist"
                removing = nil
                confirmDialog = true
            } label: {
                Label("删除歌单", systemImage: "trash").frame(minHeight: 44, alignment: .leading)
            }
            .accessibilityFocused($focusedSong, equals: "delete-playlist")
        }
        .task(id: FileScanRequest(audioFiles: audioFiles, revision: scanRevision)) {
            let scan = Task.detached(priority: .utility) { MusicLibraryFileLocations.availableAudio(in: files) }
            let available = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
            guard !Task.isCancelled else { return }
            availableFiles = available
            checkedAudioFiles = audioFiles
        }
        .onChange(of: scenePhase) { if $0 == .active { scanRevision += 1 } }
        .navigationTitle(playlistName)
        .sheet(item: $adding, onDismiss: { focusedSong = returnFocus }) { item in
            NavigationView {
                AddSongToPlaylistScreen(store: store, item: item)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { adding = nil } } }
            }.navigationViewStyle(.stack)
        }
        .confirmationDialog(removing == nil ? "删除歌单《\(playlistName)》？" : "从歌单移除《\(removing?.title ?? "")》？",
                            isPresented: $confirmDialog, titleVisibility: .visible) {
            Button(removing == nil ? "删除歌单" : "移除歌曲", role: .destructive) { performRemoval() }
            Button("取消", role: .cancel) {}
        } message: {
            Text(removing == nil ? "不会删除音频文件。" : "只从歌单移除，不删除音频文件。")
        }
        .onChange(of: confirmDialog) { presented in
            if !presented { focusedSong = returnFocus }
        }
        .musicPlaylistError($error)
        .miniPlayerInset()
    }

    private func isMissing(_ item: CatalogItem, availability: Set<String>?) -> Bool {
        item.key.hasPrefix("local:") && availability.map { !$0.contains(item.id) } == true
    }

    private func songRow(_ item: CatalogItem, files: MusicLibraryFileLocations?, availability: Set<String>?, playable: [CatalogItem]) -> some View {
        let missing = isMissing(item, availability: availability)
        let detail = [item.subtitle, item.key.hasPrefix("local:") ? "本地文件" : item.site.title, missing ? "文件不可用" : ""]
            .filter { !$0.isEmpty }.joined(separator: "，")
        return HStack(alignment: .top, spacing: 4) {
            Button { play(item, playable) } label: {
                HStack(spacing: 12) {
                    if !size.isAccessibilityCategory { MusicArtwork(item: item, cachedFile: files?.artwork, size: 44) }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).fixedSize(horizontal: false, vertical: true)
                        Text(detail).font(.subheadline).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .disabled(missing)
            .buttonStyle(.plain)
            .accessibilityLabel(item.title)
            .accessibilityValue(detail)
            .accessibilityHint("播放歌曲")
            .accessibilityFocused($focusedSong, equals: item.id)
            .contextMenu { songActions(item, fromMenu: false) }
            .accessibilityAction(named: "添加到歌单") { openAdding(item) }
            .accessibilityAction(named: "从歌单移除") { requestRemoval(item) }
            Menu { songActions(item, fromMenu: true) } label: {
                Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("更多选项：\(item.title)")
            .accessibilityFocused($focusedSong, equals: "menu:\(item.id)")
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func songActions(_ item: CatalogItem, fromMenu: Bool) -> some View {
        Button { openAdding(item, fromMenu: fromMenu) } label: {
            Label("添加到歌单", systemImage: "text.badge.plus")
        }
        Button(role: .destructive) { requestRemoval(item, fromMenu: fromMenu) } label: {
            Label("从歌单移除", systemImage: "minus.circle")
        }
    }

    private func openAdding(_ item: CatalogItem, fromMenu: Bool = false) {
        returnFocus = fromMenu ? "menu:\(item.id)" : item.id
        adding = item
    }

    private func requestRemoval(_ item: CatalogItem, fromMenu: Bool = false) {
        returnFocus = fromMenu ? "menu:\(item.id)" : item.id
        removing = item
        confirmDialog = true
    }

    private func performRemoval() {
        do {
            if let item = removing {
                let index = songs.firstIndex(where: { $0.id == item.id }) ?? 0
                try store.remove(item, from: playlistID)
                let remaining = songs
                returnFocus = remaining.isEmpty ? "delete-playlist" : remaining[min(index, remaining.count - 1)].id
                focusedSong = returnFocus
                SystemAccessibilityAnnouncer().announce("已从歌单移除：\(item.title)")
            } else {
                try store.deletePlaylist(playlistID)
                dismiss()
                SystemAccessibilityAnnouncer().announce("已删除歌单：\(playlistName)")
            }
        } catch { self.error = error.localizedDescription }
    }
}

/// 本模块歌单页共用的错误弹窗（文案经弹窗展示，VoiceOver 另行播报正文）。
@available(iOS 15, *)
extension View {
    func musicPlaylistError(_ message: Binding<String?>) -> some View {
        alert("操作失败", isPresented: Binding(get: { message.wrappedValue != nil }, set: {
            if !$0 { message.wrappedValue = nil }
        })) { Button("好", role: .cancel) {} } message: { Text(message.wrappedValue ?? "") }
        .onChange(of: message.wrappedValue) { failure in
            guard let failure else { return }
            SystemAccessibilityAnnouncer().announce("操作失败：\(failure)")
        }
    }
}
#endif
