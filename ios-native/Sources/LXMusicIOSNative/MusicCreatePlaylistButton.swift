#if canImport(UIKit)
import SwiftUI

@MainActor
struct MusicCreatePlaylistButton: View {
    let store: MusicLibraryStore
    let item: CatalogItem?
    let created: (String) -> Void
    @State private var name = ""
    @State private var showingPrompt = false
    @State private var error: String?

    var body: some View {
        Button { showingPrompt = true } label: {
            Label("新建歌单", systemImage: "plus").frame(minHeight: 44, alignment: .leading)
        }
        .accessibilityHint(item == nil ? "输入歌单名称" : "新建歌单并添加这首歌曲")
        .background(MusicPlaylistNamePrompt(isPresented: $showingPrompt, name: $name) {
            do {
                let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
                try store.createPlaylist(named: title, adding: item)
                name = ""
                created(title)
            } catch { self.error = error.localizedDescription }
        })
        .musicPlaylistError($error)
    }
}

// iOS 15 的 SwiftUI alert 没有文本框，复用音源导入的系统对话框方式。
private struct MusicPlaylistNamePrompt: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    @Binding var name: String
    let submit: () -> Void

    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        guard isPresented, host.viewIfLoaded?.window != nil, host.presentedViewController == nil else { return }
        let alert = UIAlertController(title: "新建歌单", message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "歌单名称"
            field.accessibilityLabel = "歌单名称"
            field.text = name
        }
        let confirm = UIAlertAction(title: "创建", style: .default) { [weak host] _ in
            isPresented = false
            // 等输入框关闭后再呈现保存错误或关闭“添加到歌单”页。
            host?.dismiss(animated: true, completion: submit)
        }
        confirm.isEnabled = !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        alert.textFields?.first?.addAction(UIAction { [weak alert, weak confirm] _ in
            name = alert?.textFields?.first?.text ?? ""
            confirm?.isEnabled = !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }, for: .editingChanged)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in isPresented = false })
        alert.addAction(confirm)
        alert.preferredAction = confirm
        host.present(alert, animated: true)
    }
}
#endif
