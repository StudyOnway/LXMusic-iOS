#if canImport(SwiftUI) && os(iOS)
import SwiftUI
import UniformTypeIdentifiers

@MainActor struct MusicScriptManagerView: View {
    @ObservedObject var store: MusicScriptStore
    @State private var link = ""
    @State private var showLinkPrompt = false
    @State private var picking = false
    @State private var review: MusicScript?
    @State private var makeDefault = false
    @State private var showingCheck = false
    @State private var removal: MusicScript?
    @State private var message: String?
    @State private var work: Task<Void, Never>?

    /// 显示顺序 = 换源优先级：启用源按池序在前（新启用的源在池尾），未启用源按导入序随后。
    private var displayScripts: [MusicScript] {
        let enabled = Set(store.enabledIDs)
        return store.enabledScripts + store.scripts.filter { !enabled.contains($0.id) }
    }

    var body: some View {
        Form {
            Section(header: Text("已导入音源")) {
                if store.scripts.isEmpty { Text("暂无音源，请从右上角更多菜单导入。") }
                ForEach(displayScripts) { row($0) }
            }
            if let error = store.loadError { Text(error) }
            if let message { Text(message).accessibilityLabel("错误：\(message)") }
            if work != nil { ProgressView("正在处理音源") }
        }
        .disabled(work != nil)
        .navigationTitle("音源管理")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu("更多") {
                    Menu("导入音源") {
                        Button("从链接导入") { makeDefault = false; showLinkPrompt = true }
                        Button("选择脚本文件") { makeDefault = false; picking = true }
                    }
                    Button("音源检测") { showingCheck = true }.disabled(store.scripts.isEmpty)
                }.disabled(work != nil)
            }
        }
        .background(ScriptLinkPrompt(isPresented: $showLinkPrompt, initial: link) { submitted in
            link = submitted
            run {
                let script = try await store.preview(link: submitted)
                try Task.checkCancellation()
                review = script
            }
        })
        .background(NavigationLink(isActive: Binding(get: { review != nil }, set: { if !$0 { review = nil } })) {
            if let review { ScriptPreview(store: store, script: review, makeDefault: makeDefault) }
        } label: { EmptyView() }.accessibilityHidden(true))
        .sheet(isPresented: $showingCheck) {
            NavigationView { MusicSourceCheckView(store: store) }.navigationViewStyle(.stack)
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): run {
                let script = try await store.preview(document: url)
                try Task.checkCancellation()
                review = script
            }
            case .failure(let error as CocoaError) where error.code == .userCancelled: break
            case .failure(let error): report(error)
            }
        }
        .alert(item: $removal) { script in
            Alert(title: Text("删除 \(script.name)？"), message: Text("删除后需重新导入。"),
                  primaryButton: .destructive(Text("删除")) {
                      run {
                          try store.remove(script.id)
                          announce("音源已删除")
                      }
                  },
                  secondaryButton: .cancel(Text("取消")))
        }
        .onDisappear { work?.cancel() }
    }

    @ViewBuilder private func row(_ script: MusicScript) -> some View {
        if store.enabledIDs.contains(script.id) {
            enabledRow(script)
        } else {
            Button { select(script) } label: { rowInfo(script, enabled: false) }
                .buttonStyle(.plain)
                .accessibilityHint("预览并启用为默认音源")
                .contextMenu {
                    Button("启用") { makeDefault = false; review = script }
                    Button("删除", role: .destructive) { removal = script }
                }
                .accessibilityAction(named: Text("启用")) { makeDefault = false; review = script }
                .accessibilityAction(named: Text("删除")) { removal = script }
        }
    }

    private func enabledRow(_ script: MusicScript) -> some View {
        let poolIndex = store.enabledIDs.firstIndex(of: script.id) ?? 0
        return moveActions(for: script, canUp: poolIndex > 0, canDown: poolIndex + 1 < store.enabledIDs.count, on:
            Button { select(script) } label: { rowInfo(script, enabled: true) }
                .buttonStyle(.plain)
                .accessibilityHint("设为默认音源并移到首位")
                .accessibilityAddTraits(poolIndex == 0 ? .isSelected : [])
                .contextMenu {
                    Button("设为默认音源") { select(script) }
                    Button("停用") { disable(script) }
                    if poolIndex > 0 { Button("上移") { move(script, offset: -1) } }
                    if poolIndex + 1 < store.enabledIDs.count { Button("下移") { move(script, offset: 1) } }
                    Button("删除", role: .destructive) { removal = script }
                }
                .accessibilityAction(named: Text("停用")) { disable(script) }
        )
        .accessibilityAction(named: Text("删除")) { removal = script }
        .accessibilityAction(named: Text("设为默认音源")) { select(script) }
    }

    /// 池首/池尾源不挂不可用的移动自定义操作；菜单与自定义操作同名（停用/上移/下移/删除）。
    @ViewBuilder private func moveActions(for script: MusicScript, canUp: Bool, canDown: Bool, on base: some View) -> some View {
        if canUp, canDown {
            base.accessibilityAction(named: Text("上移")) { move(script, offset: -1) }
                .accessibilityAction(named: Text("下移")) { move(script, offset: 1) }
        } else if canUp {
            base.accessibilityAction(named: Text("上移")) { move(script, offset: -1) }
        } else if canDown {
            base.accessibilityAction(named: Text("下移")) { move(script, offset: 1) }
        } else {
            base
        }
    }

    private func rowInfo(_ script: MusicScript, enabled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(script.name).font(.headline)
                // 默认音源 = 启用池首项（派生自 enabledIDs，排序变化即随 store 发布即时更新徽标）。
                if enabled, store.enabledIDs.first == script.id {
                    Text("默认").font(.caption2).foregroundColor(.accentColor)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                }
            }
            if !script.version.isEmpty { Text("版本：\(script.version)").font(.subheadline) }
            Text(enabled ? "已启用" : "已停用").font(.subheadline).foregroundColor(.secondary)
        }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
    }

    private func select(_ script: MusicScript) {
        if store.enabledIDs.contains(script.id) {
            run { try store.setDefault(script.id); announce("默认音源：\(script.name)") }
        } else {
            makeDefault = true
            review = script
        }
    }

    /// 停用：若停用的是最近播放使用的源，切换/停止结果由 MusicSession 联动播报（可能与本播报叠加）。
    private func disable(_ script: MusicScript) {
        run {
            try store.disable(script.id)
            announce("已停用：\(script.name)")
        }
    }

    private func move(_ script: MusicScript, offset: Int) {
        run {
            if offset < 0 { try store.moveUp(script.id); announce("已上移：\(script.name)") }
            else { try store.moveDown(script.id); announce("已下移：\(script.name)") }
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        message = nil
        work = Task { @MainActor in
            defer { work = nil }
            do { try await operation() }
            catch { if !Task.isCancelled && !(error is CancellationError) { report(error) } }
        }
    }

    private func report(_ error: Error) { message = error.localizedDescription; announce(error.localizedDescription) }
    private func announce(_ text: String) { UIAccessibility.post(notification: .announcement, argument: text) }
}

