import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class MusicAudioDownload: NSObject, URLSessionDownloadDelegate, Sendable {
    private let progress: MusicDownloadManager.Progress?

    init(progress: MusicDownloadManager.Progress?) { self.progress = progress }

    static func fetch(_ url: URL, progress: MusicDownloadManager.Progress?) async throws -> (URL, URLResponse) {
        // shortcut: pausing restarts the current track; add resume data with persistent background downloads.
        let delegate = MusicAudioDownload(progress: progress)
        return try await URLSession.shared.download(for: MusicScriptHTTP.defaultRequest(url), delegate: delegate)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard let progress else { return }
        Task { @MainActor in progress(totalBytesWritten, totalBytesExpectedToWrite) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
