import Foundation
import XCTest
@testable import LXMusicIOSNative

final class MusicLibraryFileLocationsTests: XCTestCase {
    func testAvailabilityRequiresAnExistingRegularAudioFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = directory.appendingPathComponent("song.mp3")
        try Data([1]).write(to: audio)
        let files: [String: MusicLibraryFileLocations] = [
            "present": .init(audio: audio, artwork: directory.appendingPathComponent("missing.jpg")),
            "missing": .init(audio: directory.appendingPathComponent("missing.mp3"), artwork: nil),
            "directory": .init(audio: directory, artwork: nil)
        ]
        XCTAssertEqual(MusicLibraryFileLocations.availableAudio(in: files), ["present"])
        try FileManager.default.removeItem(at: audio)
        XCTAssertEqual(MusicLibraryFileLocations.availableAudio(in: files), [])
    }
}