/// SwiftUI text fields in alerts require iOS 16. Use the system text-entry alert on iOS 15 as well.
private struct ScriptLinkPrompt: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let initial: String
    let submit: (String) -> Void

    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        guard isPresented, host.viewIfLoaded?.window != nil, host.presentedViewController == nil else { return }
        let alert = UIAlertController(title: "从链接导入音源", message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "粘贴音源链接"
            field.accessibilityLabel = "音源链接"
            field.keyboardType = .URL
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.text = initial
        }
        let confirm = UIAlertAction(title: "确定", style: .default) { [weak alert] _ in
            isPresented = false
            if let text = alert?.textFields?.first?.text { submit(text) }
        }
        confirm.isEnabled = !initial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        alert.textFields?.first?.addAction(UIAction { [weak alert, weak confirm] _ in
            let link = alert?.textFields?.first?.text ?? ""
            confirm?.isEnabled = !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }, for: .editingChanged)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in isPresented = false })
        alert.addAction(confirm)
        alert.preferredAction = confirm
        host.present(alert, animated: true)
    }
}

struct ScriptPreview: View {
    @ObservedObject var store: MusicScriptStore
    let script: MusicScript
    var makeDefault = false
    @Environment(\.dismiss) private var dismiss
    @State private var enabling = false
    @State private var failure: String?
    private var installed: Bool { store.scripts.contains { $0.id == script.id } }

    var body: some View {
        Form {
            Section {
                Text(script.name).font(.headline).accessibilityAddTraits(.isHeader)
                if !script.author.isEmpty { Text("作者：\(script.author)") }
                if !script.version.isEmpty { Text("版本：\(script.version)") }
                if !script.summary.isEmpty { Text(script.summary) }
                Text("来源：\(script.origin)")
            }
            Section("启用权限") {
                Text("启用后脚本能联网并获取所选歌曲的信息。仅启用你信任的脚本。")
                Button(makeDefault ? "启用并设为默认音源" : installed ? "启用音源" : "确定导入并启用") { enabling = true }
                    .disabled(enabling)
                if enabling { ProgressView("正在启用音源") }
                if let failure { Text(failure) }
            }
        }.navigationTitle("音源预览").navigationBarTitleDisplayMode(.inline)
            .task(id: enabling) {
                guard enabling else { return }
                failure = nil
                do {
                    try await store.enable(script, makeDefault: makeDefault)
                    dismiss()
                    SystemAccessibilityAnnouncer().announce(makeDefault ? "默认音源：\(script.name)" : "已启用：\(script.name)")
                } catch {
                    if !Task.isCancelled {
                        failure = error.localizedDescription
                        SystemAccessibilityAnnouncer().announce(error.localizedDescription)
                    }
                }
                enabling = false
            }
    }
}
#endif
