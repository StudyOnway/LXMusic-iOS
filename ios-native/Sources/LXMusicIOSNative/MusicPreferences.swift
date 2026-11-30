import Foundation
#if canImport(Combine)
import Combine
#endif

enum MusicQuality {
    /// 音质档全集（升序）：官方四档 + 扩展四档（T5 FR-016）。固定降级链 = values.reversed()
    /// （master→atmos_plus→atmos→hires→flac24bit→flac→320k→128k，FR-018/BR-002）。
    static let values = ["128k", "320k", "flac", "flac24bit", "hires", "atmos", "atmos_plus", "master"]

    static func normalized(_ value: String) -> String {
        values.contains(value) ? value : "128k"
    }

    static func resolve(requested: String, supported: [String]) -> String? {
        let index = values.firstIndex(of: normalized(requested))!
        // Prefer the requested tier, then lower tiers, then the lowest available higher tier.
        let candidates = Array(values[...index].reversed()) + Array(values.dropFirst(index + 1))
        return candidates.first { supported.contains($0) }
    }

    /// 固定降级链（master→atmos_plus→atmos→hires→flac24bit→flac→320k→128k）中 `tier` 之下的候选，
    /// 按链序（FR-010/FR-018/BR-002）。链底档与未知档无降档空间，返回空。
    static func downgrades(from tier: String) -> [String] {
        let chain = Array(values.reversed())
        guard let index = chain.firstIndex(of: tier) else { return [] }
        return Array(chain[(index + 1)...])
    }

    /// 降档提示文案与选择器/徽标用的用户可读档名（FR-010/FR-020）。
    /// 全八档统一中文名（用户 2026-11-21 指令）；内部存储值不变，未知档原样返回。
    static func displayName(_ value: String) -> String {
        switch value {
        case "master": return "母带"
        case "atmos_plus": return "全景声+"
        case "atmos": return "全景声"
        case "hires": return "Hi-Res"
        case "flac24bit": return "高解析度无损"
        case "flac": return "无损"
        case "320k": return "极高"
        case "128k": return "标准"
        default: return value
        }
    }
}

@MainActor final class MusicPreferences {
    private let defaults: UserDefaults

    #if canImport(Combine)
    @Published
    #endif
    var officialAppleMusic: Bool {
        didSet { defaults.set(officialAppleMusic, forKey: "music.officialAppleMusic") }
    }

    func usesOfficialPlayback(for item: CatalogItem) -> Bool {
        officialAppleMusic && item.site == .am && item.kind == .song && !item.key.hasPrefix("local:") && item.fields["sharedPlaybackURL"] == nil
    }

    #if canImport(Combine)
    @Published
    #endif
    var playbackQuality: String {
        didSet {
            if !MusicQuality.values.contains(playbackQuality) { playbackQuality = "128k" }
            defaults.set(playbackQuality, forKey: "music.playbackQuality")
        }
    }

    #if canImport(Combine)
    @Published
    #endif
    var downloadQuality: String {
        didSet {
            if !MusicQuality.values.contains(downloadQuality) { downloadQuality = "128k" }
            defaults.set(downloadQuality, forKey: "music.downloadQuality")
        }
    }

    #if canImport(Combine)
    @Published
    #endif
    var naturalTransition: Bool {
        didSet { defaults.set(naturalTransition, forKey: "music.naturalTransition") }
    }

    #if canImport(Combine)
    @Published
    #endif
    var skipSilence: Bool {
        didSet { defaults.set(skipSilence, forKey: "music.skipSilence") }
    }

    #if canImport(Combine)
    @Published
    #endif
    var crossfade: Bool {
        didSet { defaults.set(crossfade, forKey: "music.crossfade") }
    }

    #if canImport(Combine)
    @Published
    #endif
    var crossfadeDuration: Double {
        didSet {
            let normalized = Self.normalizedCrossfadeDuration(crossfadeDuration)
            if crossfadeDuration != normalized { crossfadeDuration = normalized }
            defaults.set(crossfadeDuration, forKey: "music.crossfadeDuration")
        }
    }

    var preparesNextTrack: Bool { naturalTransition || crossfade }

    #if canImport(Combine)
    @Published
    #endif
    var showHotSearch: Bool {
        didSet { defaults.set(showHotSearch, forKey: "music.showHotSearch") }
    }

    #if canImport(Combine)
    @Published
    #endif
    var showSearchHistory: Bool {
        didSet { defaults.set(showSearchHistory, forKey: "music.showSearchHistory") }
    }

    #if canImport(Combine)
    @Published
    #endif
    var showAlbum: Bool {
        didSet { defaults.set(showAlbum, forKey: "music.showAlbum") }
    }

    #if canImport(Combine)
    @Published
    #endif
    var showDuration: Bool {
        didSet { defaults.set(showDuration, forKey: "music.showDuration") }
    }

    #if canImport(Combine)
    @Published
    #endif
    var recordSearchHistory: Bool {
        didSet { defaults.set(recordSearchHistory, forKey: "music.recordSearchHistory") }
    }

    #if canImport(Combine)
    @Published
    #endif
    var autoSwitchSource: Bool {
        didSet { defaults.set(autoSwitchSource, forKey: "music.autoSwitchSource") }
    }

    /// BR-008：允许音源提示更新（updateAlert 呈现门控），默认开。
    #if canImport(Combine)
    @Published
    #endif
    var allowSourceUpdateAlert: Bool {
        didSet { defaults.set(allowSourceUpdateAlert, forKey: "music.allowSourceUpdateAlert") }
    }

