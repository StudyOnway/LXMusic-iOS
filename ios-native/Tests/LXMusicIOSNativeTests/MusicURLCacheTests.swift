import XCTest
@testable import LXMusicIOSNative

// 播放链接缓存为纯 Foundation 逻辑，Linux 可跑。
final class MusicURLCacheTests: XCTestCase {
    private func makeDefaults() throws -> UserDefaults {
        let name = "MusicURLCacheTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }

    private func song(_ key: String, site: MusicSite = .kw) -> CatalogItem {
        CatalogItem(site: site, kind: .song, key: key, title: "测试歌曲", subtitle: "歌手")
    }

    func testPlaybackCacheRejectsFallbackAndUnknownTiersButKeepsMatchingTier() throws {
        let defaults = try makeDefaults(), cache = MusicURLCache(defaults: defaults)
        let item = song("quality"), source = UUID(), url = URL(string: "https://media.example/audio")!
        for type in ["128k", "flac", nil] as [String?] {
            // Also exercise migration of a legacy fallback stored under the requested tier.
            cache.store(url: url, item: item, quality: "hires", type: type)
            XCTAssertNil(cache.entry(for: item, quality: "hires", sourceIDs: [source]))
            cache.store(url: url, item: item, quality: "hires", type: type, sourceID: source, sourceIDs: [source])
            XCTAssertNil(cache.entry(for: item, quality: "hires", sourceIDs: [source]))
        }
        cache.store(url: url, item: item, quality: "hires", type: "hires", sourceID: source, sourceIDs: [source])
        XCTAssertEqual(cache.entry(for: item, quality: "hires", sourceIDs: [source])?.url, url)
        XCTAssertEqual(cache.entry(for: item, quality: "hires", sourceIDs: [source])?.sourceID, source)
    }

    func testPlaybackCacheRejectsReorderedDisabledAndLegacySources() throws {
        let defaults = try makeDefaults(), cache = MusicURLCache(defaults: defaults)
        let item = song("sources"), first = UUID(), second = UUID()
        let url = URL(string: "https://media.example/audio")!
        cache.store(url: url, item: item, quality: "flac", type: "flac")
        XCTAssertNil(cache.entry(for: item, quality: "flac", sourceIDs: [first, second]))
        cache.store(url: url, item: item, quality: "flac", type: "flac", sourceID: second, sourceIDs: [first, second])
        XCTAssertNotNil(cache.entry(for: item, quality: "flac", sourceIDs: [first, second]))
        for sources in [[second, first], [first], [second], []] {
            XCTAssertNil(cache.entry(for: item, quality: "flac", sourceIDs: sources))
        }
        cache.store(url: url, item: item, quality: "flac", type: "flac", sourceID: second, sourceIDs: [first])
        XCTAssertNil(cache.entry(for: item, quality: "flac", sourceIDs: [first]))
    }

    func testLegacyArchiveIsCompactedToNewestEntriesAndRemainsBoundedOnWrite() throws {
        let defaults = try makeDefaults(), cache = MusicURLCache(defaults: defaults)
        var legacy = [String: MusicURLCacheEntry]()
        for index in 0..<(MusicURLCache.maximumEntries + 8) {
            legacy["kw:song:\(index)|128k"] = MusicURLCacheEntry(
                url: URL(string: "https://a.example/\(index).mp3")!,
                savedAt: Date(timeIntervalSince1970: Double(index)))
        }
        defaults.set(try JSONEncoder().encode(legacy), forKey: MusicURLCache.storageKey)
        XCTAssertNil(cache.entry(for: song("0"), quality: "128k"))
        XCTAssertNotNil(cache.entry(for: song("8"), quality: "128k"))
        func storedEntries() throws -> [String: MusicURLCacheEntry] {
            try JSONDecoder().decode([String: MusicURLCacheEntry].self,
                                     from: XCTUnwrap(defaults.data(forKey: MusicURLCache.storageKey)))
        }
        XCTAssertEqual(try storedEntries().count, MusicURLCache.maximumEntries)
        cache.store(url: URL(string: "https://a.example/new.mp3")!, item: song("new"), quality: "128k")
        XCTAssertEqual(try storedEntries().count, MusicURLCache.maximumEntries)
        XCTAssertNotNil(cache.entry(for: song("new"), quality: "128k"))
        XCTAssertNil(cache.entry(for: song("8"), quality: "128k"))
        // Refreshing an existing entry must retain it without evicting another entry.
        cache.store(url: URL(string: "https://a.example/refreshed.mp3")!, item: song("9"), quality: "128k")
        XCTAssertEqual(try storedEntries().count, MusicURLCache.maximumEntries)
        XCTAssertNotNil(cache.entry(for: song("10"), quality: "128k"))
    }

    func testStoreAndLookupPerItemAndQualityWithOverwrite() {
        let defaults = try! makeDefaults(), cache = MusicURLCache(defaults: defaults)
        let first = song("1"), second = song("2", site: .tx)
        XCTAssertNil(cache.url(for: first, quality: "128k"))
        cache.store(url: URL(string: "https://a.example/x.flac?t=1")!, item: first, quality: "128k")
        cache.store(url: URL(string: "https://a.example/x.flac?t=2")!, item: first, quality: "flac")
        cache.store(url: URL(string: "https://b.example/y.mp3")!, item: second, quality: "128k")
        XCTAssertEqual(cache.url(for: first, quality: "128k")?.absoluteString, "https://a.example/x.flac?t=1")
        XCTAssertEqual(cache.url(for: first, quality: "flac")?.absoluteString, "https://a.example/x.flac?t=2")
        XCTAssertEqual(cache.url(for: second, quality: "128k")?.absoluteString, "https://b.example/y.mp3")
        // 同 key（同曲同音质）覆盖旧链接，其余条目不受影响。
        cache.store(url: URL(string: "https://a.example/new?t=3")!, item: first, quality: "128k")
        XCTAssertEqual(cache.url(for: first, quality: "128k")?.absoluteString, "https://a.example/new?t=3")
        XCTAssertEqual(cache.url(for: first, quality: "flac")?.absoluteString, "https://a.example/x.flac?t=2")
    }

    func testClearRemovesEveryQualityOfOneSongOnly() {
        let defaults = try! makeDefaults(), cache = MusicURLCache(defaults: defaults)
        let target = song("1"), other = song("2", site: .tx)
        for quality in MusicQuality.values { cache.store(url: URL(string: "https://a.example/\(quality)")!, item: target, quality: quality) }
        cache.store(url: URL(string: "https://b.example/y.mp3")!, item: other, quality: "128k")
        cache.clear(item: target)
        for quality in MusicQuality.values { XCTAssertNil(cache.url(for: target, quality: quality)) }
        XCTAssertEqual(cache.url(for: other, quality: "128k")?.absoluteString, "https://b.example/y.mp3")
    }

    func testEntriesUseSpecifiedKeyShapeAndClearAllEmptiesStorage() throws {
        let defaults = try! makeDefaults(), cache = MusicURLCache(defaults: defaults)
        let item = song("1")
        cache.store(url: URL(string: "https://a.example/x")!, item: item, quality: "320k")
        let raw = try XCTUnwrap(defaults.data(forKey: MusicURLCache.storageKey))
        let entries = try JSONDecoder().decode([String: MusicURLCacheEntry].self, from: raw)
        XCTAssertEqual(Array(entries.keys), ["kw:song:1|320k"])
        let entry = try XCTUnwrap(entries["kw:song:1|320k"])
        XCTAssertEqual(entry.url.absoluteString, "https://a.example/x")
        XCTAssertLessThan(abs(entry.savedAt.timeIntervalSinceNow), 5)
        MusicURLCache.clearAll(defaults: defaults)
        XCTAssertNil(defaults.data(forKey: MusicURLCache.storageKey))
        XCTAssertNil(cache.url(for: item, quality: "320k"))
    }

    /// 音质 type 往返保留；旧版本条目（无 type 字段）解码为 nil，url 照常可用。
    func testTypeRoundTripAndLegacyEntryWithoutTypeDecodesAsNil() throws {
        let defaults = try! makeDefaults(), cache = MusicURLCache(defaults: defaults)
        let item = song("1")
        cache.store(url: URL(string: "https://a.example/x.flac")!, item: item, quality: "flac", type: "flac")
        cache.store(url: URL(string: "https://a.example/x.320")!, item: item, quality: "320k")
        XCTAssertEqual(cache.entry(for: item, quality: "flac")?.type, "flac")
        XCTAssertNil(cache.entry(for: item, quality: "320k")?.type)
        defaults.set(Data(#"{"kw:song:1|128k":{"url":"https://a.example/old","savedAt":668000000.0}}"#.utf8),
                     forKey: MusicURLCache.storageKey)
        let legacy = cache.entry(for: item, quality: "128k")
        XCTAssertEqual(legacy?.url.absoluteString, "https://a.example/old")
        XCTAssertNil(legacy?.type)
    }
}
