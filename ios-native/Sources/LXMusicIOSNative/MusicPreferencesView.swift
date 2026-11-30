#if os(iOS) && canImport(SwiftUI)
import SwiftUI

@MainActor struct MusicPreferencesView: View {
    @EnvironmentObject var session: MusicSession
    @ObservedObject var preferences: MusicPreferences
    @AppStorage("music.defaultSite") private var defaultSite = MusicStation.aggregate.rawValue
    @AppStorage("music.showArtwork") private var showArtwork = true
    @AppStorage("music.playMode") private var playMode = "list"
    @State private var confirmingClearHistory = false
    @State private var confirmingClearURLCache = false

    private var crossfadeDurationText: String {
        "\(preferences.crossfadeDuration.formatted(.number.precision(.fractionLength(1)))) 秒"
    }

    var body: some View {
        Form {
            Section("播放") {
                Picker("播放模式", selection: Binding(get: { playMode }, set: { value in
                    if let mode = MusicPlayMode(rawValue: value) { session.setPlayMode(mode) }
                })) {
                    Text("顺序").tag("list")
                    Text("列表循环").tag("listLoop")
                    Text("单曲循环").tag("singleLoop")
                    Text("随机").tag("random")
                    Text("播完停止").tag("none")
                }
                Toggle("自然过渡", isOn: $preferences.naturalTransition)
                Toggle("跳过首尾静音", isOn: $preferences.skipSilence)
                Toggle("淡入淡出", isOn: $preferences.crossfade)
                if preferences.crossfade {
                    VStack(alignment: .leading) {
                        HStack {
                            Text("淡化时长")
                            Spacer()
                            Text(crossfadeDurationText)
                        }.accessibilityHidden(true)
                        Slider(value: $preferences.crossfadeDuration, in: 1...8, step: 0.5) {
                            Text("淡化时长")
                        }.accessibilityValue(Text(crossfadeDurationText))
                            .frame(minHeight: 44)
                    }
                }
                Button("清除播放链接缓存", role: .destructive) { confirmingClearURLCache = true }
            }

            Section {
                // FR-019：选项文案走用户可读档名（128k/320k/无损/24bit/Hi-Res/全景声/全景声+/母带），
                // VoiceOver 朗读同名中文名；tag 仍是档位原值，默认选中档不受影响（BR-004）。
                Picker("播放音质", selection: $preferences.playbackQuality) {
                    ForEach(MusicQuality.values, id: \.self) { Text(MusicQuality.displayName($0)).tag($0) }
                }
                Picker(DownloadCopyMap.pairs["下载音质"] ?? "添加音质", selection: $preferences.downloadQuality) {
                    ForEach(MusicQuality.values, id: \.self) { Text(MusicQuality.displayName($0)).tag($0) }
                }
            } header: {
                Text("音源音质")
            }

            Section {
                MusicStationPicker(name: "默认搜索站点", station: Binding(
                    get: { MusicStation(rawValue: defaultSite) ?? .aggregate },
                    set: { defaultSite = $0.rawValue }
                ))
                Toggle("显示热门搜索", isOn: $preferences.showHotSearch)
                Toggle("显示搜索历史", isOn: $preferences.showSearchHistory)
                Button("清除搜索历史", role: .destructive) { confirmingClearHistory = true }
                    .disabled(preferences.searchHistory.isEmpty)
            } header: {
                Text("搜索")
            }

            Section("歌曲列表") {
                Toggle("显示专辑名称", isOn: $preferences.showAlbum)
                Toggle("显示歌曲时长", isOn: $preferences.showDuration)
                Toggle("显示封面", isOn: $showArtwork)
            }

            Section("音源") {
                Picker("Apple Music 播放来源", selection: $preferences.officialAppleMusic) {
                    Text("Apple Music 官方").tag(true)
                    Text("已选音源").tag(false)
                }
                if preferences.officialAppleMusic {
                    HStack {
                        Text("官方音质设置")
                        Spacer()
                        Text("系统设置 → App → 音乐 → 音频质量").foregroundStyle(.secondary)
                    }.accessibilityElement(children: .combine)
                    MusicAppleCatalogAccess(site: .am) { AppleMusicSubscriptionRow() }
                }
                // BR-008（T1）：updateAlert 呈现门控，默认开。
                Toggle("自动更新音源", isOn: $preferences.allowSourceUpdateAlert)
            }

            Section {
                // 用户 2026-11-24 指令：分享口令检测默认关，设置里可开启。
                Toggle("检测分享口令", isOn: $preferences.shareClipboardDetection)
            } header: {
                Text("分享")
            }

            Section("外观") {
                Picker("主题", selection: $preferences.appearance) {
                    Text("跟随系统").tag("system")
                    Text("浅色").tag("light")
                    Text("深色").tag("dark")
                }
            }
        }
        .navigationTitle("设置")
        .alert("清除搜索历史？", isPresented: $confirmingClearHistory) {
            Button("清除", role: .destructive) { preferences.clearSearchHistory() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这会删除所有已保存的搜索记录。")
        }
        .alert("清除播放链接缓存？", isPresented: $confirmingClearURLCache) {
            Button("清除", role: .destructive) {
                MusicURLCache.clearAll()
                AppleMusicPlayback.shared.invalidate()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这会删除所有缓存的在线播放链接，下次播放会重新获取。")
        }
    }
}

private struct AppleMusicSubscriptionRow: View {
    @State private var status = "查询"
    @State private var checking: Task<Void, Never>?

    var body: some View {
        Button {
            checking = Task {
                let result: String
                do { result = try await AppleMusicAccess.canPlayCatalog() ? "可播放完整曲目" : "无完整播放权限" }
                catch { result = error.localizedDescription }
                guard !Task.isCancelled else { return }
                status = result
                checking = nil
                SystemAccessibilityAnnouncer().announce(result)
            }
        } label: {
            HStack {
                Text("订阅播放权限")
                Spacer()
                Text(checking == nil ? status : "查询中").foregroundStyle(.secondary)
            }
        }
        .disabled(checking != nil)
        .onDisappear { checking?.cancel(); checking = nil }
    }
}
#endif
