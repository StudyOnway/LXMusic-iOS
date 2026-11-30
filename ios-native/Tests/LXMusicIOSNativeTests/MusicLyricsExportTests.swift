import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import LXMusicIOSNative

@MainActor
final class MusicLyricsExportTests: XCTestCase {
    private let song = CatalogItem(site: .wy, kind: .song, key: "123", title: "歌名", subtitle: "歌手")
    private let raw = "\n[offset:100]\n[00:01.230]原文\n"

    private func sandbox() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func library(_ root: URL) -> MusicLibraryStore {
        MusicLibraryStore(directory: root) { url in
            let temp = root.appendingPathComponent(UUID().uuidString)
            let wave = Data(Array("RIFF".utf8) + [38, 0, 0, 0] + Array("WAVEfmt ".utf8)
                + [16, 0, 0, 0, 1, 0, 1, 0, 0x40, 0x1f, 0, 0, 0x80, 0x3e, 0, 0, 2, 0, 16, 0]
                + Array("data".utf8) + [2, 0, 0, 0, 0, 0])
            try wave.write(to: temp)
            return (temp, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "audio/wav", "Content-Length": String(wave.count)])!)
        }
    }

    func testCopyAndBothExportFormatsUseTheSameRecordingAndLineBreaks() throws {
        let document = LyricLineCache.Entry("[ti:歌名]\\n[00:01.20]第<00:01.40>一句[00:02.30]第二句<br />[00:03][00:04]副歌")
        let expected = "第一句\n第二句\n副歌\n副歌"
        var copied = ""
        LyricLineCopier(write: { copied = $0 }, announce: { _ in }).copy(document.lines)
        XCTAssertEqual(copied, expected)
        for format in LyricExport.allCases {
            let url = try format.write(document, for: song)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            XCTAssertEqual(url.lastPathComponent, "歌名 - 歌手.\(format.rawValue)")
            let contents = try String(contentsOf: url, encoding: .utf8)
            if format == .txt { XCTAssertEqual(contents, expected) }
            else { XCTAssertEqual(contents, "[ti:歌名]\n[00:01.20]第<00:01.40>一句\n[00:02.30]第二句\n[00:03][00:04]副歌") }
        }
    }

    func testPlainLyricsUseTheirOriginalBreaksAndDoNotInventTime() throws {
        let document = LyricLineCache.Entry("第一句\r\n第二句\u{2028}第三句")
        XCTAssertEqual(LyricExport.plainText(document.lines), "第一句\n第二句\n第三句")
        XCTAssertThrowsError(try LyricExport.lrc.write(document, for: song))
    }

    func testUnlistedSongWritesExactRawTextWithoutCreatingEntry() throws {
        let root = try sandbox()
        let store = library(root)
        let url = try store.saveLyrics(for: song, text: raw)
        XCTAssertEqual(url.lastPathComponent, MusicLibraryMedia.lyricName(for: song))
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "Lyrics")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), raw)
        XCTAssertFalse(store.contains(song))
        XCTAssertNil(store.lyricLocation(for: song))
    }

    func testListedSongPersistsAssociationAcrossReload() async throws {
        let root = try sandbox()
        let store = library(root)
        try await store.download(song, from: URL(string: "https://fixture.invalid/song.wav")!, quality: "128k")
        let url = try store.saveLyrics(for: song, text: raw)
        XCTAssertEqual(store.lyricLocation(for: song), url)
        XCTAssertEqual(MusicLibraryStore(directory: root).lyricLocation(for: song), url)
    }

    func testEmptyAndWriteFailureDoNotCreatePartialFile() throws {
        let root = try sandbox()
        let store = library(root)
        XCTAssertThrowsError(try store.saveLyrics(for: song, text: "  \n"))
        let directory = root.appendingPathComponent("Lyrics")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        try Data([0]).write(to: directory)
        XCTAssertThrowsError(try store.saveLyrics(for: song, text: raw))
        XCTAssertEqual(try Data(contentsOf: directory), Data([0]))
    }

    func testIndexConflictRestoresExistingLyrics() async throws {
        let root = try sandbox()
        let store = library(root)
        try await store.download(song, from: URL(string: "https://fixture.invalid/song.wav")!, quality: "128k")
        let url = try store.saveLyrics(for: song, text: raw)
        let index = root.appendingPathComponent("library-v1.json")
        var bytes = try Data(contentsOf: index); bytes.append(32)
        try bytes.write(to: index, options: .atomic)
        XCTAssertThrowsError(try store.saveLyrics(for: song, text: "[00:02]新歌词"))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), raw)
    }
}
