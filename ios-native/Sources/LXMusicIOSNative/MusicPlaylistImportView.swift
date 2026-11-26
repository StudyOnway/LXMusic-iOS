#if canImport(UIKit)
import SwiftUI

/// 在线歌单导入页（T7，FR-025）：粘贴 QQ/网易云公开歌单链接或口令 → 确认导入 →
/// 进度/结果呈现；完成后本地歌单列表出现同名副本（BR-005，免登录公开歌单）。
@available(iOS 15, *)
@MainActor
struct MusicPlaylistImportView: View {
    @StateObject private var model: MusicPlaylistImportModel

    init(catalog: NativeCatalog, store: MusicLibraryStore) {
        _model = StateObject(wrappedValue: MusicPlaylistImportModel(catalog: catalog, store: store))
    }

    var body: some View {
        List {
            Section("粘贴链接") {
                TextField("QQ/网易云歌单链接或口令", text: $model.linkText)
                    .accessibilityLabel("歌单分享链接")
                    .accessibilityHint("粘贴 QQ 音乐或网易云音乐的公开歌单分享链接或口令")
                    .disabled(model.importing)
                Text("支持 QQ 音乐、网易云音乐公开歌单；导入后生成本地歌单副本。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                if model.importing {
                    importingControls
                } else {
                    importButton
                }
            } footer: {
                if case let .done(message) = model.phase { Text(message).foregroundStyle(.primary) }
                if case let .failed(message) = model.phase { Text(message).foregroundStyle(.secondary) }
                if case .cancelled = model.phase { Text("已取消导入").foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("在线歌单")
        .onChange(of: model.phase) { phase in announce(phase) }
        .miniPlayerInset()
    }

    private var importButton: some View {
        Button {
            model.startImport()
        } label: {
            Label("确认导入", systemImage: "square.and.arrow.down").frame(minHeight: 44, alignment: .leading)
        }
        .disabled(trimmed.isEmpty)
        .accessibilityAction(named: "克隆到本地") { if !trimmed.isEmpty { model.startImport() } }
        .accessibilityHint("开始拉取歌单曲目，生成本地歌单副本")
    }

    private var importingControls: some View {
        Group {
            HStack(spacing: 12) {
                ProgressView()
                Text(progressText).foregroundStyle(.secondary)
            }.frame(minHeight: 44, alignment: .leading)
                .accessibilityElement(children: .combine)
            Button(role: .destructive) {
                model.cancel()
            } label: {
                Label("取消导入", systemImage: "xmark.circle").frame(minHeight: 44, alignment: .leading)
            }.accessibilityHint("停止导入，已获取的曲目不会保存")
        }
    }

    private var trimmed: String { model.linkText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var progressText: String {
        switch model.totalCount {
        case .some(let total): return "已获取 \(model.importedCount) 首，共 \(total) 首"
        case nil: return "正在获取歌单…"
        }
    }

    /// 错误/完成提示走既有 announce 链路（结果正文与播报同源）。
    private func announce(_ phase: MusicPlaylistImportPhase) {
        switch phase {
        case .done(let message): SystemAccessibilityAnnouncer().announce(message)
        case .failed(let message): SystemAccessibilityAnnouncer().announce("导入失败：\(message)")
        case .cancelled: SystemAccessibilityAnnouncer().announce("已取消导入")
        default: break
        }
    }
}
#endif