    /// 分享口令检测门控（用户 2026-11-24 指令）：默认关，设置里可开启。
    #if canImport(Combine)
    @Published
    #endif
    var shareClipboardDetection: Bool {
        didSet { defaults.set(shareClipboardDetection, forKey: "music.shareClipboardDetection") }
    }

    #if canImport(Combine)
    @Published
    #endif
    var downloadFileNameTemplate: String {
        didSet {
            downloadFileNameTemplate = Self.normalizedFileNameTemplate(downloadFileNameTemplate)
            defaults.set(downloadFileNameTemplate, forKey: "music.downloadFileNameTemplate")
        }
    }

    #if canImport(Combine)
    @Published
    #endif
    var appearance: String {
        didSet {
            if appearance != Self.normalizedAppearance(appearance) { appearance = "system" }
            defaults.set(appearance, forKey: "music.appearance")
        }
    }

    #if canImport(Combine)
    @Published
    #endif
    private(set) var searchHistory: [String] {
        didSet { defaults.set(searchHistory, forKey: "music.searchHistory") }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        officialAppleMusic = defaults.object(forKey: "music.officialAppleMusic") as? Bool ?? true
        naturalTransition = defaults.object(forKey: "music.naturalTransition") as? Bool ?? true
        skipSilence = defaults.object(forKey: "music.skipSilence") as? Bool ?? false
        crossfade = defaults.object(forKey: "music.crossfade") as? Bool ?? false
        crossfadeDuration = Self.normalizedCrossfadeDuration(defaults.object(forKey: "music.crossfadeDuration") as? Double ?? 1.5)
        playbackQuality = MusicQuality.normalized(defaults.string(forKey: "music.playbackQuality") ?? "128k")
        downloadQuality = MusicQuality.normalized(defaults.string(forKey: "music.downloadQuality") ?? "128k")
        // Preserve the native app's existing hot-search visibility; upstream defaults to hidden.
        showHotSearch = defaults.object(forKey: "music.showHotSearch") as? Bool ?? true
        showSearchHistory = defaults.object(forKey: "music.showSearchHistory") as? Bool ?? false
        showAlbum = defaults.object(forKey: "music.showAlbum") as? Bool ?? false
        showDuration = defaults.object(forKey: "music.showDuration") as? Bool ?? true
        recordSearchHistory = defaults.object(forKey: "music.recordSearchHistory") as? Bool ?? true
        autoSwitchSource = defaults.object(forKey: "music.autoSwitchSource") as? Bool ?? true
        allowSourceUpdateAlert = Self.updateAlertEnabled(in: defaults)
        shareClipboardDetection = Self.shareClipboardDetectionEnabled(in: defaults)
        downloadFileNameTemplate = Self.normalizedFileNameTemplate(defaults.string(forKey: "music.downloadFileNameTemplate") ?? "")
        defaults.removeObject(forKey: "music.playbackRate")
        appearance = Self.normalizedAppearance(defaults.string(forKey: "music.appearance") ?? "system")
        searchHistory = Self.cleanedHistory(defaults.stringArray(forKey: "music.searchHistory") ?? [])
        Self.migrateDefaultSiteToAggregate(in: defaults)
    }

    func recordSearch(_ text: String) {
        let word = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Recording follows recordSearchHistory alone; showSearchHistory only controls display.
        guard recordSearchHistory, !word.isEmpty else { return }
        searchHistory = Self.cleanedHistory([word] + searchHistory)
    }

    func clearSearchHistory() { searchHistory = [] }

    /// The template used to build download file names; upstream `download.fileName`
    /// replaces the "歌名"/"歌手" placeholders (src/utils/tools.ts `formatMusicName`).
    static func normalizedFileNameTemplate(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "歌名 - 歌手" : trimmed
    }

    /// Reads the persisted template with validation, so downloaders stay current even
    /// when they hold no live MusicPreferences instance.
    static func downloadFileNameTemplate(in defaults: UserDefaults = .standard) -> String {
        normalizedFileNameTemplate(defaults.string(forKey: "music.downloadFileNameTemplate") ?? "")
    }

    /// BR-008 门控的持久化读取（默认开）：供 store 无实例门控 updateAlert 呈现。
    static func updateAlertEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: "music.allowSourceUpdateAlert") as? Bool ?? true
    }

    /// 分享口令检测门控的持久化读取（默认关）：供剪贴板宿主无实例门控检测触发。
    static func shareClipboardDetectionEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: "music.shareClipboardDetection") as? Bool ?? false
    }

    /// FR-021（用户 2026-11-22 指令：聚合升为默认搜索站点）升级首启一次性迁移：
    /// 把已持久化 music.defaultSite 无条件覆写为聚合（含旧默认 kw 与用户手选站两种旧值），
    /// 迁移标记落盘后不再改写——此后用户手选优先。幂等；全新安装同样写入默认值并落标记。
    private static func migrateDefaultSiteToAggregate(in defaults: UserDefaults) {
        let flag = "music.defaultSiteAggregateMigrated"
        guard defaults.object(forKey: flag) == nil else { return }
        defaults.set(MusicStation.aggregate.rawValue, forKey: "music.defaultSite")
        defaults.set(true, forKey: flag)
    }

    private static func normalizedAppearance(_ value: String) -> String {
        ["system", "light", "dark"].contains(value) ? value : "system"
    }

    private static func normalizedCrossfadeDuration(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 1), 8) : 1.5
    }

    private static func cleanedHistory(_ words: [String]) -> [String] {
        var result = [String]()
        for word in words {
            let word = word.trimmingCharacters(in: .whitespacesAndNewlines)
            if !word.isEmpty && !result.contains(word) { result.append(word) }
            if result.count == 15 { break }
        }
        return result
    }
}

#if canImport(Combine)
extension MusicPreferences: ObservableObject {}
#endif
