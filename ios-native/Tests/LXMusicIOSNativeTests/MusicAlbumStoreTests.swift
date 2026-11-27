import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LXMusicIOSNative

// 与 MusicLibraryStoreTests 相同的可播放 WAV 字节（RIFF + 16 位单声道 PCM）。
private func albumWave(_ sample: UInt8 = 0) -> Data {
    Data(Array("RIFF".utf8) + [38, 0, 0, 0] + Array("WAVEfmt ".utf8)
         + [16, 0, 0, 0, 1, 0, 1, 0, 0x40, 0x1f, 0, 0, 0x80, 0x3e, 0, 0, 2, 0, 16, 0]
         + Array("data".utf8) + [2, 0, 0, 0, sample, 0])
}

/// 线程安全的解析调用记录（解析闭包是 @Sendable）。
private final class ResolveCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    func record(_ value: String) {
        lock.lock(); defer { lock.unlock() }
        items.append(value)
    }

    var all: [String] {
        lock.lock(); defer { lock.unlock() }
        return items
    }

    func count(_ value: String) -> Int { all.filter { $0 == value }.count }
}

@available(iOS 15, *)
@MainActor
final class MusicAlbumStoreTests: XCTestCase {
    private let album = CatalogItem(site: .tx, kind: .album, key: "100", title: "Night", subtitle: "Singer")

