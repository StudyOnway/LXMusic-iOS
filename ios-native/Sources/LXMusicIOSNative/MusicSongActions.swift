#if canImport(UIKit)
import SwiftUI

/// 所有歌曲列表共用动作和弹层；局部 sheet 保留歌单、专辑页及返回焦点。
@available(iOS 15, *)
@MainActor
private struct MusicSongActions: ViewModifier {
    @EnvironmentObject private var session: MusicSession
    @ObservedObject var library: MusicLibraryStore
    let item: CatalogItem
    let play: () -> Void
    var removeFromPlaylist: (() -> Void)?
    var didRemove: (() -> Void)?
    @State private var panel: MusicPanel?
    @State private var confirmRemoval = false
    @State private var failure: String?
    @AccessibilityFocusState private var focused: Bool

    private var inLibrary: Bool { library.contains(item) }

    func body(content: Content) -> some View {
        content
            .accessibilityFocused($focused)
            .accessibilityAction(named: Text(MusicSongRowAction.shareSong.title)) { share() }
            .accessibilityAction(named: Text(MusicSongRowAction.addToPlaylist.title)) { panel = .add(item) }
            .accessibilityAction(named: Text(MusicSongRowAction.lyrics.title)) { showLyrics() }
            .modifier(LibraryAction(inLibrary: inLibrary, isLocal: item.key.hasPrefix("local:"),
                                    add: { session.download(item) }, remove: { confirmRemoval = true }))
            .contextMenu {
                Button("分享歌曲") { share() }
                Button("添加到歌单") { panel = .add(item) }
                Button("歌词") { showLyrics() }
                if inLibrary {
                    Button("从资料库中移除", role: .destructive) { confirmRemoval = true }
                } else if !item.key.hasPrefix("local:") {
                    Button("添加到资料库") { session.download(item) }
                }
                if let removeFromPlaylist {
                    Button("从歌单移除", role: .destructive, action: removeFromPlaylist)
                }
            }
            .sheet(item: $panel, onDismiss: { focused = true }) { panel in
                NavigationView {
                    Group {
                        switch panel {
                        case .shareFile(let url): MusicAudioFileShare(url: url)
                        case .add: AddSongToPlaylistScreen(store: library, item: item)
                        case .player: PlayerScreen(session: session, player: session.player, opensWithLyrics: true)
                        default: EmptyView()
                        }
                    }
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { self.panel = nil } } }
                }.navigationViewStyle(.stack)
            }
            .confirmationDialog("从资料库移除《\(item.title)》？", isPresented: $confirmRemoval, titleVisibility: .visible) {
                Button("从资料库中移除", role: .destructive) { remove() }
                Button("取消", role: .cancel) { focused = true }
            } message: { Text("将移除本机音频、封面和歌词；本地导入的歌曲也会从歌单中移除，需重新导入才能播放。") }
            .musicPlaylistError($failure)
    }

    private func share() {
        if item.key.hasPrefix("local:"), let url = library.localURL(for: item) { panel = .shareFile(url) }
        else { session.shareSong(item) }
    }

    private func showLyrics() {
        if session.pending?.id != item.id, session.playing?.id != item.id { play() }
        panel = .player(showLyrics: true)
    }

    private func remove() {
        do {
            try library.removeSong(item)
            didRemove?()
            SystemAccessibilityAnnouncer().announce("已从资料库移除：\(item.title)")
        } catch { failure = error.localizedDescription }
    }
}

@available(iOS 15, *)
private struct LibraryAction: ViewModifier {
    let inLibrary: Bool
    let isLocal: Bool
    let add: () -> Void
    let remove: () -> Void
    @ViewBuilder func body(content: Content) -> some View {
        if inLibrary { content.accessibilityAction(named: "从资料库中移除", remove) }
        else if !isLocal { content.accessibilityAction(named: Text(MusicSongRowAction.download.title), add) }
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
