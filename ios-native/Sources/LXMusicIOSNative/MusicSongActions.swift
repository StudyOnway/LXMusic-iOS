#if canImport(UIKit)
import SwiftUI

/// 所有歌曲列表共用动作和弹层；局部 sheet 保留歌单、专辑页及返回焦点。
@available(iOS 15, *)
@MainActor
private struct MusicSongActions: ViewModifier {
    @EnvironmentObject private var session: MusicSession
    @EnvironmentObject private var preferences: MusicPreferences
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var library: MusicLibraryStore
    let item: CatalogItem
    let play: () -> Void
    var removeFromPlaylist: (() -> Void)?
    var didRemove: (() -> Void)?
    @State private var panel: MusicPanel?
    @State private var browsedLyric: LyricsEntry?
    @State private var confirmRemoval = false
    @State private var failure: String?
    @State private var fileAvailable = true
    @AccessibilityFocusState private var focused: Bool

    private var inLibrary: Bool { library.contains(item) }
    private var downloadTitle: String? {
        library.downloadTitle(for: item, quality: preferences.downloadQuality, fileAvailable: fileAvailable)
    }

    func body(content: Content) -> some View {
        content
            .accessibilityFocused($focused)
            .accessibilityAction(named: Text(MusicSongRowAction.information.title)) { panel = .songInfo(item) }
            .accessibilityAction(named: Text(MusicSongRowAction.shareSong.title)) { share() }
            .accessibilityAction(named: Text(MusicSongRowAction.addToPlaylist.title)) { panel = .add(item) }
            .accessibilityAction(named: Text(MusicSongRowAction.lyrics.title)) { showLyrics() }
            .modifier(LibraryAction(inLibrary: inLibrary, downloadTitle: downloadTitle,
                                    add: { session.download(item) }, remove: { confirmRemoval = true }))
            .contextMenu {
                Button(MusicSongRowAction.information.title) { panel = .songInfo(item) }
                Button("分享歌曲") { share() }
                Button("添加到歌单") { panel = .add(item) }
                Button("歌词") { showLyrics() }
                if inLibrary {
                    Button("从资料库中移除", role: .destructive) { confirmRemoval = true }
                }
                if let downloadTitle { Button(downloadTitle) { session.download(item) } }
                if let removeFromPlaylist {
                    Button("从歌单移除", role: .destructive, action: removeFromPlaylist)
                }
            }
            .sheet(item: $panel, onDismiss: { focused = true }) { panel in
                NavigationView {
                    Group {
                        switch panel {
                        case .songInfo(let item): MusicSongInformationScreen(item: item)
                        case .shareFile(let url): MusicAudioFileShare(url: url)
                        case .add: AddSongToPlaylistScreen(store: library, item: item)
                        default: EmptyView()
                        }
                    }
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { self.panel = nil } } }
                }.navigationViewStyle(.stack)
            }
            .fullScreenCover(item: $browsedLyric, onDismiss: { focused = true }) { entry in
                NavigationView {
                    LyricsSheet(session: session, player: session.player, entry: entry)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("关闭") { browsedLyric = nil } }
                        }
                }.navigationViewStyle(.stack)
            }
            .confirmationDialog("从资料库移除《\(item.title)》？", isPresented: $confirmRemoval, titleVisibility: .visible) {
                Button("从资料库中移除", role: .destructive) { remove() }
                Button("取消", role: .cancel) { focused = true }
            } message: { Text("将移除本机音频、封面和歌词；本地导入的歌曲也会从歌单中移除，需重新导入才能播放。") }
            .musicPlaylistError($failure)
            .task(id: "\(library.audioLocation(for: item)?.path ?? ""):\(scenePhase)") {
                guard scenePhase == .active, let url = library.audioLocation(for: item) else { return }
                let available = await Task.detached(priority: .utility) {
                    (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                }.value
                guard !Task.isCancelled else { return }
                fileAvailable = available
            }
    }

    private func share() {
        if item.key.hasPrefix("local:"), let url = library.localURL(for: item) { panel = .shareFile(url) }
        else { session.shareSong(item) }
    }

    private func showLyrics() {
        browsedLyric = LyricsEntry(item: item, pendingID: session.pending?.id, playingID: session.playing?.id)
    }

    private func remove() {
        do {
            guard !session.albums.downloads.isBusy(itemIDs: [item.id]) else {
                throw MusicScriptError("歌曲正在添加，请完成或取消下载后再移除。")
            }
            try library.removeSong(item)
            didRemove?()
            SystemAccessibilityAnnouncer().announce("已从资料库移除：\(item.title)")
        } catch { failure = error.localizedDescription }
    }
}

@available(iOS 15, *)
private struct LibraryAction: ViewModifier {
    let inLibrary: Bool
    let downloadTitle: String?
    let add: () -> Void
    let remove: () -> Void
    @ViewBuilder func body(content: Content) -> some View {
        if inLibrary, let downloadTitle {
            content.accessibilityAction(named: "从资料库中移除", remove)
                .accessibilityAction(named: Text(downloadTitle), add)
        }
        else if inLibrary { content.accessibilityAction(named: "从资料库中移除", remove) }
        else if let downloadTitle { content.accessibilityAction(named: Text(downloadTitle), add) }
        else { content }
    }
}

@available(iOS 15, *)
extension View {
    func musicSongActions(_ item: CatalogItem, library: MusicLibraryStore,
                          play: @escaping () -> Void, removeFromPlaylist: (() -> Void)? = nil,
                          didRemove: (() -> Void)? = nil) -> some View {
        modifier(MusicSongActions(library: library, item: item, play: play,
                                  removeFromPlaylist: removeFromPlaylist, didRemove: didRemove))
    }
}
#endif
