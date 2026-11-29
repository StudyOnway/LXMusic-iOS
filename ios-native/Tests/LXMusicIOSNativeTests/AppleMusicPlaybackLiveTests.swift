import XCTest
@testable import LXMusicIOSNative

final class AppleMusicPlaybackLiveTests: XCTestCase, @unchecked Sendable {
    func testAuthorizedSourcePreparesCompleteAudio() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let scriptPath = environment["LX_APPLE_SCRIPT_PATH"], let outputPath = environment["LX_APPLE_OUTPUT_PATH"] else {
            throw XCTSkip("Requires an explicitly supplied source script and output path")
        }
        let script = try MusicScript.preview(Data(contentsOf: URL(fileURLWithPath: scriptPath)), origin: "local-validation")
        let backend = try XCTUnwrap(AppleMusicBackend(script: script))
        let quality = environment["LX_APPLE_QUALITY"] ?? "flac"
        let media = try await backend.media(songID: environment["LX_APPLE_SONG_ID"] ?? "1544494392", quality: quality)
        let output = URL(fileURLWithPath: outputPath)
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard media.isHLS else { throw XCTSkip("This sample returned a direct media URL") }
        try await AppleMusicPreparation.prepare(url: media.url, quality: quality, destination: output,
            load: { try await backend.load(url: $0, range: $1, limit: $2) },
            template: { try await backend.template(media: media, uri: $0) })
        let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        XCTAssertGreaterThan(size, 1024)
        print("Apple native preparation succeeded: \(quality), \(size) bytes")
    }
}
