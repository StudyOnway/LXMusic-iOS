import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LXMusicIOSNative

// One signed 16-bit PCM sample, mono, 8 kHz. This is playable audio, not just a WAV signature.
private func libraryWave(_ sample: UInt8 = 0) -> Data {
    Data(Array("RIFF".utf8) + [38, 0, 0, 0] + Array("WAVEfmt ".utf8)
         + [16, 0, 0, 0, 1, 0, 1, 0, 0x40, 0x1f, 0, 0, 0x80, 0x3e, 0, 0, 2, 0, 16, 0]
         + Array("data".utf8) + [2, 0, 0, 0, sample, 0])
}

@available(iOS 15, *)
@MainActor
final class MusicLibraryStoreTests: XCTestCase {
    private let song = CatalogItem(site: .tx, kind: .song, key: "123", title: "Example",
                                   subtitle: "Singer", album: "Album", fields: ["songmid": "other-key"])
    private let remote = URL(string: "https://library.invalid/audio/")!

    func testDownloadActionRepairsMissingFilesAndOnlyOffersHigherQuality() async throws {
        let directory = try sandbox()
        let store = downloads(in: directory)
        XCTAssertEqual(store.downloadTitle(for: song, quality: "320k"), "添加到资料库")
        try await store.download(song, from: remote, quality: "320k")
        XCTAssertNil(store.downloadTitle(for: song, quality: "128k"))
        XCTAssertNil(store.downloadTitle(for: song, quality: "320k"))
        XCTAssertEqual(store.downloadTitle(for: song, quality: "flac"), "升级音质")
        try FileManager.default.removeItem(at: XCTUnwrap(store.localURL(for: song)))
        XCTAssertEqual(store.downloadTitle(for: song, quality: "320k"), "重新添加")
    }

    func testFailedQualityReplacementPreservesOldFileAndQuality() async throws {
        let directory = try sandbox()
        let store = downloads(in: directory)
        try await store.download(song, from: remote, quality: "320k")
        let old = try XCTUnwrap(store.localURL(for: song))
        do {
            try await store.download(song, from: remote.appendingPathComponent("html"), quality: "flac")
            XCTFail("Expected invalid audio")
        } catch {}
        XCTAssertEqual(store.localURL(for: song), old)
        XCTAssertEqual(store.downloadedQuality(for: song), "320k")
        XCTAssertEqual(try Data(contentsOf: old), libraryWave(1))
    }