    func testMissingAudioIsReconciledAndReDownloaded() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let calls = ResolveCalls()
        let albums = albumStore(directory: directory, library: library, calls: calls)
        let item = song("t1")
        try await albums.addAlbumToLibrary(album, tracks: [item])
        try FileManager.default.removeItem(at: XCTUnwrap(library.localURL(for: item)))
        try await library.reconcileAlbumFiles()
        XCTAssertEqual(library.albumRecord(id: album.id)?.tracks.first?.state, .pending)
        try await albums.addAlbumToLibrary(album, tracks: [item])
        XCTAssertNotNil(library.localURL(for: item))
        XCTAssertEqual(calls.all.count, 2)
        // Re-adding must also detect deletion without a preceding UI reconciliation.
        try FileManager.default.removeItem(at: XCTUnwrap(library.localURL(for: item)))
        try await albums.addAlbumToLibrary(album, tracks: [item])
        XCTAssertEqual(calls.all.count, 3)
        XCTAssertEqual(library.albumRecord(id: album.id)?.tracks.first?.state, .downloaded)
    }

    func testDifferentAlbumsShareQueueAndKeepIndependentRemovalProtection() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let albums = MusicAlbumStore(library: library, coversDirectory: directory.appendingPathComponent("Covers"),
                                    resolve: { item, quality in
                                        try await Task.sleep(nanoseconds: 30_000_000)
                                        return (URL(string: "https://album.invalid/\(item.key)")!, quality)
                                    }, quality: { "320k" })
        let other = CatalogItem(site: .tx, kind: .album, key: "200", title: "Other")
        let a = Task { try await albums.addAlbumToLibrary(album, tracks: [song("a1"), song("a2")]) }
        while !albums.isDownloading(album.id) { await Task.yield() }
        let b = Task { try await albums.addAlbumToLibrary(other, tracks: [song("b1")]) }
        while !albums.isDownloading(other.id) { await Task.yield() }
        XCTAssertThrowsError(try albums.removeAlbum(album.id))
        XCTAssertThrowsError(try albums.removeAlbum(other.id))
        XCTAssertEqual(albums.downloads.jobs.count, 3)
        try await a.value
        try await b.value
        XCTAssertEqual(library.downloaded.count, 3)
        XCTAssertFalse(albums.isDownloading(album.id))
        XCTAssertFalse(albums.isDownloading(other.id))
    }

    func testCancelledAlbumDoesNotDownloadRemainingTracks() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let calls = ResolveCalls()
        let albums = MusicAlbumStore(library: library, coversDirectory: directory.appendingPathComponent("Covers"),
                                    resolve: { item, quality in
                                        calls.record(item.key)
                                        try await Task.sleep(nanoseconds: 60_000_000_000)
                                        return (URL(string: "https://album.invalid/\(item.key)")!, quality)
                                    }, quality: { "320k" })
        let task = Task { try await albums.addAlbumToLibrary(album, tracks: [song("a"), song("b")]) }
        while calls.all.isEmpty { await Task.yield() }
        task.cancel()
        try await task.value
        while albums.downloads.activeID != nil { await Task.yield() }
        XCTAssertEqual(calls.all, ["a"])
        XCTAssertTrue(library.downloaded.isEmpty)
        XCTAssertFalse(albums.isDownloading(album.id))
        XCTAssertEqual(albums.albumTrackStates(album.id)?.map(\.state), [.pending, .pending])
        try albums.removeAlbum(album.id)
    }

    func testUpgradeDowngradeDoesNotReplaceBetterExistingFile() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let item = song("t1")
        try await library.download(item, from: URL(string: "https://album.invalid/t1")!, quality: "320k")
        let old = try XCTUnwrap(library.localURL(for: item))
        let albums = MusicAlbumStore(library: library, coversDirectory: directory.appendingPathComponent("Covers"),
                                    resolve: { _, _ in (URL(string: "https://album.invalid/lower")!, "128k") },
                                    quality: { "flac" })
        let id = albums.downloads.enqueue(item, quality: "flac")
        do { try await albums.downloads.wait(for: id); XCTFail("Expected rejected downgrade") } catch {}
        XCTAssertEqual(library.localURL(for: item), old)
        XCTAssertEqual(library.downloadedQuality(for: item), "320k")
        XCTAssertEqual(albums.downloads.jobs.first?.state, .failed)
    }

    private func song(_ key: String, artwork: URL? = nil) -> CatalogItem {
        CatalogItem(site: .tx, kind: .song, key: key, title: "歌\(key)", subtitle: "Singer", album: "Night", artwork: artwork)
    }

    private func sandbox() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    // 现有 MusicLibraryStore.download 管线的假 fetch：除这些失败路径外都返回一段 WAV。
    private func downloads(in directory: URL) -> MusicLibraryStore {
        MusicLibraryStore(directory: directory) { url in
            let temporary = directory.appendingPathComponent("transfer-\(UUID().uuidString)")
            let name = url.lastPathComponent
            let bytes: Data = switch name {
            case "empty": Data()
            case "html": Data("<html>not a media file</html>".utf8)
            default: albumWave(1)
            }
            try bytes.write(to: temporary)
            let length = name == "short" ? bytes.count + 10 : bytes.count
            let status = name == "denied" ? 403 : 200
            return (temporary, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                               headerFields: ["Content-Length": "\(length)"])!)
        }
    }

    private func audioFiles(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("Audio").path).sorted()
    }

    // URL 解析依赖的 mock：记录每次解析；同一曲目第二次解析起改走 “-fixed” 路径（成功），
    // 因此「denied」曲目首下失败、重试成功。
    private func albumStore(directory: URL, library: MusicLibraryStore, calls: ResolveCalls,
                            quality: String = "320k", fetchCover: MusicAlbumStore.CoverFetch? = nil,
                            fetchLyrics: MusicAlbumStore.LyricFetch? = nil) -> MusicAlbumStore {
        MusicAlbumStore(library: library, coversDirectory: directory.appendingPathComponent("Covers"),
                        resolve: { item, resolved in
                            let call = "\(resolved) \(item.key)"
                            calls.record(call)
                            let suffix = calls.count(call) > 1 ? "-fixed" : ""
                            return (URL(string: "https://album.invalid/\(item.key)\(suffix)")!, resolved)
                        },
                        quality: { quality }, fetchCover: fetchCover, fetchLyrics: fetchLyrics)
    }

    // MARK: 整张添加（FR-020/FR-022，音质来自注入的 preferences.downloadQuality）

    func testAddAlbumDownloadsEveryTrackAtCurrentQualityAndPersistsAcrossRelaunch() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let calls = ResolveCalls()
        let albums = albumStore(directory: directory, library: library, calls: calls)
        let tracks = [song("t1"), song("t2"), song("t3")]

        try await albums.addAlbumToLibrary(album, tracks: tracks)

        XCTAssertEqual(calls.all, ["320k t1", "320k t2", "320k t3"])
        XCTAssertEqual(albums.albums.map(\.id), [album.id])
        XCTAssertEqual(albums.albumTrackStates(album.id)?.map(\.state), [.downloaded, .downloaded, .downloaded])
        XCTAssertEqual(Set(library.downloaded.map(\.id)), Set(tracks.map(\.id)))
        for track in tracks {
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(library.localURL(for: track))), albumWave(1))
        }

        let restored = MusicLibraryStore(directory: directory)
        XCTAssertNil(restored.loadError)
        XCTAssertEqual(restored.albumRecords.count, 1)
        XCTAssertEqual(restored.albumRecord(id: album.id)?.tracks.map(\.state), [.downloaded, .downloaded, .downloaded])
        XCTAssertEqual(Set(restored.downloaded.map(\.id)), Set(tracks.map(\.id)))
        XCTAssertNil(restored.albumRecord(id: album.id)?.coverFile)
    }

    // MARK: 失败标记、不阻断、单首重试（FR-023）

    func testFailedTrackIsMarkedDoesNotBlockTheRestAndRetrySucceeds() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let calls = ResolveCalls()
        let albums = albumStore(directory: directory, library: library, calls: calls)
        let tracks = [song("t1"), song("denied"), song("t3")]

        try await albums.addAlbumToLibrary(album, tracks: tracks)

        XCTAssertEqual(calls.all, ["320k t1", "320k denied", "320k t3"])
        XCTAssertEqual(albums.albumTrackStates(album.id)?.map(\.state), [.downloaded, .failed, .downloaded])

        // 单首重试：第二次解析改走 -fixed 路径（mock 里成功）。
        try await albums.retryAlbumTrack(album.id, track: tracks[1])
        XCTAssertEqual(albums.albumTrackStates(album.id)?.map(\.state), [.downloaded, .downloaded, .downloaded])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(library.localURL(for: tracks[1]))), albumWave(1))

        // 未知专辑或专辑里没有的曲目 → missingAlbum。
        do { try await albums.retryAlbumTrack("tx:album:absent", track: tracks[0]); XCTFail("Expected missingAlbum") } catch {}
        do { try await albums.retryAlbumTrack(album.id, track: song("unknown")); XCTFail("Expected missingAlbum") } catch {}
    }

    func testRetryFailureKeepsFailedStateAndRethrows() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let albums = MusicAlbumStore(library: library, coversDirectory: directory.appendingPathComponent("Covers"),
                                     resolve: { _, quality in (URL(string: "https://album.invalid/denied")!, quality) },
                                     quality: { "128k" })

        try await albums.addAlbumToLibrary(album, tracks: [song("t1")])
        XCTAssertEqual(albums.albumTrackStates(album.id)?.map(\.state), [.failed])
        XCTAssertTrue(library.downloaded.isEmpty)

        do { try await albums.retryAlbumTrack(album.id, track: song("t1")); XCTFail("Expected rethrow") } catch {}
        XCTAssertEqual(albums.albumTrackStates(album.id)?.map(\.state), [.failed])
        XCTAssertTrue(library.downloaded.isEmpty)
    }

    // MARK: 续传幂等（FR-024）

    func testReAddingTheSameAlbumSkipsFinishedTracksAndResumesTheRest() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let calls = ResolveCalls()
        let albums = albumStore(directory: directory, library: library, calls: calls)
        let tracks = [song("t1"), song("denied"), song("t3")]

        try await albums.addAlbumToLibrary(album, tracks: tracks)
        XCTAssertEqual(albums.albumTrackStates(album.id)?.map(\.state), [.downloaded, .failed, .downloaded])
        XCTAssertEqual(calls.all.count, 3)

        // 再次添加：只有失败曲目被重新解析下载；已完成曲目不重下、条目不重复。
        try await albums.addAlbumToLibrary(album, tracks: tracks)
        XCTAssertEqual(calls.all.count, 4)
        XCTAssertEqual(calls.count("320k denied"), 2)
        XCTAssertEqual(albums.albumTrackStates(album.id)?.map(\.state), [.downloaded, .downloaded, .downloaded])
        XCTAssertEqual(library.downloaded.count, 3)

        // 第三次添加：全部已完成，不再发生任何解析（完全幂等）。
        try await albums.addAlbumToLibrary(album, tracks: tracks)
        XCTAssertEqual(calls.all.count, 4)
        XCTAssertEqual(library.downloaded.count, 3)
    }

    func testTrackAlreadyDownloadedAsSingleIsCountedAndSkippedByAlbumAdd() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let calls = ResolveCalls()
        let albums = albumStore(directory: directory, library: library, calls: calls)
        let single = song("t1")
        try await library.download(single, from: URL(string: "https://album.invalid/t1")!)

        // t1 已在资料库 → 直接计为已下载，不再解析；其余曲目正常下载。
        try await albums.addAlbumToLibrary(album, tracks: [single, song("t2")])
        XCTAssertEqual(calls.all, ["320k t2"])
        XCTAssertEqual(albums.albumTrackStates(album.id)?.map(\.state), [.downloaded, .downloaded])
        XCTAssertEqual(library.downloaded.count, 2)
    }

    // MARK: 整张移除（FR-025：级联删文件与条目，同步「已下载」列表）

    func testAlbumDownloadStoresDeliveredQualityInsteadOfRequestedQuality() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let albums = MusicAlbumStore(library: library, coversDirectory: directory.appendingPathComponent("Covers"),
                                     resolve: { _, _ in (URL(string: "https://album.invalid/song")!, "128k") },
                                     quality: { "master" })
        let track = song("t1")
        try await albums.addAlbumToLibrary(album, tracks: [track])
        XCTAssertEqual(library.downloadedQuality(for: track), "128k")
        XCTAssertNotNil(library.localURL(for: track, quality: "128k"))
        XCTAssertNil(library.localURL(for: track, quality: "master"))
    }

    func testCannotRemoveAlbumWhileDownloadIsInFlight() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let albums = MusicAlbumStore(library: library, coversDirectory: directory.appendingPathComponent("Covers"),
                                     resolve: { _, _ in
                                         try await Task.sleep(nanoseconds: 60_000_000_000)
                                         return (URL(string: "https://album.invalid/song")!, "320k")
                                     }, quality: { "320k" })
        let task = Task { try await albums.addAlbumToLibrary(album, tracks: [song("t1")]) }
        while !albums.isDownloading(album.id) { await Task.yield() }
        XCTAssertThrowsError(try albums.removeAlbum(album.id))
        XCTAssertNotNil(library.albumRecord(id: album.id))
        task.cancel()
        try await task.value
        try albums.removeAlbum(album.id)
        XCTAssertNil(library.albumRecord(id: album.id))
    }

    func testRemoveAlbumCascadesTrackFilesEntriesDownloadedListAndCover() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let calls = ResolveCalls()
        let artworkAlbum = CatalogItem(site: .tx, kind: .album, key: "100", title: "Night", subtitle: "Singer",
                                       artwork: URL(string: "https://album.invalid/cover.jpg")!)
        let fetchCover: MusicAlbumStore.CoverFetch = { _ in (Data("jpeg-bytes".utf8), "jpg") }
        let albums = albumStore(directory: directory, library: library, calls: calls, fetchCover: fetchCover)
        let tracks = [song("t1"), song("t2")]
        try await albums.addAlbumToLibrary(artworkAlbum, tracks: tracks)

        let unrelated = song("s1")
        try await library.download(unrelated, from: URL(string: "https://album.invalid/s1")!)

        let trackFiles = tracks.compactMap { library.localURL(for: $0)?.lastPathComponent }
        XCTAssertEqual(trackFiles.count, 2)
        let cover = try XCTUnwrap(albums.albumCoverLocation(artworkAlbum.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cover.path))

        try albums.removeAlbum(artworkAlbum.id)
        XCTAssertTrue(albums.albums.isEmpty)
        XCTAssertNil(albums.albumTrackStates(artworkAlbum.id))
        XCTAssertEqual(library.downloaded.map(\.id), [unrelated.id])
        XCTAssertEqual(try audioFiles(in: directory),
                       [try XCTUnwrap(library.localURL(for: unrelated)).lastPathComponent])
        for file in trackFiles {
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("Audio/\(file)").path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cover.path))
        XCTAssertThrowsError(try albums.removeAlbum(artworkAlbum.id))

        // 不相关的单曲不受影响，仍可读。
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(library.localURL(for: unrelated))), albumWave(1))
    }

    // MARK: 单曲路径与专辑互不影响（FR-026/AC-017 隔离证明）

    func testSingleDownloadNeverCreatesAlbumButReconcilesExistingTrackState() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let calls = ResolveCalls()
        let albums = albumStore(directory: directory, library: library, calls: calls)

        // (a) 单曲下载不创建任何专辑记录。
        let single = song("t1")
        try await library.download(single, from: URL(string: "https://album.invalid/t1")!)
        XCTAssertTrue(albums.albums.isEmpty)
        XCTAssertTrue(MusicLibraryStore(directory: directory).albumRecords.isEmpty)

        // (b) 专辑存在时，无关单曲下载不改写专辑记录。
        let track = song("t2")
        try await albums.addAlbumToLibrary(album, tracks: [track])
        let record = try XCTUnwrap(albums.albums.first)
        try await library.download(song("s9"), from: URL(string: "https://album.invalid/s9")!)
        XCTAssertEqual(albums.albums.first, record)

        // (c) 专辑内单曲添加成功立即对齐状态，再次添加整张专辑不重复解析。
        let failing = song("denied")
        try await albums.addAlbumToLibrary(album, tracks: [track, failing])
        XCTAssertEqual(albums.albumTrackStates(album.id)?.map(\.state), [.downloaded, .failed])
        let before = try XCTUnwrap(albums.albums.first)

        try await library.download(failing, from: URL(string: "https://album.invalid/fixed")!)
        XCTAssertEqual(albums.albums.first?.id, before.id)
        XCTAssertEqual(albums.albums.first?.tracks.map(\.item), before.tracks.map(\.item))
        XCTAssertEqual(albums.albumTrackStates(album.id)?.map(\.state), [.downloaded, .downloaded])

        try await albums.addAlbumToLibrary(album, tracks: [track, failing])
        XCTAssertEqual(albums.albumTrackStates(album.id)?.map(\.state), [.downloaded, .downloaded])
        XCTAssertEqual(calls.count("320k denied"), 1)
    }

    // MARK: 清单向兼容（旧 library-v1.json 无 albums 字段仍能解码并可继续扩展）

    func testLegacyManifestWithoutAlbumFieldDecodesAndStaysExtensible() async throws {
        let directory = try sandbox()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacy = Data(#"""
        {"entries":[{"origin":"download","item":{"site":"tx","kind":"song","key":"123","title":"Example","subtitle":"Singer","album":"Album","artwork":null,"fields":{}},"file":{"id":"11111111-2222-3333-4444-555555555555","format":"wav"}}],"playlists":[{"id":"22222222-3333-4444-5555-666666666666","name":"Mix","songs":[]}]}
        """#.utf8)
        try legacy.write(to: directory.appendingPathComponent("library-v1.json"))

        let library = downloads(in: directory)
        XCTAssertNil(library.loadError)
        XCTAssertTrue(library.albumRecords.isEmpty)
        XCTAssertEqual(library.downloaded.count, 1)
        XCTAssertEqual(library.playlists.map(\.name), ["Mix"])

        // 在旧清单之上继续添加专辑：旧条目与歌单保持完整，专辑记录落在同一清单。
        let calls = ResolveCalls()
        let albums = albumStore(directory: directory, library: library, calls: calls)
        try await albums.addAlbumToLibrary(album, tracks: [song("t1")])

        let restored = MusicLibraryStore(directory: directory)
        XCTAssertNil(restored.loadError)
        XCTAssertEqual(restored.playlists.map(\.name), ["Mix"])
        XCTAssertEqual(restored.downloaded.map(\.key).sorted(), ["123", "t1"])
        XCTAssertEqual(restored.albumRecord(id: album.id)?.tracks.map(\.state), [.downloaded])
    }

    // MARK: 封面缓存（FR-022/AC 系：封面下载缓存到本地）

    func testCoverDownloadIsCachedLocallyReusedAndSurvivesRelaunch() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let calls = ResolveCalls()
        let coverCalls = ResolveCalls()
        let artworkAlbum = CatalogItem(site: .tx, kind: .album, key: "100", title: "Night", subtitle: "Singer",
                                       artwork: URL(string: "https://album.invalid/cover.jpg")!)
        let fetchCover: MusicAlbumStore.CoverFetch = { _ in
            coverCalls.record("cover")
            return (Data("jpeg-bytes".utf8), "jpg")
        }
        let albums = albumStore(directory: directory, library: library, calls: calls, fetchCover: fetchCover)

        try await albums.addAlbumToLibrary(artworkAlbum, tracks: [song("t1")])
        XCTAssertEqual(coverCalls.all, ["cover"])
        let cover = try XCTUnwrap(albums.albumCoverLocation(artworkAlbum.id))
        XCTAssertTrue(cover.path.contains("Covers"))
        XCTAssertEqual(cover.pathExtension, "jpg")
        XCTAssertEqual(try Data(contentsOf: cover), Data("jpeg-bytes".utf8))

        // 再次添加：封面已缓存，不重复抓取。
        try await albums.addAlbumToLibrary(artworkAlbum, tracks: [song("t1")])
        XCTAssertEqual(coverCalls.all, ["cover"])

        // 重启后仍可定位同一封面文件。
        let restored = MusicAlbumStore(library: MusicLibraryStore(directory: directory),
                                       coversDirectory: directory.appendingPathComponent("Covers"),
                                       resolve: { _, quality in (URL(string: "https://album.invalid/x")!, quality) },
                                       quality: { "128k" })
        XCTAssertEqual(restored.albumCoverLocation(artworkAlbum.id)?.lastPathComponent, cover.lastPathComponent)
    }

    func testCoverFetchFailureDoesNotBlockAlbumAdd() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let calls = ResolveCalls()
        let artworkAlbum = CatalogItem(site: .tx, kind: .album, key: "100", title: "Night", subtitle: "Singer",
                                       artwork: URL(string: "https://album.invalid/cover.jpg")!)
        let fetchCover: MusicAlbumStore.CoverFetch = { _ in throw URLError(.badURL) }
        let albums = albumStore(directory: directory, library: library, calls: calls, fetchCover: fetchCover)

        try await albums.addAlbumToLibrary(artworkAlbum, tracks: [song("t1")])
        XCTAssertEqual(albums.albumTrackStates(artworkAlbum.id)?.map(\.state), [.downloaded])
        XCTAssertNil(albums.albums.first?.coverFile)
        XCTAssertNil(albums.albumCoverLocation(artworkAlbum.id))
        XCTAssertEqual(library.downloaded.count, 1)
    }

    // MARK: 非法入参（显式「添加到资料库」之外不产生任何副作用）

    func testAddAlbumRejectsInvalidAlbumsAndTracksWithoutPersistingAnything() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let calls = ResolveCalls()
        let albums = albumStore(directory: directory, library: library, calls: calls)

        let notAlbum = CatalogItem(site: .tx, kind: .song, key: "100", title: "Night")
        do { try await albums.addAlbumToLibrary(notAlbum, tracks: [song("t1")]); XCTFail("Expected notSong") } catch {}
        do { try await albums.addAlbumToLibrary(album, tracks: []); XCTFail("Expected notSong") } catch {}
        do { try await albums.addAlbumToLibrary(album, tracks: [album]); XCTFail("Expected notSong") } catch {}
        let local = CatalogItem(site: .kw, kind: .song, key: "local:abc", title: "Local")
        do { try await albums.addAlbumToLibrary(album, tracks: [song("t1"), local]); XCTFail("Expected notSong") } catch {}

        XCTAssertTrue(albums.albums.isEmpty)
        XCTAssertTrue(library.downloaded.isEmpty)
        XCTAssertTrue(calls.all.isEmpty)

        // 重复曲目按曲目 id 去重，只解析下载一次。
        try await albums.addAlbumToLibrary(album, tracks: [song("t1"), song("t1")])
        XCTAssertEqual(albums.albumTrackStates(album.id)?.count, 1)
        XCTAssertEqual(calls.all, ["320k t1"])
    }

    // MARK: 下载附加媒体持久化（T7：封面/歌词随专辑下载落盘，失败静默不阻塞）

    func testAlbumDownloadPersistsTrackArtworkAndLyricsAndRemovalCascadesThem() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let calls = ResolveCalls()
        let coverCalls = ResolveCalls()
        let lyricCalls = ResolveCalls()
        let fetchCover: MusicAlbumStore.CoverFetch = { url in
            coverCalls.record(url.lastPathComponent)
            return (Data("jpeg-\(url.lastPathComponent)".utf8), "jpg")
        }
        let fetchLyrics: MusicAlbumStore.LyricFetch = { item in
            lyricCalls.record(item.key)
            return "[00:01.000]\(item.title)歌词"
        }
        let albums = albumStore(directory: directory, library: library, calls: calls,
                                fetchCover: fetchCover, fetchLyrics: fetchLyrics)
        // t1 有封面 URL；t2 无封面 URL → 只落歌词；denied 首下失败不落媒体，重试成功后落一次。
        let tracks = [song("t1", artwork: URL(string: "https://album.invalid/t1-cover.jpg")!), song("t2"), song("denied")]
        try await albums.addAlbumToLibrary(album, tracks: tracks)

        XCTAssertEqual(albums.albumTrackStates(album.id)?.map(\.state), [.downloaded, .downloaded, .failed])
        XCTAssertEqual(coverCalls.all, ["t1-cover.jpg"])
        XCTAssertEqual(lyricCalls.all, ["t1", "t2"])
        let t1 = tracks[0], t2 = tracks[1]
        let cover = try XCTUnwrap(library.artworkLocation(for: t1))
        XCTAssertEqual(cover.lastPathComponent, "tx%3Asong%3At1.jpg")
        XCTAssertEqual(try Data(contentsOf: cover), Data("jpeg-t1-cover.jpg".utf8))
        XCTAssertNil(library.artworkLocation(for: t2))
        XCTAssertEqual(try String(contentsOf: XCTUnwrap(library.lyricLocation(for: t1)), encoding: .utf8),
                       "[00:01.000]歌t1歌词")
        XCTAssertNil(library.artworkLocation(for: tracks[2]))
        XCTAssertNil(library.lyricLocation(for: tracks[2]))

        // 失败曲目重试成功后补齐媒体（denied 无封面 URL，只落歌词）；已完成曲目重试被跳过。
        try await albums.retryAlbumTrack(album.id, track: tracks[2])
        XCTAssertEqual(albums.albumTrackStates(album.id)?.map(\.state), [.downloaded, .downloaded, .downloaded])
        XCTAssertEqual(coverCalls.all, ["t1-cover.jpg"])
        XCTAssertEqual(lyricCalls.all, ["t1", "t2", "denied"])
        XCTAssertNotNil(library.lyricLocation(for: tracks[2]))

        // 整张移除级联删除曲目封面/歌词文件（与音频、条目、专辑记录一起）。
        try albums.removeAlbum(album.id)
        XCTAssertNil(library.artworkLocation(for: t1))
        XCTAssertNil(library.lyricLocation(for: t1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cover.path))
        XCTAssertTrue(albums.albums.isEmpty)
        XCTAssertTrue(library.downloaded.isEmpty)
    }

    func testLyricAndCoverFetchFailuresNeverBlockAlbumTrackDownloads() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let calls = ResolveCalls()
        let fetchCover: MusicAlbumStore.CoverFetch = { _ in throw URLError(.badURL) }
        let fetchLyrics: MusicAlbumStore.LyricFetch = { _ in throw BuiltinLyricsError.noLyrics }
        let albums = albumStore(directory: directory, library: library, calls: calls,
                                fetchCover: fetchCover, fetchLyrics: fetchLyrics)
        let track = song("t1", artwork: URL(string: "https://album.invalid/t1-cover.jpg")!)

        try await albums.addAlbumToLibrary(album, tracks: [track])

        XCTAssertEqual(albums.albumTrackStates(album.id)?.map(\.state), [.downloaded])
        XCTAssertEqual(library.downloaded.count, 1)
        XCTAssertNotNil(library.localURL(for: track))
        XCTAssertNil(library.artworkLocation(for: track))
        XCTAssertNil(library.lyricLocation(for: track))
        XCTAssertNil(library.loadError)
    }

    // 单曲链路复用同一持久化入口（MusicSession.download 的接线与之相同，session 受 UIKit
    // 门禁无法在 Linux 实例化）：媒体落盘、专辑记录不受影响、已持久化不重复抓取。
    func testSingleDownloadMediaPersistenceReusesSamePathWithoutAlbumRecords() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let coverCalls = ResolveCalls()
        let lyricCalls = ResolveCalls()
        let albums = albumStore(directory: directory, library: library, calls: ResolveCalls(),
                                fetchCover: { _ in
                                    coverCalls.record("cover")
                                    return (Data("jpeg-bytes".utf8), "jpg")
                                },
                                fetchLyrics: { _ in
                                    lyricCalls.record("lyric")
                                    return "[00:01.000]词"
                                })
        let single = song("t1", artwork: URL(string: "https://album.invalid/t1-cover.jpg")!)
        try await library.download(single, from: URL(string: "https://album.invalid/t1")!)

        await albums.persistDownloadedMedia(single)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(library.artworkLocation(for: single))), Data("jpeg-bytes".utf8))
        XCTAssertNotNil(library.lyricLocation(for: single))
        XCTAssertTrue(albums.albums.isEmpty)

        await albums.persistDownloadedMedia(single)
        XCTAssertEqual(coverCalls.all, ["cover"])
        XCTAssertEqual(lyricCalls.all, ["lyric"])
    }

    func testKuwoDownloadsResolveMissingOrFailedArtworkAndPersistItForOfflineUse() async throws {
        let directory = try sandbox()
        let library = downloads(in: directory)
        let coverCalls = ResolveCalls()
        let resolver = MusicArtworkResolver(transport: { request in
            (Data("http://img1.kwcdn.kuwo.cn/recovered.jpg".utf8),
             HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let albums = MusicAlbumStore(library: library, coversDirectory: directory.appendingPathComponent("Covers"),
                                     resolve: { _, quality in (URL(string: "https://album.invalid/song")!, quality) }, quality: { "320k" },
                                     fetchCover: { url in
                                         coverCalls.record(url.absoluteString)
                                         if url.lastPathComponent == "expired.jpg" { throw URLError(.fileDoesNotExist) }
                                         return (Data("jpeg-recovered".utf8), "jpg")
                                     }, artworkResolver: resolver)
        let items = [CatalogItem(site: .kw, kind: .song, key: "668801544", title: "Missing"),
                     CatalogItem(site: .kw, kind: .song, key: "651621673", title: "Expired",
                                 artwork: URL(string: "https://img1.kuwo.cn/expired.jpg"))]
        for item in items {
            try await library.download(item, from: URL(string: "https://album.invalid/song")!)
            await albums.persistDownloadedMedia(item)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(library.artworkLocation(for: item))), Data("jpeg-recovered".utf8))
            await albums.persistDownloadedMedia(item)
        }
        XCTAssertEqual(coverCalls.all, ["https://img1.kuwo.cn/recovered.jpg", "https://img1.kuwo.cn/expired.jpg", "https://img1.kuwo.cn/recovered.jpg"])
        let restored = MusicLibraryStore(directory: directory)
        for item in items { XCTAssertNotNil(restored.artworkLocation(for: item)) }
    }
}
