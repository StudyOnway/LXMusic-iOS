#if canImport(UIKit) && canImport(SwiftUI)
import SwiftUI
import UniformTypeIdentifiers

@available(iOS 15, *)
@MainActor
struct MusicLibraryScreen: View {
    @ObservedObject var store: MusicLibraryStore
    @Environment(\.sizeCategory) private var size
    // 专辑分区（T11）：MusicAlbumStore 挂在 session 上，经环境对象取用。
    @EnvironmentObject private var session: MusicSession
    let play: (CatalogItem, [CatalogItem]) -> Void
    @State private var showPicker = false
    @State private var importing = false
    @State private var status = ""
    @State private var error: String?

    var body: some View {
        List {
            if let message = store.loadError {
                Section {
                    Text(message)
                    Button("重新读取资料库") { store.reload() }
                }
            } else {
                MusicLibraryAlbumsSection(store: store, albums: session.albums, play: play)
                Section("离线音乐") {
                    collectionLink(.downloads, count: store.downloaded.count)
                    collectionLink(.imports, count: store.imported.count)
                    Button { showPicker = true } label: {
                        Label("从文件导入音频", systemImage: "square.and.arrow.down")
                    }
                    .disabled(importing)
                    if importing { ProgressView("正在导入音频") }
                    else if !status.isEmpty { Text(status).foregroundColor(.secondary) }
                }

                Section {
                    NavigationLink(destination: MusicPlaylistManagementView(store: store)) {
                        AdaptiveActionStack(spacing: 8) {
                            Label("歌单", systemImage: "music.note.list")
                            if !size.isAccessibilityCategory { Spacer() }
                            Text("\(store.playlists.count) 个").foregroundColor(.secondary)
                        }
                    }
                    .accessibilityLabel("歌单")
                    .accessibilityValue("\(store.playlists.count) 个歌单")
                    .accessibilityHint("查看歌单列表")
                }
                MusicCreatePlaylistButton(store: store, item: nil) { name in
                    SystemAccessibilityAnnouncer().announce("已创建歌单：\(name)")
                }
            }
        }
        .navigationTitle("资料库")
        .fileImporter(isPresented: $showPicker, allowedContentTypes: [.audio]) { result in
            switch result {
            case .success(let url):
                importing = true
                status = ""
                Task {
                    defer { importing = false }
                    do {
                        status = try await store.importAudio(url).message
                        SystemAccessibilityAnnouncer().announce(status)
                    } catch {
                        self.error = error.localizedDescription
                        SystemAccessibilityAnnouncer().announce("导入失败：\(error.localizedDescription)")
                    }
                }
            case .failure(let failure):
                if (failure as? CocoaError)?.code != .userCancelled,
                   (failure as? URLError)?.code != .cancelled { error = failure.localizedDescription }
            }
        }
        .musicLibraryError($error)
        .miniPlayerInset()
    }

    private func collectionLink(_ collection: MusicLibraryCollection, count: Int) -> some View {
        NavigationLink(destination: MusicLibrarySongs(store: store, collection: collection, play: play)) {
            AdaptiveActionStack(spacing: 8) {
                Label(collection.title, systemImage: collection.symbol)
                if !size.isAccessibilityCategory { Spacer() }
                Text("\(count) 首").foregroundColor(.secondary)
            }
        }
        .accessibilityLabel(collection.title)
        .accessibilityValue("\(count) 首歌曲")
    }
}

private enum MusicLibraryCollection {
    case downloads, imports

    var title: String {
        switch self {
        case .downloads: "已下载"
        case .imports: "本地导入"
        }
    }

    var symbol: String {
        switch self {
        case .downloads: "arrow.down.circle"
        case .imports: "folder"
        }
    }
}

@available(iOS 15, *)
@MainActor
private struct MusicLibrarySongs: View {
    @ObservedObject var store: MusicLibraryStore
    @EnvironmentObject private var preferences: MusicPreferences
    @Environment(\.sizeCategory) private var size
    @Environment(\.scenePhase) private var scenePhase
    let collection: MusicLibraryCollection
    let play: (CatalogItem, [CatalogItem]) -> Void
    @State private var adding: CatalogItem?
    @AccessibilityFocusState private var focusedSong: String?
    @State private var returnToSong: String?
    @State private var availableFiles: Set<String>?
    @State private var checkedAudioFiles: [String: URL]?
    @State private var scanRevision = 0
    private struct FileScanRequest: Hashable {
        let audioFiles: [String: URL]
        let revision: Int
    }

    private var songs: [CatalogItem] {
        switch collection {
        case .downloads: store.downloaded
        case .imports: store.imported
        }
    }