    func testQualityReplacementKeepsCachedArtworkAndLyrics() async throws {
        let directory = try sandbox()
        let store = downloads(in: directory)
        try await store.download(song, from: remote, quality: "128k")
        store.persistArtwork(for: song, data: Data([1, 2, 3]), fileExtension: "jpg")
        store.persistLyrics(for: song, text: "[00:01.00]fixture")
        let artwork = try XCTUnwrap(store.artworkLocation(for: song))
        let lyric = try XCTUnwrap(store.lyricLocation(for: song))
        try await store.download(song, from: remote.appendingPathComponent("replacement"), quality: "320k")
        let restored = MusicLibraryStore(directory: directory)
        XCTAssertEqual(restored.artworkLocation(for: song), artwork)
        XCTAssertEqual(restored.lyricLocation(for: song), lyric)
        XCTAssertEqual(restored.downloadedQuality(for: song), "320k")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(restored.localURL(for: song))), libraryWave(2))
    }

    private func sandbox() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func downloads(in directory: URL) -> MusicLibraryStore {
        MusicLibraryStore(directory: directory) { url in
            let temporary = directory.appendingPathComponent("transfer-\(UUID().uuidString)")
            let name = url.lastPathComponent
            let bytes: Data = switch name {
            case "empty": Data()
            case "html": Data("<html>not a media file</html>".utf8)
            default: libraryWave(name == "replacement" ? 2 : 1)
            }
            try bytes.write(to: temporary)
            let length = name == "short" ? bytes.count + 10 : bytes.count
            return (temporary, HTTPURLResponse(url: url, statusCode: name == "denied" ? 403 : 200,
                                               httpVersion: nil, headerFields: ["Content-Length": "\(length)"])!)
        }
    }

    func testLocalPlaybackRequiresSameSiteSongAndActualQualityAcrossReload() async throws {
        let directory = try sandbox()
        let store = downloads(in: directory)
        try await store.download(song, from: remote.appendingPathComponent("valid"), quality: "320k")
        let restored = MusicLibraryStore(directory: directory)
        XCTAssertNotNil(restored.localURL(for: song, quality: "320k"))
        XCTAssertNil(restored.localURL(for: song, quality: "flac"))
        XCTAssertNil(restored.localURL(for: song, quality: "128k"))
        XCTAssertEqual(restored.downloadedQuality(for: song), "320k")
        let otherSite = CatalogItem(site: .wy, kind: .song, key: song.key, title: song.title)
        XCTAssertNil(restored.localURL(for: otherSite, quality: "320k"))
        let otherSong = CatalogItem(site: song.site, kind: .song, key: "other", title: song.title)
        XCTAssertNil(restored.localURL(for: otherSong, quality: "320k"))
    }

    func testLegacyUnknownQualityDoesNotPretendToMatchAnyRequestedTier() async throws {
        let directory = try sandbox()
        let store = downloads(in: directory)
        try await store.download(song, from: remote.appendingPathComponent("valid"))
        let restored = MusicLibraryStore(directory: directory)
        XCTAssertNotNil(restored.localURL(for: song))
        XCTAssertNil(restored.downloadedQuality(for: song))
        for quality in MusicQuality.values { XCTAssertNil(restored.localURL(for: song, quality: quality)) }
    }

    func testImportedAudioRemainsLocalForEveryQuality() async throws {
        let directory = try sandbox()
        let source = directory.appendingPathComponent("import.wav")
        try libraryWave().write(to: source)
        let store = MusicLibraryStore(directory: directory.appendingPathComponent("Library"))
        let item = try await store.importAudio(source).item
        for quality in MusicQuality.values { XCTAssertNotNil(store.localURL(for: item, quality: quality)) }
    }

    func testRemoveSongUpdatesAlbumsAndPreservesOnlinePlaylistReferences() async throws {
        let directory = try sandbox()
        let store = downloads(in: directory)
        try await store.download(song, from: remote.appendingPathComponent("valid"))
        let audio = try XCTUnwrap(store.localURL(for: song))
        try store.upsertAlbum(MusicAlbumRecord(id: "album", site: .tx, key: "a", title: "Album", artist: "Singer",
                                               tracks: [.init(item: song, state: .downloaded)]))
        try store.createPlaylist(named: "Keep online song", adding: song)
        store.persistLyrics(for: song, text: "[00:01]hello")
        let lyric = try XCTUnwrap(store.lyricLocation(for: song))
        try store.removeSong(song)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: lyric.path))
        XCTAssertTrue(store.downloaded.isEmpty)
        XCTAssertEqual(store.albumRecord(id: "album")?.tracks.first?.state, .pending)
        XCTAssertEqual(store.playlists.first?.songs, [song])
        XCTAssertTrue(MusicLibraryStore(directory: directory).downloaded.isEmpty)
        try await store.download(song, from: remote.appendingPathComponent("valid"))
        XCTAssertEqual(store.albumRecord(id: "album")?.tracks.first?.state, .downloaded)
    }

    func testFailedRemovalPreservesAudioAndManifest() async throws {
        let directory = try sandbox()
        let store = downloads(in: directory)
        try await store.download(song, from: remote.appendingPathComponent("valid"))
        let audio = try XCTUnwrap(store.localURL(for: song))
        let other = MusicLibraryStore(directory: directory)
        try other.createPlaylist(named: "Concurrent change")
        XCTAssertThrowsError(try store.removeSong(song))
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertEqual(MusicLibraryStore(directory: directory).downloaded, [song])
    }

    func testRemovingImportedAudioCleansUnplayablePlaylistReference() async throws {
        let directory = try sandbox()
        let source = directory.appendingPathComponent("source.wav")
        try libraryWave().write(to: source)
        let store = MusicLibraryStore(directory: directory.appendingPathComponent("Library"))
        let imported = try await store.importAudio(source).item
        try store.createPlaylist(named: "Local", adding: imported)
        try store.removeSong(imported)
        XCTAssertTrue(store.imported.isEmpty)
        XCTAssertTrue(store.playlists.first?.songs.isEmpty == true)
    }

    func testBulkPlaylistCreationDeduplicatesAndPersistsAllSongsTogether() throws {
        let directory = try sandbox()
        let store = MusicLibraryStore(directory: directory)
        let songs = (0..<1_000).map { CatalogItem(site: .tx, kind: .song, key: "\($0)", title: "Song \($0)") }
        let id = try store.createPlaylist(named: " Large playlist ", adding: songs + songs)
        let restored = MusicLibraryStore(directory: directory)
        XCTAssertEqual(restored.playlists.count, 1)
        XCTAssertEqual(restored.playlists.first?.id, id)
        XCTAssertEqual(restored.playlists.first?.name, "Large playlist")
        XCTAssertEqual(restored.playlists.first?.songs, songs)
    }

    func testBulkPlaylistCreationRejectsInvalidItemsAndConflictingWritesAtomically() throws {
        let directory = try sandbox()
        let store = MusicLibraryStore(directory: directory)
        let album = CatalogItem(site: .tx, kind: .album, key: "album", title: "Album")
        XCTAssertThrowsError(try store.createPlaylist(named: "Invalid", adding: [song, album]))
        XCTAssertTrue(store.playlists.isEmpty)
        XCTAssertTrue(MusicLibraryStore(directory: directory).playlists.isEmpty)
        let concurrent = MusicLibraryStore(directory: directory)
        try concurrent.createPlaylist(named: "Other window", adding: song)
        XCTAssertThrowsError(try store.createPlaylist(named: "Stale", adding: [song]))
        XCTAssertTrue(store.playlists.isEmpty)
        XCTAssertEqual(MusicLibraryStore(directory: directory).playlists.map(\.name), ["Other window"])
    }

    func testImportMovesOriginalAndSameNamedFilesSurviveRelaunch() async throws {
        let root = try sandbox()
        let directory = root.appendingPathComponent("Library")
        let source = root.appendingPathComponent("Music.wav")
        try libraryWave(1).write(to: source)
        let store = MusicLibraryStore(directory: directory)
        let first = try await store.importFile(source)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        try libraryWave(2).write(to: source)
        let second = try await store.importFile(source)
        XCTAssertEqual(first.title, "Music")
        XCTAssertNotNil(UUID(uuidString: String(first.key.dropFirst("local:".count))))
        XCTAssertTrue(first.key.hasPrefix("local:"))
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))

        let restored = MusicLibraryStore(directory: directory)
        XCTAssertNil(restored.loadError)
        XCTAssertTrue(restored.downloaded.isEmpty)
        XCTAssertEqual(restored.imported, [second, first])
        let local = try XCTUnwrap(restored.localURL(for: first))
        XCTAssertEqual(try Data(contentsOf: local), libraryWave(1))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(restored.localURL(for: second))), libraryWave(2))
        try FileManager.default.removeItem(at: local)
        XCTAssertNil(restored.localURL(for: first))
        XCTAssertNotNil(restored.localURL(for: second))
    }

    func testFailedRedownloadsKeepOldBytesAndSuccessfulReplacementKeepsOneEntry() async throws {
        let directory = try sandbox()
        let store = downloads(in: directory)
        try await store.download(song, from: remote)
        let original = try XCTUnwrap(store.localURL(for: song))
        XCTAssertEqual(original.pathExtension, "wav")
        let playlist = try store.createPlaylist(named: "Keep", adding: song)

        for failure in ["denied", "empty", "html", "short"] {
            do {
                try await store.download(song, from: remote.appendingPathComponent(failure))
                XCTFail("Expected failed download: \(failure)")
            } catch {}
            let restored = MusicLibraryStore(directory: directory)
            XCTAssertEqual(restored.localURL(for: song), original)
            XCTAssertEqual(try Data(contentsOf: original), libraryWave(1))
            XCTAssertEqual(restored.playlists.first?.songs, [song])
        }

        try await store.download(song, from: remote.appendingPathComponent("replacement"))
        let restored = MusicLibraryStore(directory: directory)
        let replaced = try XCTUnwrap(restored.localURL(for: song))
        XCTAssertEqual(try Data(contentsOf: replaced), libraryWave(2))
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(restored.downloaded, [song])
        XCTAssertTrue(restored.imported.isEmpty)
        XCTAssertEqual(restored.playlists.first?.id, playlist)
        XCTAssertEqual(restored.playlists.first?.songs, [song])
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix("transfer-") })
    }

    func testPlaylistOrderDeduplicationAndRemovalNeverDeleteAnImportedSong() async throws {
        let directory = try sandbox()
        let store = MusicLibraryStore(directory: directory)
        let source = directory.appendingPathComponent("External.wav")
        try libraryWave().write(to: source)
        let local = try await store.importFile(source)
        let first = try store.createPlaylist(named: "  Mix  ", adding: song)
        let second = try store.createPlaylist(named: "Keep", adding: local)
        try store.add(local, to: first)
        try store.add(song, to: first)
        XCTAssertThrowsError(try store.createPlaylist(named: "mix"))
        XCTAssertThrowsError(try store.createPlaylist(named: " \n "))
        XCTAssertThrowsError(try store.add(local, to: UUID()))

        let restored = MusicLibraryStore(directory: directory)
        XCTAssertEqual(restored.playlists.map(\.name), ["Mix", "Keep"])
        XCTAssertEqual(restored.playlists[0].songs, [song, local])
        try restored.remove(local, from: first)
        XCTAssertEqual(restored.playlists[0].songs, [song])
        try restored.deletePlaylist(second)
        let final = MusicLibraryStore(directory: directory)
        XCTAssertEqual(final.playlists.map(\.id), [first])
        XCTAssertEqual(final.imported, [local])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(final.localURL(for: local))), libraryWave())
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testCorruptIndexBlocksWritesWithoutReplacingExistingDataAndCanBeRetried() async throws {
        let directory = try sandbox()
        let store = downloads(in: directory)
        try await store.download(song, from: remote)
        let audio = try XCTUnwrap(store.localURL(for: song))
        let manifest = directory.appendingPathComponent("library-v1.json")
        let original = try Data(contentsOf: manifest)
        let damaged = Data("broken".utf8)
        try damaged.write(to: manifest)
        let restored = MusicLibraryStore(directory: directory)
        XCTAssertNotNil(restored.loadError)
        XCTAssertThrowsError(try restored.createPlaylist(named: "New"))
        do { _ = try await restored.importFile(audio); XCTFail("Index should be read-only") } catch {}
        XCTAssertEqual(try Data(contentsOf: audio), libraryWave(1))
        XCTAssertEqual(try Data(contentsOf: manifest), damaged)
        try original.write(to: manifest)
        restored.reload()
        XCTAssertNil(restored.loadError)
        XCTAssertEqual(restored.localURL(for: song), audio)
    }

    func testIndexWriteFailureRollsBackStagedAudioAndMembershipChanges() async throws {
        let directory = try sandbox()
        let store = downloads(in: directory)
        try await store.download(song, from: remote)
        let playlist = try store.createPlaylist(named: "Existing", adding: song)
        let audio = try XCTUnwrap(store.localURL(for: song))
        let fm = FileManager.default
        let manifest = directory.appendingPathComponent("library-v1.json")
        let backup = directory.appendingPathComponent("backup.json")
        try fm.moveItem(at: manifest, to: backup)
        try fm.createDirectory(at: manifest, withIntermediateDirectories: false)
        try Data([1]).write(to: manifest.appendingPathComponent("occupied"))

        do { try await store.download(song, from: remote.appendingPathComponent("replacement")); XCTFail() } catch {}
        XCTAssertThrowsError(try store.remove(song, from: playlist))
        XCTAssertEqual(store.playlists.first?.songs, [song])
        XCTAssertEqual(store.localURL(for: song), audio)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: audio.deletingLastPathComponent().path), [audio.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: audio), libraryWave(1))
        try fm.removeItem(at: manifest)
        try fm.moveItem(at: backup, to: manifest)
        XCTAssertEqual(MusicLibraryStore(directory: directory).localURL(for: song), audio)
    }

    func testStaleWindowCannotOverwriteNewerPlaylist() async throws {
        let directory = try sandbox()
        let first = MusicLibraryStore(directory: directory)
        let second = MusicLibraryStore(directory: directory)
        try first.createPlaylist(named: "First", adding: song)
        XCTAssertThrowsError(try second.createPlaylist(named: "Second"))
        XCTAssertNotNil(second.loadError)
        second.reload()
        try second.createPlaylist(named: "Second")
        let restored = MusicLibraryStore(directory: directory)
        XCTAssertEqual(restored.playlists.map(\.name), ["First", "Second"])
        XCTAssertEqual(restored.playlists.first?.songs, [song])
    }

    func testIDsSeparateSitesAndConcurrentDownloadsPreserveBothRecords() async throws {
        let directory = try sandbox()
        let store = downloads(in: directory)
        let song = self.song, remote = self.remote
        let other = CatalogItem(site: .wy, kind: .song, key: song.key, title: song.title)
        async let a: Void = store.download(song, from: remote)
        async let b: Void = store.download(other, from: remote)
        _ = try await (a, b)
        let restored = MusicLibraryStore(directory: directory)
        XCTAssertEqual(Set(restored.downloaded.map(\.id)), [song.id, other.id])
        XCTAssertNotEqual(try XCTUnwrap(restored.localURL(for: song)), try XCTUnwrap(restored.localURL(for: other)))
        let renamed = CatalogItem(site: song.site, kind: song.kind, key: song.key, title: "New metadata")
        XCTAssertEqual(restored.localURL(for: renamed), restored.localURL(for: song))
    }

    func testInvalidInputsDoNotMakeAnyLibraryEntries() async throws {
        let directory = try sandbox()
        let store = MusicLibraryStore(directory: directory) { _ in XCTFail("Unexpected fetch"); throw URLError(.badURL) }
        let album = CatalogItem(site: .tx, kind: .album, key: song.key, title: "Album")
        XCTAssertThrowsError(try store.createPlaylist(named: "Album", adding: album))
        do { try await store.download(album, from: remote); XCTFail() } catch {}
        do { try await store.download(song, from: directory); XCTFail() } catch {}
        let invalid = directory.appendingPathComponent("bad.mp3")
        let bytes = Data("Not audio, despite the extension".utf8)
        try bytes.write(to: invalid)
        do { _ = try await store.importFile(invalid); XCTFail() } catch {}
        do { _ = try await store.importFile(directory); XCTFail() } catch {}
        XCTAssertEqual(try Data(contentsOf: invalid), bytes)
        XCTAssertTrue(store.imported.isEmpty)
        XCTAssertTrue(store.downloaded.isEmpty)
        XCTAssertTrue(store.playlists.isEmpty)
    }

    func testTemplateFileNameMirrorsUpstreamPlaceholdersAndCleanup() {
        func name(_ template: String, title: String = "Title", artist: String = "Artist") -> String? {
            MusicLibraryAudio.templateFileName(template: template, title: title, artist: artist)
        }
        XCTAssertEqual(name("歌名 - 歌手"), "Title - Artist")
        XCTAssertEqual(name("歌手 - 歌名"), "Artist - Title")
        XCTAssertEqual(name("歌名"), "Title")
        // Templates without placeholders pass through unchanged.
        XCTAssertEqual(name("音乐"), "音乐")
        // Upstream `formatMusicName` replaces the first "歌手", then the first "歌名"
        // in the result — including placeholders inside previously inserted text.
        XCTAssertEqual(name("歌名歌名歌手歌手"), "Title歌名Artist歌手")
        XCTAssertEqual(name("歌手", artist: "A歌名B"), "ATitleB")
        // Illegal path and control characters become "_"; edge whitespace and dots are trimmed.
        XCTAssertEqual(name("歌名", title: "a/b\\c:d*e?f\"g<h>i|j"), "a_b_c_d_e_f_g_h_i_j")
        XCTAssertEqual(name("歌名", title: "歌\n歌\u{1}歌"), "歌_歌_歌")
        XCTAssertEqual(name("歌名", title: " .名. "), "名")
        XCTAssertEqual(name("歌名", title: "Name..."), "Name")
        XCTAssertEqual(name("歌名", title: String(repeating: "歌", count: 130)), String(repeating: "歌", count: 120))
        // Unusable results fall back to the caller's UUID path.
        XCTAssertNil(name(""))
        XCTAssertNil(name(" "))
        XCTAssertNil(name("歌名", title: "."))
        // Control characters inside otherwise blank templates still sanitize to a real name.
        XCTAssertEqual(name(" \t "), "_")
    }

    func testDownloadUsesTemplateNamesSniffedExtensionAndUUIDFallback() async throws {
        let key = "music.downloadFileNameTemplate"
        let original = UserDefaults.standard.string(forKey: key)
        UserDefaults.standard.set("歌名 - 歌手", forKey: key)
        defer {
            if let original { UserDefaults.standard.set(original, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        let directory = try sandbox()
        let store = downloads(in: directory)
        try await store.download(song, from: remote)
        XCTAssertEqual(try XCTUnwrap(store.localURL(for: song)).lastPathComponent, "Example - Singer.wav")

        UserDefaults.standard.set("歌手：歌名", forKey: key)
        let themed = CatalogItem(site: .tx, kind: .song, key: "themed", title: "Example", subtitle: "Singer")
        try await store.download(themed, from: remote)
        XCTAssertEqual(try XCTUnwrap(store.localURL(for: themed)).lastPathComponent, "Singer：Example.wav")

        // A title that cleans to nothing falls back to the UUID name.
        UserDefaults.standard.set("歌名", forKey: key)
        let dotted = CatalogItem(site: .tx, kind: .song, key: "dotted", title: ".")
        try await store.download(dotted, from: remote)
        let fallback = try XCTUnwrap(store.localURL(for: dotted)).lastPathComponent
        XCTAssertTrue(fallback.hasSuffix(".wav"))
        XCTAssertNotNil(UUID(uuidString: String(fallback.dropLast(".wav".count))))

        let restored = MusicLibraryStore(directory: directory)
        XCTAssertEqual(restored.localURL(for: song)?.lastPathComponent, "Example - Singer.wav")
        XCTAssertEqual(restored.localURL(for: themed)?.lastPathComponent, "Singer：Example.wav")
    }

    func testTemplateCollisionsFallBackToUniqueUUIDNames() async throws {
        let directory = try sandbox()
        let store = downloads(in: directory)
        let twin = CatalogItem(site: .wy, kind: .song, key: song.key, title: song.title, subtitle: song.subtitle)
        try await store.download(song, from: remote)
        try await store.download(twin, from: remote)
        XCTAssertEqual(try XCTUnwrap(store.localURL(for: song)).lastPathComponent, "Example - Singer.wav")
        let twinName = try XCTUnwrap(store.localURL(for: twin)).lastPathComponent
        XCTAssertNotEqual(twinName, "Example - Singer.wav")
        XCTAssertTrue(twinName.hasSuffix(".wav"))
        XCTAssertNotNil(UUID(uuidString: String(twinName.dropLast(".wav".count))))
        let restored = MusicLibraryStore(directory: directory)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(restored.localURL(for: song))), libraryWave(1))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(restored.localURL(for: twin))), libraryWave(1))
    }

    func testLegacyManifestFilesWithoutCustomNameKeepUUIDNames() throws {
        let json = #"{"id":"11111111-2222-3333-4444-555555555555","format":"wav"}"#
        let file = try JSONDecoder().decode(MusicLibraryAudio.File.self, from: Data(json.utf8))
        XCTAssertNil(file.customName)
        XCTAssertEqual(file.name, "11111111-2222-3333-4444-555555555555.wav")
        let named = MusicLibraryAudio.File(id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
                                           format: .flac, customName: "Title - Artist.flac")
        let back = try JSONDecoder().decode(MusicLibraryAudio.File.self, from: try JSONEncoder().encode(named))
        XCTAssertEqual(back.name, "Title - Artist.flac")
    }

    // MARK: Files-App visibility (migration to the Documents media root)

    private let emptyManifest = Data(#"{"entries":[],"playlists":[]}"#.utf8)

    func testLegacyRootMigratesWholeDirectoryAndRerunIsIdempotent() throws {
        let root = try sandbox()
        let legacy = root.appendingPathComponent("Support/MusicLibrary")
        let documents = root.appendingPathComponent("Documents/LXMusicMedia")
        // moveItem needs the destination's parent; Documents always exists on device.
        try FileManager.default.createDirectory(at: documents.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacy.appendingPathComponent("Audio"), withIntermediateDirectories: true)
        try libraryWave(1).write(to: legacy.appendingPathComponent("Audio/Song.wav"))
        try emptyManifest.write(to: legacy.appendingPathComponent("library-v1.json"))

        MusicLibraryStore.migrateLegacyDirectory(from: legacy, to: documents)
        XCTAssertEqual(try Data(contentsOf: documents.appendingPathComponent("Audio/Song.wav")), libraryWave(1))
        XCTAssertEqual(try Data(contentsOf: documents.appendingPathComponent("library-v1.json")), emptyManifest)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertNil(MusicLibraryStore(directory: documents).loadError)

        // Relaunch: the legacy root is gone, so a rerun must not touch the migrated files.
        try libraryWave(2).write(to: documents.appendingPathComponent("Audio/Song.wav"))
        MusicLibraryStore.migrateLegacyDirectory(from: legacy, to: documents)
        XCTAssertEqual(try Data(contentsOf: documents.appendingPathComponent("Audio/Song.wav")), libraryWave(2))
    }

    func testMigrationSkipsSilentlyWhenLegacyRootIsMissing() throws {
        let root = try sandbox()
        let documents = root.appendingPathComponent("Documents/LXMusicMedia")
        try FileManager.default.createDirectory(at: documents.appendingPathComponent("Audio"), withIntermediateDirectories: true)
        try libraryWave(3).write(to: documents.appendingPathComponent("Audio/Kept.wav"))

        MusicLibraryStore.migrateLegacyDirectory(from: root.appendingPathComponent("Absent"), to: documents)
        XCTAssertEqual(try Data(contentsOf: documents.appendingPathComponent("Audio/Kept.wav")), libraryWave(3))
    }

    func testMigrationIntoExistingRootKeepsExistingFilesAndMergesStragglers() throws {
        let root = try sandbox()
        let legacy = root.appendingPathComponent("Legacy")
        let documents = root.appendingPathComponent("Current")
        try FileManager.default.createDirectory(at: documents.appendingPathComponent("Audio"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try libraryWave(1).write(to: legacy.appendingPathComponent("Shared.wav"))
        try Data("stale".utf8).write(to: legacy.appendingPathComponent("library-v1.json"))
        try libraryWave(3).write(to: legacy.appendingPathComponent("Straggler.wav"))
        try libraryWave(2).write(to: documents.appendingPathComponent("Shared.wav"))
        try emptyManifest.write(to: documents.appendingPathComponent("library-v1.json"))

        MusicLibraryStore.migrateLegacyDirectory(from: legacy, to: documents)
        XCTAssertEqual(try Data(contentsOf: documents.appendingPathComponent("Shared.wav")), libraryWave(2))
        XCTAssertEqual(try Data(contentsOf: documents.appendingPathComponent("library-v1.json")), emptyManifest)
        XCTAssertEqual(try Data(contentsOf: documents.appendingPathComponent("Straggler.wav")), libraryWave(3))
        // Same-named legacy files are skipped and stay behind; the legacy root is only
        // removed once fully drained (the whole-move test covers that path).
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: legacy.path).sorted(), ["Shared.wav", "library-v1.json"])
    }

    func testDownloadAndImportWorkUnderTheNewDocumentsRootLayout() async throws {
        let root = try sandbox()
        let media = root.appendingPathComponent("Documents/LXMusicMedia")
        // The fake fetch stages its transfer file inside the root, unlike URLSession.
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let store = downloads(in: media)
        try await store.download(song, from: remote)
        let source = root.appendingPathComponent("External.wav")
        try libraryWave().write(to: source)
        let imported = try await store.importFile(source)

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: media.appendingPathComponent("Audio").path).count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: media.appendingPathComponent("library-v1.json").path))
        let restored = MusicLibraryStore(directory: media)
        XCTAssertNil(restored.loadError)
        XCTAssertEqual(restored.downloaded, [song])
        XCTAssertEqual(restored.imported, [imported])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(restored.localURL(for: song))), libraryWave(1))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(restored.localURL(for: imported))), libraryWave())
    }

    // MARK: 下载附加媒体持久化（T7：封面/歌词）

    // 与专辑封面缓存同一命名规则：id 百分号编码，路径分隔符随之转义。
    func testMediaNamingDerivesStableEncodedFileNames() {
        let item = CatalogItem(site: .tx, kind: .song, key: "123", title: "Example")
        XCTAssertEqual(MusicLibraryMedia.baseName(for: item.id), "tx%3Asong%3A123")
        XCTAssertEqual(MusicLibraryMedia.artworkName(for: item, fileExtension: "jpg"), "tx%3Asong%3A123.jpg")
        XCTAssertEqual(MusicLibraryMedia.lyricName(for: item), "tx%3Asong%3A123.lrc")
        XCTAssertEqual(MusicLibraryMedia.baseName(for: item.id), MusicLibraryMedia.baseName(for: item.id))
        XCTAssertFalse(MusicLibraryMedia.baseName(for: item.id).contains("/"))
    }

    func testPersistArtworkAndLyricsWriteFilesAndEntriesSurviveRelaunch() async throws {
        let directory = try sandbox()
        let store = downloads(in: directory)
        let mediaSong = CatalogItem(site: .tx, kind: .song, key: "media", title: "Example")
        try await store.download(mediaSong, from: remote)
        store.persistArtwork(for: mediaSong, data: Data("jpeg-bytes".utf8), fileExtension: "jpg")
        store.persistLyrics(for: mediaSong, text: "[00:01.000]第一行\n[00:02.000]第二行")

        let cover = try XCTUnwrap(store.artworkLocation(for: mediaSong))
        XCTAssertTrue(cover.path.contains("Covers"))
        XCTAssertEqual(cover.lastPathComponent, "tx%3Asong%3Amedia.jpg")
        XCTAssertEqual(try Data(contentsOf: cover), Data("jpeg-bytes".utf8))
        let lyric = try XCTUnwrap(store.lyricLocation(for: mediaSong))
        XCTAssertTrue(lyric.path.contains("Lyrics"))
        XCTAssertEqual(lyric.pathExtension, "lrc")
        XCTAssertEqual(try String(contentsOf: lyric, encoding: .utf8), "[00:01.000]第一行\n[00:02.000]第二行")

        // 重启（重读清单）后由条目字段重新定位同一文件；无媒体记录的曲目位置为 nil。
        let restored = MusicLibraryStore(directory: directory)
        XCTAssertNil(restored.loadError)
        XCTAssertEqual(restored.downloaded, [mediaSong])
        XCTAssertEqual(restored.artworkLocation(for: mediaSong)?.lastPathComponent, cover.lastPathComponent)
        XCTAssertEqual(restored.lyricLocation(for: mediaSong)?.lastPathComponent, lyric.lastPathComponent)
        XCTAssertNil(restored.artworkLocation(for: song))
        XCTAssertNil(restored.lyricLocation(for: song))
    }

    func testLegacyManifestWithoutMediaFieldsDecodesAndMissingFilesAreTolerated() async throws {
        let directory = try sandbox()
        let legacy = Data(#"""
        {"entries":[{"origin":"download","item":{"site":"tx","kind":"song","key":"123","title":"Example","subtitle":"Singer","album":"Album","artwork":null,"fields":{}},"file":{"id":"11111111-2222-3333-4444-555555555555","format":"wav"}}],"playlists":[{"id":"22222222-3333-4444-5555-666666666666","name":"Mix","songs":[]}]}
        """#.utf8)
        try legacy.write(to: directory.appendingPathComponent("library-v1.json"))
        let store = downloads(in: directory)
        XCTAssertNil(store.loadError)
        XCTAssertEqual(store.downloaded.count, 1)
        XCTAssertEqual(store.playlists.map(\.name), ["Mix"])
        XCTAssertNil(store.artworkLocation(for: song))
        XCTAssertNil(store.lyricLocation(for: song))

        // 旧条目之上继续持久化：字段写入同一清单，旧数据不丢。
        store.persistArtwork(for: song, data: Data("jpeg-bytes".utf8), fileExtension: "jpg")
        store.persistLyrics(for: song, text: "纯文本歌词")
        let restored = MusicLibraryStore(directory: directory)
        XCTAssertNil(restored.loadError)
        XCTAssertEqual(restored.playlists.map(\.name), ["Mix"])
        XCTAssertNotNil(restored.artworkLocation(for: song))
        XCTAssertNotNil(restored.lyricLocation(for: song))

        // 文件缺失容错：文件被删 → 位置 nil 不崩，另一文件不受影响；重新持久化同名恢复。
        try FileManager.default.removeItem(at: XCTUnwrap(restored.artworkLocation(for: song)))
        XCTAssertNil(restored.artworkLocation(for: song))
        XCTAssertNotNil(restored.lyricLocation(for: song))
        restored.persistArtwork(for: song, data: Data("jpeg-bytes".utf8), fileExtension: "jpg")
        XCTAssertNotNil(restored.artworkLocation(for: song))
    }

    func testInvalidMediaPersistLeavesNoTraceAndImportsStayUnchanged() async throws {
        let directory = try sandbox()
        let store = downloads(in: directory)
        let source = directory.appendingPathComponent("External.wav")
        try libraryWave().write(to: source)
        let local = try await store.importFile(source)
        try await store.download(song, from: remote.appendingPathComponent("audio"))
        XCTAssertNotNil(store.localURL(for: song))

        // 本地导入永不落媒体文件（行为不变）；空数据/路径式扩展名/空文本全部静默跳过。
        store.persistArtwork(for: local, data: Data("jpeg-bytes".utf8), fileExtension: "jpg")
        store.persistLyrics(for: local, text: "词")
        store.persistArtwork(for: song, data: Data(), fileExtension: "jpg")
        store.persistArtwork(for: song, data: Data("jpeg-bytes".utf8), fileExtension: "../evil")
        store.persistLyrics(for: song, text: "   \n  ")
        XCTAssertNil(store.artworkLocation(for: local))
        XCTAssertNil(store.lyricLocation(for: local))
        XCTAssertNil(store.artworkLocation(for: song))
        XCTAssertNil(store.lyricLocation(for: song))
        XCTAssertNil(store.loadError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("Covers").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("Lyrics").path))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.localURL(for: song))), libraryWave(1))
    }

    func testRemoveAlbumCascadesTrackMediaFiles() async throws {
        let directory = try sandbox()
        let store = downloads(in: directory)
        let track = CatalogItem(site: .tx, kind: .song, key: "t1", title: "歌t1")
        try store.upsertAlbum(MusicAlbumRecord(id: "tx:album:100", site: .tx, key: "100", title: "Night",
                                               artist: "Singer", artwork: nil, coverFile: nil,
                                               tracks: [MusicAlbumTrack(item: track, state: .downloaded)]))
        try await store.download(track, from: remote)
        store.persistArtwork(for: track, data: Data("jpeg-bytes".utf8), fileExtension: "jpg")
        store.persistLyrics(for: track, text: "[00:01.000]词")
        let cover = try XCTUnwrap(store.artworkLocation(for: track))
        let lyric = try XCTUnwrap(store.lyricLocation(for: track))

        try store.removeAlbum(id: "tx:album:100")
        XCTAssertNil(store.artworkLocation(for: track))
        XCTAssertNil(store.lyricLocation(for: track))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cover.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: lyric.path))
        XCTAssertTrue(store.downloaded.isEmpty)
        XCTAssertTrue(store.albumRecords.isEmpty)
    }
}
