#if canImport(SwiftUI) && os(iOS)
import SwiftUI

struct MusicSourceCheckView: View {
    @ObservedObject var store: MusicScriptStore
    @StateObject private var check = MusicSourceCheck()
    @Environment(\.dismiss) private var dismiss
    @State private var keyword = ""
    @State private var includeDisabled = false
    @State private var work: Task<Void, Never>?

    var body: some View {
        Form {
            Section("检测设置") {
                TextField("检索词", text: $keyword).submitLabel(.done)
                    .accessibilityLabel("用于音源检测的检索词")
                Toggle("包含已停用音源", isOn: $includeDisabled)
                Text("使用每站第一首搜索结果验证基础音质，每秒最多一次检测请求。只有全部有效测试失败且没有未确定结果才停用。")
                    .font(.footnote).foregroundStyle(.secondary)
                if includeDisabled {
                    Text("检测会运行已停用的脚本并允许联网；通过后仍保持停用。仅检测你信任的脚本。")
                        .font(.footnote)
                }
            }.disabled(check.running)
            Section {
                if check.running {
                    ProgressView(check.progress)
                    Button("取消检测", role: .cancel) { work?.cancel() }
                } else {
                    Button(check.results.isEmpty ? "开始检测" : "重新检测") {
                        work = Task { await check.run(store: store, keyword: keyword, includeDisabled: includeDisabled) }
                    }.disabled(keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if !check.progress.isEmpty { Text(check.progress) }
                }
            }
            ForEach(check.results) { result in
                Section(result.script.name) {
                    if result.disabled { Text("已自动停用").font(.headline) }
                    if !result.message.isEmpty { Text(result.message) }
                    ForEach(result.sites) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(item.site.title)：\(item.verdict.title)").font(.headline)
                            if !item.song.isEmpty { Text(item.song) }
                            Text(item.detail).font(.footnote).foregroundStyle(.secondary)
                        }.accessibilityElement(children: .combine)
                    }
                }
            }
        }
        .navigationTitle("音源检测")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { work?.cancel(); dismiss() }
            }
        }
        .onChange(of: check.running) { running in
            if !running { SystemAccessibilityAnnouncer().announce(check.progress) }
        }
        .onDisappear { work?.cancel() }
    }
}
#endif
