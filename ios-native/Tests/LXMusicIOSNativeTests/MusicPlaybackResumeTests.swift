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

    func testProgressUpdatesLeaveQueueBytesUnchangedAndRestoreNewIndex() throws {
        let defaults = try makeDefaults()
        let revision = try XCTUnwrap(MusicPlaybackResume.save(sampleArchive(), defaults: defaults))
        let queueData = defaults.data(forKey: MusicPlaybackResume.storageKey)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        for position in stride(from: 5.0, through: 60, by: 5) {
            MusicPlaybackResume.saveProgress(revision: revision, index: 0, position: position, savedAt: date, defaults: defaults)
            XCTAssertEqual(defaults.data(forKey: MusicPlaybackResume.storageKey), queueData)
        }
        let restored = try XCTUnwrap(MusicPlaybackResume.load(defaults: defaults))
        XCTAssertEqual(restored.items, sampleArchive().items)
        XCTAssertEqual(restored.index, 0)
        XCTAssertEqual(restored.position, 60)
        XCTAssertEqual(restored.savedAt, date)
    }

    func testOldArchiveLoadsAndMismatchedOrInvalidProgressCannotReplaceIt() throws {
        let defaults = try makeDefaults()
        let archive = sampleArchive()
        defaults.set(try JSONEncoder().encode(archive), forKey: MusicPlaybackResume.storageKey)
        XCTAssertEqual(MusicPlaybackResume.load(defaults: defaults), archive)
        let oldRevision = try XCTUnwrap(MusicPlaybackResume.save(archive, defaults: defaults))
        let newRevision = try XCTUnwrap(MusicPlaybackResume.save(archive, defaults: defaults))
        MusicPlaybackResume.saveProgress(revision: oldRevision, index: 0, position: 12, defaults: defaults)
        XCTAssertEqual(MusicPlaybackResume.load(defaults: defaults), archive)
        MusicPlaybackResume.saveProgress(revision: newRevision, index: 99, position: 12, defaults: defaults)
        XCTAssertEqual(MusicPlaybackResume.load(defaults: defaults), archive)
        defaults.set(Data("corrupt".utf8), forKey: MusicPlaybackResume.progressKey)
        XCTAssertEqual(MusicPlaybackResume.load(defaults: defaults), archive)
    }

    func testInvalidUpdatesPreserveValidProgressAndClearRemovesBothRecords() throws {
        let defaults = try makeDefaults()
        let revision = try XCTUnwrap(MusicPlaybackResume.save(sampleArchive(), defaults: defaults))
        MusicPlaybackResume.saveProgress(revision: revision, index: 0, position: 90, defaults: defaults)
        for position in [-1, Double.nan, .infinity] {
            MusicPlaybackResume.saveProgress(revision: revision, index: 0, position: position, defaults: defaults)
        }
        XCTAssertEqual(MusicPlaybackResume.load(defaults: defaults)?.position, 90)
        MusicPlaybackResume.clear(defaults: defaults)
        XCTAssertNil(defaults.data(forKey: MusicPlaybackResume.progressKey))
        XCTAssertNil(MusicPlaybackResume.load(defaults: defaults))
    }
}