    var body: some View {
        let files = store.fileLocations
        let audioFiles = files.mapValues(\.audio)
        let availability = checkedAudioFiles == audioFiles ? availableFiles : nil
        List {
            Section {
                let items = songs
                if items.isEmpty { Text("暂无歌曲").foregroundColor(.secondary) }
                ForEach(items) { item in songRow(item, files: files[item.id], availability: availability) }
            }
        }
        .listStyle(.plain)
        .task(id: FileScanRequest(audioFiles: audioFiles, revision: scanRevision)) {
            let scan = Task.detached(priority: .utility) {
                MusicLibraryFileLocations.availableAudio(in: files)
            }
            let available = await withTaskCancellationHandler {
                await scan.value
            } onCancel: { scan.cancel() }
            guard !Task.isCancelled else { return }
            availableFiles = available
            checkedAudioFiles = audioFiles
        }
        .onChange(of: scenePhase) { if $0 == .active { scanRevision += 1 } }
        .navigationTitle(collection.title)
        .sheet(item: $adding, onDismiss: { focusedSong = returnToSong }) { item in
            NavigationView {
                AddSongToPlaylistScreen(store: store, item: item)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { adding = nil } } }
            }
            .navigationViewStyle(.stack)
        }
        .miniPlayerInset()
    }

    private func isMissing(_ item: CatalogItem, availability: Set<String>?) -> Bool {
        return availability.map { !$0.contains(item.id) } ?? false
    }

    private func songRow(_ item: CatalogItem, files: MusicLibraryFileLocations?, availability: Set<String>?) -> some View {
        let missing = isMissing(item, availability: availability)
        // 格式徽标取存储文件名后缀：MusicLibraryAudio.File.name 恒以魔数嗅探出的格式结尾。
        let format = files?.audio.pathExtension.uppercased()
        let detail = [item.subtitle, item.key.hasPrefix("local:") ? "本地文件" : item.site.title, missing ? "文件不可用" : ""]
            .filter { !$0.isEmpty }.joined(separator: "，")
        let label = HStack(alignment: .top, spacing: 12) {
            if !size.isAccessibilityCategory {
                MusicArtwork(item: item, cachedFile: files?.artwork, size: 48)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                Text([detail, format].compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if preferences.showAlbum && !item.album.isEmpty { Text(item.album).font(.caption).foregroundStyle(.secondary) }
                if preferences.showDuration, let duration = item.fields["interval"] { Text(duration).font(.caption).foregroundStyle(.secondary) }
            }
        }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        let row = Group {
            if missing { label.accessibilityElement(children: .combine) }
            else {
                Button { play(item, songs.filter { !isMissing($0, availability: availability) }) } label: { label }
                    .buttonStyle(.plain)
                    .accessibilityLabel(format.map { "\(item.title)，\($0)" } ?? item.title)
                    .accessibilityValue(detail).accessibilityHint("播放歌曲")
            }
        }
        .accessibilityFocused($focusedSong, equals: item.id)
        .contextMenu { songActions(item, fromMenu: false) }
        .accessibilityAction(named: "添加到歌单") { openAdding(item) }
        return HStack(alignment: .top, spacing: 4) {
            row
            Menu { songActions(item, fromMenu: true) } label: {
                Image(systemName: "ellipsis")
                    .frame(minWidth: 44, minHeight: 44)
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
    }

    private func openAdding(_ item: CatalogItem, fromMenu: Bool = false) {
        returnToSong = fromMenu ? "menu:\(item.id)" : item.id
        adding = item
    }

}

@available(iOS 15, *)
@MainActor
struct AddSongToPlaylistScreen: View {
    @ObservedObject var store: MusicLibraryStore
    let item: CatalogItem
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    var body: some View {
        List {
            Section(header: Text(item.title)) {
                if store.playlists.isEmpty { Text("还没有本地歌单").foregroundColor(.secondary) }
                ForEach(store.playlists) { playlist in
                    let contains = playlist.songs.contains { $0.id == item.id }
                    Button {
                        do {
                            try store.add(item, to: playlist.id)
                            didAdd(to: playlist.name)
                        } catch { self.error = error.localizedDescription }
                    } label: {
                        HStack {
                            Text(playlist.name)
                            if contains { Spacer(); Label("已添加", systemImage: "checkmark") }
                        }
                    }
                    .disabled(contains)
                }
            }
            MusicCreatePlaylistButton(store: store, item: item, created: didAdd)
        }
        .navigationTitle("添加到歌单")
        .musicLibraryError($error)
        .miniPlayerInset()
    }

    private func didAdd(to name: String) {
        dismiss()
        SystemAccessibilityAnnouncer().announce("已添加到歌单：\(name)")
    }
}

@available(iOS 15, *)
private extension View {
    func musicLibraryError(_ message: Binding<String?>) -> some View {
        alert("资料库操作失败", isPresented: Binding(get: { message.wrappedValue != nil }, set: {
            if !$0 { message.wrappedValue = nil }
        })) { Button("好", role: .cancel) {} } message: { Text(message.wrappedValue ?? "") }
        // Alert 只移焦不播报正文，VoiceOver 需要显式公告错误内容。
        .onChange(of: message.wrappedValue) { failure in
            guard let failure else { return }
            SystemAccessibilityAnnouncer().announce("资料库操作失败：\(failure)")
        }
    }
}
#endif
