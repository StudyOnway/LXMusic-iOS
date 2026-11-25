import XCTest
@testable import LXMusicIOSNative

final class MusicFileImportTests: XCTestCase {
    func testOnlyLocalSupportedFilesAreRoutedAndExtensionsIgnoreCase() throws {
        XCTAssertEqual(try MusicFileImportKind.classify(URL(fileURLWithPath: "/Source.JS")), .script)
        for ext in ["MP3", "aac", "m4a", "flac", "wav", "wave", "aif", "aiff", "aifc", "caf"] {
            XCTAssertEqual(try MusicFileImportKind.classify(URL(fileURLWithPath: "/Song.\(ext)")), .audio)
        }
        for value in ["https://example.invalid/source.js", "lxmusic://song", "file:///Unknown.txt", "file:///Video.mp4"] {
            XCTAssertThrowsError(try MusicFileImportKind.classify(URL(string: value)!))
        }
    }

    func testImportMessagesDoNotClaimOtherApplicationsOriginalWasDeleted() {
        let song = CatalogItem(site: .kw, kind: .song, key: "local:1", title: "音乐")
        let moved = MusicAudioImportResult(item: song, disposition: .moved)
        XCTAssertTrue(moved.message.contains("原文件仍保留在来源应用"))
        XCTAssertTrue(MusicAudioImportResult(item: song, disposition: .copied).message.contains("来源不允许移动"))
        XCTAssertTrue(MusicAudioImportResult(item: song, disposition: .existing).message.contains("已有"))
    }
}

@MainActor
final class MusicAudioImportTests: XCTestCase {
    private let bytes = Data(Array("RIFF".utf8) + [38, 0, 0, 0] + Array("WAVEfmt ".utf8)
        + [16, 0, 0, 0, 1, 0, 1, 0, 0x40, 0x1f, 0, 0, 0x80, 0x3e, 0, 0, 2, 0, 16, 0]
        + Array("data".utf8) + [2, 0, 0, 0, 0, 0])

