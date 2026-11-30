import Foundation
import XCTest
#if canImport(Combine)
import Combine
#endif
@testable import LXMusicIOSNative

@MainActor final class MusicPreferencesTests: XCTestCase {
    private func defaults() throws -> UserDefaults {
        let name = "MusicPreferencesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }

    func testAppleMusicDefaultsToOfficialOnlyForOnlineCatalogSongsAndPersistsChoice() throws {
        let defaults = try defaults()
        let preferences = MusicPreferences(defaults: defaults)
        var song = CatalogItem(site: .am, kind: .song, key: "123", title: "A")
        XCTAssertTrue(preferences.usesOfficialPlayback(for: song))
        for other in [CatalogItem(site: .am, kind: .album, key: "123", title: "A"),
                      CatalogItem(site: .am, kind: .song, key: "local:123", title: "A"),
                      CatalogItem(site: .tx, kind: .song, key: "123", title: "A")] {
            XCTAssertFalse(preferences.usesOfficialPlayback(for: other))
        }
        preferences.officialAppleMusic = false
        XCTAssertFalse(MusicPreferences(defaults: defaults).usesOfficialPlayback(for: song))
        preferences.officialAppleMusic = true
        song.fields["sharedPlaybackURL"] = "https://example.invalid/song"
        XCTAssertFalse(preferences.usesOfficialPlayback(for: song))
    }

    func testNaturalTransitionDefaultsOnAndPersistsUserChoice() throws {
        let defaults = try defaults()
        let preferences = MusicPreferences(defaults: defaults)
        XCTAssertTrue(preferences.naturalTransition)
        preferences.naturalTransition = false
        XCTAssertFalse(MusicPreferences(defaults: defaults).naturalTransition)
    }

    func testTransitionOptionsAreIndependentAndPersistWithoutLegacySpeed() throws {
        let defaults = try defaults()
        defaults.set(2.5, forKey: "music.playbackRate")
        let preferences = MusicPreferences(defaults: defaults)
        XCTAssertNil(defaults.object(forKey: "music.playbackRate"))
        XCTAssertFalse(preferences.skipSilence)
        XCTAssertFalse(preferences.crossfade)
        XCTAssertEqual(preferences.crossfadeDuration, 1.5)
        XCTAssertTrue(preferences.preparesNextTrack)
        preferences.naturalTransition = false
        preferences.skipSilence = true
        XCTAssertFalse(preferences.preparesNextTrack)
        preferences.crossfade = true
        XCTAssertTrue(preferences.preparesNextTrack)
        preferences.crossfadeDuration = 5
        let restored = MusicPreferences(defaults: defaults)
        XCTAssertFalse(restored.naturalTransition)
        XCTAssertTrue(restored.skipSilence)
        XCTAssertTrue(restored.crossfade)
        XCTAssertEqual(restored.crossfadeDuration, 5)
    }

    func testFadeDurationRejectsInvalidStoredAndAssignedValues() throws {
        let defaults = try defaults()
        for (input, expected) in [(Double.nan, 1.5), (.infinity, 1.5), (-.infinity, 1.5),
                                  (-1, 1), (20, 8), (1, 1), (8, 8), (2.6, 2.6)] {
            defaults.set(input, forKey: "music.crossfadeDuration")
            let preferences = MusicPreferences(defaults: defaults)
            XCTAssertEqual(preferences.crossfadeDuration, expected)
            preferences.crossfadeDuration = input
            XCTAssertEqual(preferences.crossfadeDuration, expected)
            XCTAssertEqual(defaults.double(forKey: "music.crossfadeDuration"), expected)
        }
    }

    func testFadeDurationDefaultsToOneAndHalfSecondsAndPersistsFractions() throws {
        let defaults = try defaults()
        let preferences = MusicPreferences(defaults: defaults)
        XCTAssertEqual(preferences.crossfadeDuration, 1.5)
        preferences.crossfadeDuration = 2.5
        XCTAssertEqual(preferences.crossfadeDuration, 2.5)
        XCTAssertEqual(defaults.double(forKey: "music.crossfadeDuration"), 2.5)
        XCTAssertEqual(MusicPreferences(defaults: defaults).crossfadeDuration, 2.5)
        defaults.set("invalid", forKey: "music.crossfadeDuration")
        XCTAssertEqual(MusicPreferences(defaults: defaults).crossfadeDuration, 1.5)
    }

    func testFadeDurationPreservesExistingCustomValues() throws {
        let defaults = try defaults()
        for saved in [1.0, 1.5, 3, 3.75, 8] {
            defaults.set(saved, forKey: "music.crossfadeDuration")
            XCTAssertEqual(MusicPreferences(defaults: defaults).crossfadeDuration, saved)
            XCTAssertEqual(defaults.double(forKey: "music.crossfadeDuration"), saved)
        }
    }

    #if canImport(Combine)
    func testFadeDurationPublishesEachSliderWriteOnceThroughPlaybackSubscription() throws {
        let defaults = try defaults()
        let preferences = MusicPreferences(defaults: defaults)
        var received: [Double] = []
        let subscription = preferences.$naturalTransition
            .combineLatest(preferences.$skipSilence, preferences.$crossfade, preferences.$crossfadeDuration)
            .dropFirst()
            .sink { _, _, _, duration in received.append(duration) }
        defer { subscription.cancel() }
        let values = [1.0, 1.5, 2.5, 8, 8, 2.6]
        for value in values { preferences.crossfadeDuration = value }
        XCTAssertEqual(received, values)
        XCTAssertEqual(defaults.double(forKey: "music.crossfadeDuration"), 2.6)
    }

    func testFadeDurationNormalizationPublishesOnlyBoundedCorrections() throws {
        let preferences = MusicPreferences(defaults: try defaults())
        var received: [Double] = []
        let subscription = preferences.$crossfadeDuration.dropFirst().sink { received.append($0) }
        defer { subscription.cancel() }
        for (input, expected) in [(Double.nan, 1.5), (.infinity, 1.5), (-1, 1), (20, 8)] {
            received.removeAll()
            preferences.crossfadeDuration = input
            XCTAssertTrue((1...2).contains(received.count))
            XCTAssertEqual(received.last, expected)
            XCTAssertEqual(preferences.crossfadeDuration, expected)
        }
    }
    #endif

    func testDefaultsPreserveNativeHotSearchAndExistingKeys() async throws {
        let defaults = try defaults()
        defaults.set("wy", forKey: "music.defaultSite")
        defaults.set(false, forKey: "music.showArtwork")
        let preferences = MusicPreferences(defaults: defaults)
        XCTAssertEqual(preferences.playbackQuality, "128k")
        XCTAssertEqual(preferences.downloadQuality, "128k")
        XCTAssertTrue(preferences.showHotSearch)
        XCTAssertFalse(preferences.showSearchHistory)
        XCTAssertFalse(preferences.showAlbum)
        XCTAssertTrue(preferences.showDuration)
        XCTAssertEqual(preferences.appearance, "system")
        XCTAssertTrue(preferences.searchHistory.isEmpty)
        // T13 FR-021：升级首启把 music.defaultSite 一次性迁为聚合并落迁移标记，其余既有键不动。
        XCTAssertEqual(defaults.string(forKey: "music.defaultSite"), MusicStation.aggregate.rawValue)
        XCTAssertTrue(defaults.bool(forKey: "music.defaultSiteAggregateMigrated"))
        XCTAssertFalse(defaults.bool(forKey: "music.showArtwork"))
        preferences.playbackQuality = "flac"
        XCTAssertEqual(defaults.string(forKey: "music.defaultSite"), MusicStation.aggregate.rawValue)
        XCTAssertFalse(defaults.bool(forKey: "music.showArtwork"))
    }

    // MARK: T13 FR-021：music.defaultSite 一次性幂等迁移为聚合（升级首启），此后尊重用户手选

    func testLegacyDefaultSiteMigratesToAggregateOnceThenManualChoiceRespected() throws {
        let defaults = try defaults()
        // 升级安装首启：旧默认 kw 一次性迁为聚合（标记落盘）。
        defaults.set("kw", forKey: "music.defaultSite")
        _ = MusicPreferences(defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: "music.defaultSite"), MusicStation.aggregate.rawValue)
        XCTAssertTrue(defaults.bool(forKey: "music.defaultSiteAggregateMigrated"))
        // 迁移完成后用户手选 kw：后续 init 不再覆写（尊重手选）。
        defaults.set("kw", forKey: "music.defaultSite")
        _ = MusicPreferences(defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: "music.defaultSite"), "kw")
    }

    func testHandPickedNonDefaultStationAlsoMigratesOnceToAggregate() throws {
        // 用户手选非 kw（如 wy）：同样只被无条件迁移一次，之后保持手选。
        let defaults = try defaults()
        defaults.set("wy", forKey: "music.defaultSite")
        _ = MusicPreferences(defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: "music.defaultSite"), MusicStation.aggregate.rawValue)
        defaults.set("wy", forKey: "music.defaultSite")
        _ = MusicPreferences(defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: "music.defaultSite"), "wy")
    }

    func testFreshInstallInitWritesAggregateDefaultSite() throws {
        // 全新安装（无既有值）：init 写入聚合默认并落标记。
        let defaults = try defaults()
        XCTAssertNil(defaults.string(forKey: "music.defaultSite"))
        _ = MusicPreferences(defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: "music.defaultSite"), MusicStation.aggregate.rawValue)
        XCTAssertTrue(defaults.bool(forKey: "music.defaultSiteAggregateMigrated"))
    }

    func testAllPreferencesPersistAndQualitiesRemainIndependent() async throws {
        let defaults = try defaults(), preferences = MusicPreferences(defaults: defaults)
        preferences.playbackQuality = "320k"
        preferences.downloadQuality = "flac24bit"
        preferences.showHotSearch = false
        preferences.showSearchHistory = true
        preferences.showAlbum = true
        preferences.showDuration = false
        preferences.appearance = "dark"
        let restored = MusicPreferences(defaults: defaults)
        XCTAssertEqual(restored.playbackQuality, "320k")
        XCTAssertEqual(restored.downloadQuality, "flac24bit")
        XCTAssertFalse(restored.showHotSearch)
        XCTAssertTrue(restored.showSearchHistory)
        XCTAssertTrue(restored.showAlbum)
        XCTAssertFalse(restored.showDuration)
        XCTAssertEqual(restored.appearance, "dark")
        XCTAssertEqual(defaults.string(forKey: "music.appearance"), "dark")
        for quality in ["128k", "320k", "flac", "flac24bit"] {
            restored.playbackQuality = quality
            XCTAssertEqual(MusicPreferences(defaults: defaults).playbackQuality, quality)
            XCTAssertEqual(MusicPreferences(defaults: defaults).downloadQuality, "flac24bit")
        }
        restored.downloadQuality = "128k"
        XCTAssertEqual(MusicPreferences(defaults: defaults).playbackQuality, "flac24bit")
        XCTAssertEqual(MusicPreferences(defaults: defaults).downloadQuality, "128k")
        restored.appearance = "light"
        XCTAssertEqual(MusicPreferences(defaults: defaults).appearance, "light")
    }

    func testInvalidStoredAndAssignedValuesUseSafeDefaults() async throws {
        let defaults = try defaults()
        defaults.set("unsupported", forKey: "music.playbackQuality")
        defaults.set(["bad"], forKey: "music.downloadQuality")
        defaults.set("neon", forKey: "music.appearance")
        defaults.set(["bad"], forKey: "music.showDuration")
        defaults.set(17, forKey: "music.searchHistory")
        let preferences = MusicPreferences(defaults: defaults)
        XCTAssertEqual(preferences.playbackQuality, "128k")
        XCTAssertEqual(preferences.downloadQuality, "128k")
        XCTAssertEqual(preferences.appearance, "system")
        XCTAssertTrue(preferences.showDuration)
        XCTAssertTrue(preferences.searchHistory.isEmpty)
        preferences.playbackQuality = "bad"
        preferences.downloadQuality = ""
        preferences.appearance = "unsupported"
        XCTAssertEqual(preferences.playbackQuality, "128k")
        XCTAssertEqual(preferences.downloadQuality, "128k")
        XCTAssertEqual(preferences.appearance, "system")
        XCTAssertEqual(defaults.string(forKey: "music.playbackQuality"), "128k")
        XCTAssertEqual(defaults.string(forKey: "music.downloadQuality"), "128k")
        XCTAssertEqual(defaults.string(forKey: "music.appearance"), "system")
    }

    func testHistoryRecordingFollowsRecordSearchHistoryIndependentOfVisibility() async throws {
        let defaults = try defaults(), preferences = MusicPreferences(defaults: defaults)
        XCTAssertTrue(preferences.recordSearchHistory)
        preferences.showSearchHistory = false
        // Recording is decoupled from display: upstream isRecordSearch defaults to on.
        preferences.recordSearch("kept while hidden")
        XCTAssertEqual(preferences.searchHistory, ["kept while hidden"])
        preferences.recordSearch(" \n ")
        XCTAssertEqual(preferences.searchHistory, ["kept while hidden"])
        preferences.recordSearchHistory = false
        preferences.recordSearch("not recorded")
        XCTAssertEqual(preferences.searchHistory, ["kept while hidden"])
        preferences.recordSearchHistory = true
        for index in 0..<17 { preferences.recordSearch("query \(index)") }
        XCTAssertEqual(preferences.searchHistory, (2..<17).reversed().map { "query \($0)" })
        preferences.recordSearch(" \nquery 5\t")
        XCTAssertEqual(preferences.searchHistory.count, 15)
        XCTAssertEqual(preferences.searchHistory.first, "query 5")
        XCTAssertEqual(preferences.searchHistory.filter { $0 == "query 5" }.count, 1)
        XCTAssertEqual(MusicPreferences(defaults: defaults).searchHistory, preferences.searchHistory)
        preferences.clearSearchHistory()
        XCTAssertTrue(MusicPreferences(defaults: defaults).searchHistory.isEmpty)
        XCTAssertEqual(defaults.stringArray(forKey: "music.searchHistory"), [])
    }

    func testAllStationsReuseOnePersistentSearchHistory() throws {
        let defaults = try defaults()
        let initial = MusicPreferences(defaults: defaults)
        initial.showSearchHistory = true
        initial.recordSearch("共享关键词")
        var expected = ["共享关键词"]
        for station in MusicStation.allCases {
            defaults.set(station.rawValue, forKey: "music.defaultSite")
            let preferences = MusicPreferences(defaults: defaults)
            XCTAssertEqual(preferences.searchHistory, expected)
            XCTAssertTrue(preferences.showSearchHistory)
            preferences.recordSearch(station.title)
            expected.insert(station.title, at: 0)
        }
        let restored = MusicPreferences(defaults: defaults)
        restored.recordSearch("共享关键词")
        XCTAssertEqual(restored.searchHistory, ["共享关键词"] + expected.filter { $0 != "共享关键词" })
    }

    func testNewKeysDefaultPersistTrimAndClamp() async throws {
        let defaults = try defaults(), preferences = MusicPreferences(defaults: defaults)
        XCTAssertTrue(preferences.recordSearchHistory)
        XCTAssertTrue(preferences.autoSwitchSource)
        XCTAssertEqual(preferences.downloadFileNameTemplate, "歌名 - 歌手")
        preferences.recordSearchHistory = false
        preferences.autoSwitchSource = false
        preferences.downloadFileNameTemplate = "  歌手 - 歌名  "
        XCTAssertEqual(preferences.downloadFileNameTemplate, "歌手 - 歌名")
        preferences.downloadFileNameTemplate = " \t "
        XCTAssertEqual(preferences.downloadFileNameTemplate, "歌名 - 歌手")
        let restored = MusicPreferences(defaults: defaults)
        XCTAssertFalse(restored.recordSearchHistory)
        XCTAssertFalse(restored.autoSwitchSource)
        XCTAssertEqual(restored.downloadFileNameTemplate, "歌名 - 歌手")
        XCTAssertEqual(defaults.string(forKey: "music.downloadFileNameTemplate"), "歌名 - 歌手")
    }

    func testStoredNewKeyValuesAreSanitizedOnRead() async throws {
        let defaults = try defaults()
        defaults.set("bad", forKey: "music.recordSearchHistory")
        defaults.set("  ", forKey: "music.downloadFileNameTemplate")
        let preferences = MusicPreferences(defaults: defaults)
        XCTAssertTrue(preferences.recordSearchHistory)
        XCTAssertEqual(preferences.downloadFileNameTemplate, "歌名 - 歌手")
        XCTAssertEqual(MusicPreferences.downloadFileNameTemplate(in: defaults), "歌名 - 歌手")
        defaults.set(" 歌手 - 歌名 ", forKey: "music.downloadFileNameTemplate")
        XCTAssertEqual(MusicPreferences.downloadFileNameTemplate(in: defaults), "歌手 - 歌名")
    }

    /// 用户 2026-11-24 指令：分享口令检测默认关、可开启并持久化；无实例读取同源同默认。
    func testShareClipboardDetectionDefaultsOffAndPersists() throws {
        let defaults = try defaults()
        XCTAssertFalse(MusicPreferences.shareClipboardDetectionEnabled(in: defaults))
        let preferences = MusicPreferences(defaults: defaults)
        XCTAssertFalse(preferences.shareClipboardDetection)
        preferences.shareClipboardDetection = true
        XCTAssertTrue(MusicPreferences.shareClipboardDetectionEnabled(in: defaults))
        XCTAssertTrue(MusicPreferences(defaults: defaults).shareClipboardDetection)
        defaults.set("bad", forKey: "music.shareClipboardDetection")
        XCTAssertFalse(MusicPreferences.shareClipboardDetectionEnabled(in: defaults))
    }

    func testStoredHistoryIsTrimmedDeduplicatedAndBounded() async throws {
        let defaults = try defaults()
        defaults.set([" ", " music ", "music"] + (0..<30).map { "query \($0)" }, forKey: "music.searchHistory")
        let preferences = MusicPreferences(defaults: defaults)
        XCTAssertEqual(preferences.searchHistory, ["music"] + (0..<14).map { "query \($0)" })
    }

    func testQualitySelectionIsDeterministicAndOnlyUsesAdvertisedKnownTiers() async {
        let examples: [(String, [String], String?)] = [
            ("128k", ["flac24bit", "320k", "flac", "128k"], "128k"),
            ("320k", ["flac24bit", "128k", "320k"], "320k"),
            ("flac", ["128k", "flac24bit", "flac"], "flac"),
            ("flac24bit", ["128k", "flac24bit", "flac"], "flac24bit"),
            ("flac24bit", ["128k", "320k", "flac"], "flac"),
            ("flac", ["flac24bit", "128k", "320k"], "320k"),
            ("320k", ["flac24bit", "128k", "flac"], "128k"),
            ("128k", ["flac24bit", "flac", "320k"], "320k"),
            ("320k", ["flac24bit", "flac"], "flac"),
            ("bad", ["flac", "320k"], "320k"),
            ("flac", ["unknown", "320k", "320k"], "320k"),
            ("unknown", ["unknown"], nil),
            ("128k", [], nil),
        ]
        for (requested, supported, expected) in examples {
            XCTAssertEqual(MusicQuality.resolve(requested: requested, supported: supported), expected)
            XCTAssertEqual(MusicQuality.resolve(requested: requested, supported: supported.reversed()), expected)
        }
    }

    // MARK: 同源降档链（FR-010/BR-001/BR-002，T3）

    /// 固定降级链 flac24bit→flac→320k→128k：`downgrades(from:)` 给出该档之下按链序的候选；
    /// 链底（128k）与非官方档无降档空间。
    func testDowngradeChainFollowsFixedOrderBelowRequestedTier() {
        XCTAssertEqual(MusicQuality.downgrades(from: "flac24bit"), ["flac", "320k", "128k"])
        XCTAssertEqual(MusicQuality.downgrades(from: "flac"), ["320k", "128k"])
        XCTAssertEqual(MusicQuality.downgrades(from: "320k"), ["128k"])
        XCTAssertEqual(MusicQuality.downgrades(from: "128k"), [])
        XCTAssertEqual(MusicQuality.downgrades(from: "unknown"), [])
    }

    /// 降档提示文案/选择器/徽标的用户可读档名——全八档统一中文名（用户 2026-11-21 指令）：
    /// 128k→「标准」、320k→「极高」、flac→「无损」、flac24bit→「高解析度无损」、
    /// hires→「Hi-Res」、atmos→「全景声」、atmos_plus→「全景声+」、master→「母带」。
    func testQualityDisplayNamesForFallbackNotice() {
        XCTAssertEqual(MusicQuality.displayName("128k"), "标准")
        XCTAssertEqual(MusicQuality.displayName("320k"), "极高")
        XCTAssertEqual(MusicQuality.displayName("flac"), "无损")
        XCTAssertEqual(MusicQuality.displayName("flac24bit"), "高解析度无损")
        XCTAssertEqual(MusicQuality.displayName("hires"), "Hi-Res")
        XCTAssertEqual(MusicQuality.displayName("atmos"), "全景声")
        XCTAssertEqual(MusicQuality.displayName("atmos_plus"), "全景声+")
        XCTAssertEqual(MusicQuality.displayName("master"), "母带")
        XCTAssertEqual(MusicQuality.displayName("unknown"), "unknown")
    }

    // MARK: 扩展音质全链（T5：FR-016/FR-018/BR-002/BR-004，AC-016/AC-018）

    /// AC-016/BR-004：旧 UserDefaults 四档值升级后原样保留（迁移表=恒等），默认档仍为 128k；
    /// 新档只在用户手动选择后才持久化（init 不写音质键；defaultSite 一次性迁移走专属用例）。
    func testLegacyUserDefaultsTiersSurviveExtensionAndDefaultUnchanged() throws {
        let legacy = try defaults()
        legacy.set("flac24bit", forKey: "music.playbackQuality")
        legacy.set("flac", forKey: "music.downloadQuality")
        let migrated = MusicPreferences(defaults: legacy)
        XCTAssertEqual(migrated.playbackQuality, "flac24bit")
        XCTAssertEqual(migrated.downloadQuality, "flac")
        // T13 FR-021：init 仅 defaultSite 被一次性迁移（专属用例覆盖），音质旧键原样保留。
        XCTAssertEqual(legacy.string(forKey: "music.playbackQuality"), "flac24bit", "init 改写了旧音质键")
        XCTAssertEqual(legacy.string(forKey: "music.downloadQuality"), "flac", "init 改写了旧音质键")

        let fresh = try defaults()
        let preferences = MusicPreferences(defaults: fresh)
        XCTAssertEqual(preferences.playbackQuality, "128k")
        XCTAssertEqual(preferences.downloadQuality, "128k")
        // 新档经用户手动选择后持久化，旧键位置原样复用。
        preferences.playbackQuality = "master"
        XCTAssertEqual(fresh.string(forKey: "music.playbackQuality"), "master")
        XCTAssertEqual(MusicPreferences(defaults: fresh).playbackQuality, "master")
        preferences.downloadQuality = "hires"
        XCTAssertEqual(MusicPreferences(defaults: fresh).downloadQuality, "hires")
        // 旧档与新档互不覆盖：downloadQuality 已是新档时 playbackQuality 保持。
        XCTAssertEqual(MusicPreferences(defaults: fresh).playbackQuality, "master")
    }

    /// BR-002：扩档后固定降级链 master→atmos_plus→atmos→hires→flac24bit→flac→320k→128k，
    /// 即 values.reversed()——新档必须排在 flac24bit 之上，既有链序保持不变。
    func testValuesOrderMatchesExtendedDowngradeChain() {
        XCTAssertEqual(MusicQuality.values, ["128k", "320k", "flac", "flac24bit", "hires", "atmos", "atmos_plus", "master"])
        XCTAssertEqual(MusicQuality.downgrades(from: "master"), ["atmos_plus", "atmos", "hires", "flac24bit", "flac", "320k", "128k"])
        XCTAssertEqual(MusicQuality.downgrades(from: "atmos_plus"), ["atmos", "hires", "flac24bit", "flac", "320k", "128k"])
        XCTAssertEqual(MusicQuality.downgrades(from: "atmos"), ["hires", "flac24bit", "flac", "320k", "128k"])
        XCTAssertEqual(MusicQuality.downgrades(from: "hires"), ["flac24bit", "flac", "320k", "128k"])
        XCTAssertEqual(MusicQuality.downgrades(from: "flac24bit"), ["flac", "320k", "128k"]) // 既有链不变
        XCTAssertEqual(MusicQuality.downgrades(from: "128k"), [])
    }

    /// AC-018/FR-018：声明×所选档协商矩阵——严格按声明集合协商，所选档未声明时沿
    /// 固定链在声明内最近降档；无任何声明档时 nil（不猜测）。声明顺序无关。
    func testNegotiationMatrixWithExtendedTiers() {
        let examples: [(String, [String], String?)] = [
            // SPEC AC-018 两例
            ("master", ["128k", "320k", "flac", "hires"], "hires"),
            ("flac24bit", ["128k", "320k", "flac"], "flac"),
            // SPEC 点名矩阵：声明 {128k,320k,flac} 选 hires → 跳过未声明 flac24bit 请求 flac
            ("hires", ["128k", "320k", "flac"], "flac"),
            // SPEC 点名矩阵：选 128k 已声明（声明含 master）→ 声明内原档请求（声明内不降）
            ("128k", ["128k", "master"], "128k"),
            // 选 128k 未声明（声明仅 {master}）→ 声明内最低更高档（既有语义，与 hires/atmos × {master} 同型）
            ("128k", ["master"], "master"),
            // 声明含 master、选 flac24bit 已声明 → 原档请求（声明内不降）
            ("flac24bit", ["128k", "320k", "flac", "flac24bit", "master"], "flac24bit"),
            ("flac24bit", ["128k", "320k", "flac", "master"], "flac"),
            // 新档链内逐级降档
            ("master", ["atmos_plus", "320k"], "atmos_plus"),
            ("atmos_plus", ["hires", "flac", "128k"], "hires"),
            ("atmos", ["flac24bit", "128k"], "flac24bit"),
            ("hires", ["flac24bit"], "flac24bit"),
            ("hires", ["master"], "master"), // 声明内无更低档 → 声明内最低更高档
            ("atmos", ["master"], "master"),
            ("master", ["master"], "master"),
            // 跳过未声明档直达更低声明档
            ("master", ["320k", "unknown"], "320k"),
            ("atmos", ["128k", "atmos_plus"], "128k"),
            // 未知档请求/未知声明不猜测
            ("master", ["hires2", "128k"], "128k"),
            ("bad", ["master", "atmos"], "atmos"), // 未知请求沿用默认128k，再选声明内最低可用档
            ("master", [], nil),
        ]
        for (requested, supported, expected) in examples {
            XCTAssertEqual(MusicQuality.resolve(requested: requested, supported: supported), expected, "requested \(requested) × \(supported)")
            XCTAssertEqual(MusicQuality.resolve(requested: requested, supported: supported.reversed()), expected, "reversed \(requested) × \(supported)")
        }
    }
}
