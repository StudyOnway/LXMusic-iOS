import XCTest
@testable import LXMusicIOSNative

// 断点恢复档案为纯 Foundation 逻辑（Codable 编解码 + 合法性校验），Linux 可跑。
final class MusicPlaybackResumeTests: XCTestCase {
    private func makeDefaults() throws -> UserDefaults {
        let name = "MusicPlaybackResumeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }

    private func sampleArchive(index: Int = 1, position: Double = 42.5) -> MusicPlaybackResumeArchive {
        MusicPlaybackResumeArchive(items: [
            CatalogItem(site: .kw, kind: .song, key: "1", title: "歌一", subtitle: "歌手甲", album: "专辑",
                        artwork: URL(string: "https://img.example/a.jpg"), fields: ["duration": "210"]),
            CatalogItem(site: .tx, kind: .song, key: "2", title: "歌二", subtitle: "歌手乙")
        ], index: index, position: position, savedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    func testSaveLoadRoundTripPreservesQueueIndexAndPosition() throws {
        let defaults = try makeDefaults()
        let archive = sampleArchive()
        MusicPlaybackResume.save(archive, defaults: defaults)
        let restored = try XCTUnwrap(MusicPlaybackResume.load(defaults: defaults))
        XCTAssertEqual(restored, archive)
        XCTAssertEqual(restored.items.count, 2)
        XCTAssertEqual(restored.items[restored.index].id, "tx:song:2")
        XCTAssertEqual(restored.position, 42.5)
        XCTAssertEqual(restored.savedAt, Date(timeIntervalSince1970: 1_700_000_000))
    }

    func testSaveRejectsOutOfRangeIndexAndInvalidPosition() throws {
        let defaults = try makeDefaults()
        MusicPlaybackResume.save(sampleArchive(index: 5), defaults: defaults)
        MusicPlaybackResume.save(sampleArchive(position: -1), defaults: defaults)
        MusicPlaybackResume.save(sampleArchive(position: .nan), defaults: defaults)
        MusicPlaybackResume.save(MusicPlaybackResumeArchive(items: [], index: 0, position: 0, savedAt: Date()), defaults: defaults)
        XCTAssertNil(defaults.data(forKey: MusicPlaybackResume.storageKey))
        XCTAssertNil(MusicPlaybackResume.load(defaults: defaults))
    }

    func testLoadRejectsMissingOrCorruptData() throws {
        let defaults = try makeDefaults()
        XCTAssertNil(MusicPlaybackResume.load(defaults: defaults))
        defaults.set(Data("not json".utf8), forKey: MusicPlaybackResume.storageKey)
        XCTAssertNil(MusicPlaybackResume.load(defaults: defaults))
        // 索引越界的档案即使落了盘也不读出。
        defaults.set(Data("{\"items\":[],\"index\":0,\"position\":0,\"savedAt\":0}".utf8), forKey: MusicPlaybackResume.storageKey)
        XCTAssertNil(MusicPlaybackResume.load(defaults: defaults))
    }

    func testClearRemovesArchive() throws {
        let defaults = try makeDefaults()
        MusicPlaybackResume.save(sampleArchive(), defaults: defaults)
        XCTAssertNotNil(MusicPlaybackResume.load(defaults: defaults))
        MusicPlaybackResume.clear(defaults: defaults)
        XCTAssertNil(defaults.data(forKey: MusicPlaybackResume.storageKey))
        XCTAssertNil(MusicPlaybackResume.load(defaults: defaults))
    }
}