    private func sandbox() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    func testMovingCreatesOnlyOneSingleAndOpeningItAgainPreservesReferences() async throws {
        let root = try sandbox(), source = root.appendingPathComponent("Song.wav")
        let directory = root.appendingPathComponent("Library")
        try bytes.write(to: source)
        let store = MusicLibraryStore(directory: directory)
        let imported = try await store.importAudio(source)
        guard case .moved = imported.disposition else { return XCTFail("Expected move") }
        let audio = try XCTUnwrap(store.localURL(for: imported.item))
        let playlist = try store.createPlaylist(named: "Keep", adding: imported.item)
        let reopened = try await store.importAudio(audio.deletingLastPathComponent().appendingPathComponent("./" + audio.lastPathComponent))
        guard case .existing = reopened.disposition else { return XCTFail("Expected reuse") }
        XCTAssertEqual(reopened.item, imported.item)
        XCTAssertEqual(store.imported.count, 1)
        XCTAssertEqual(store.playlists.first { $0.id == playlist }?.songs, [imported.item])
        XCTAssertTrue(store.albumRecords.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: audio), bytes)
    }

    func testDeniedMoveCopiesAndReportsOriginalIsRetained() async throws {
        let root = try sandbox(), source = root.appendingPathComponent("Song.wav")
        try bytes.write(to: source)
        let store = MusicLibraryStore(directory: root.appendingPathComponent("Library"), importMove: { _, _ in
            throw CocoaError(.fileWriteNoPermission)
        })
        let result = try await store.importAudio(source)
        guard case .copied = result.disposition else { return XCTFail("Expected copy fallback") }
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.localURL(for: result.item))), bytes)
    }

    func testIndexConflictRestoresMovedOriginal() async throws {
        let root = try sandbox(), source = root.appendingPathComponent("Song.wav")
        let directory = root.appendingPathComponent("Library")
        try bytes.write(to: source)
        let store = MusicLibraryStore(directory: directory, importMove: { from, to in
            try FileManager.default.moveItem(at: from, to: to)
            if from == source { try Data("{}".utf8).write(to: directory.appendingPathComponent("library-v1.json")) }
        })
        do { _ = try await store.importAudio(source); XCTFail("Expected index conflict") }
        catch { XCTAssertTrue(error is MusicLibraryError) }
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertTrue(store.imported.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("Audio").path).isEmpty)
    }

    func testFailedRollbackKeepsTheRecoveryFile() async throws {
        let root = try sandbox(), source = root.appendingPathComponent("Song.wav")
        let directory = root.appendingPathComponent("Library")
        try bytes.write(to: source)
        let store = MusicLibraryStore(directory: directory, importMove: { from, to in
            guard from == source else { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.moveItem(at: from, to: to)
            try Data("{}".utf8).write(to: directory.appendingPathComponent("library-v1.json"))
        })
        do { _ = try await store.importAudio(source); XCTFail("Expected recovery error") }
        catch let error as MusicAudioImportRecoveryError {
            XCTAssertEqual(try Data(contentsOf: error.recoveryURL), bytes)
            XCTAssertTrue(error.localizedDescription.contains(error.recoveryURL.path))
        }
        XCTAssertTrue(store.imported.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testProviderReportingErrorAfterRollbackDoesNotInventRecoveryPath() async throws {
        let root = try sandbox(), source = root.appendingPathComponent("Song.wav")
        let directory = root.appendingPathComponent("Library")
        try bytes.write(to: source)
        let store = MusicLibraryStore(directory: directory, importMove: { from, to in
            try FileManager.default.moveItem(at: from, to: to)
            if from == source { try Data("{}".utf8).write(to: directory.appendingPathComponent("library-v1.json")) }
            else { throw CocoaError(.fileWriteUnknown) }
        })
        do { _ = try await store.importAudio(source); XCTFail("Expected conflict") }
        catch { XCTAssertTrue(error is MusicLibraryError) }
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("Audio").path).isEmpty)
    }

    func testMoveErrorDoesNotCopyForUnrelatedFailures() async throws {
        let root = try sandbox(), source = root.appendingPathComponent("Song.wav")
        try bytes.write(to: source)
        let store = MusicLibraryStore(directory: root.appendingPathComponent("Library"), importMove: { _, _ in
            throw CocoaError(.fileWriteOutOfSpace)
        })
        do { _ = try await store.importAudio(source); XCTFail("Expected failure") } catch {}
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertTrue(store.imported.isEmpty)
    }

    func testFailureAfterProviderMovedFilePreservesRecoveryBytes() async throws {
        let root = try sandbox(), source = root.appendingPathComponent("Song.wav")
        try bytes.write(to: source)
        let store = MusicLibraryStore(directory: root.appendingPathComponent("Library"), importMove: { from, to in
            try FileManager.default.moveItem(at: from, to: to)
            throw CocoaError(.fileWriteUnknown)
        })
        do { _ = try await store.importAudio(source); XCTFail("Expected recovery error") }
        catch let error as MusicAudioImportRecoveryError {
            XCTAssertEqual(try Data(contentsOf: error.recoveryURL), bytes)
        }
        XCTAssertTrue(store.imported.isEmpty)
    }

    func testCopyFallbackIsRemovedIfIndexCannotCommit() async throws {
        let root = try sandbox(), source = root.appendingPathComponent("Song.wav")
        let directory = root.appendingPathComponent("Library")
        try bytes.write(to: source)
        let store = MusicLibraryStore(directory: directory, importMove: { _, _ in
            try Data("{}".utf8).write(to: directory.appendingPathComponent("library-v1.json"))
            throw CocoaError(.fileWriteNoPermission)
        })
        do { _ = try await store.importAudio(source); XCTFail("Expected conflict") } catch {}
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertTrue(store.imported.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("Audio").path).isEmpty)
    }

    func testExistingRecordWithoutFileIsNotReportedAsSuccessfulImport() async throws {
        let root = try sandbox(), source = root.appendingPathComponent("Song.wav")
        try bytes.write(to: source)
        let store = MusicLibraryStore(directory: root.appendingPathComponent("Library"))
        let item = try await store.importFile(source)
        let local = try XCTUnwrap(store.localURL(for: item))
        try FileManager.default.removeItem(at: local)
        do { _ = try await store.importAudio(local); XCTFail("Expected missing audio failure") } catch {}
        XCTAssertEqual(store.imported.count, 1)
    }

    func testConcurrentDeliverySharesOneImport() async throws {
        let root = try sandbox(), source = root.appendingPathComponent("Song.wav")
        try bytes.write(to: source)
        let store = MusicLibraryStore(directory: root.appendingPathComponent("Library"))
        async let first = store.importAudio(source)
        async let second = store.importAudio(source)
        let results = try await (first, second)
        XCTAssertEqual(results.0.item, results.1.item)
        XCTAssertEqual(store.imported.count, 1)
    }
}
