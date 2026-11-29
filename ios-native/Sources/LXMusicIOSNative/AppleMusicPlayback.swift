import Foundation

/// Completed files are kept for this process so clearing a lookup cannot unlink an AVPlayer resource.
@MainActor final class AppleMusicPlayback {
    struct Resource: Sendable {
        let url: URL
        let quality: String
    }
    typealias Prepare = @Sendable (AppleMusicBackend, String, String, URL) async throws -> Resource
    private struct Key: Hashable {
        let source: UUID
        let code: String
        let song: String
        let quality: String
    }
    private struct Work {
        let id: UUID
        let task: Task<Resource, Error>
        var waiters: Set<UUID>
    }
    static let shared = AppleMusicPlayback()
    private static var completed = Set<URL>()
    private let directory: URL
    private let prepare: Prepare
    private let byteLimit: Int
    private var completedBytes = 0
    private var cached = [Key: Resource]()
    private var pending = [Key: Work]()

    init(directory: URL? = nil, byteLimit: Int = 2 * 1024 * 1024 * 1024,
         prepare: @escaping Prepare = AppleMusicPlayback.prepareMedia) {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LXAppleAudio", isDirectory: true)
        self.directory = directory ?? base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        self.byteLimit = byteLimit
        self.prepare = prepare
        if directory == nil {
            let current = self.directory
            Task.detached(priority: .utility) {
                let fm = FileManager.default
                // This singleton owns one session directory; no delivered file is evicted mid-playback.
                for old in (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? [] where old != current {
                    try? fm.removeItem(at: old)
                }
            }
        }
    }

    static func contains(_ url: URL) -> Bool {
        guard completed.contains(url), url.isFileURL,
              url.standardizedFileURL == url.resolvingSymlinksInPath().standardizedFileURL,
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) > 0 else { return false }
        return true
    }

    func resolve(script: MusicScript, songID: String, quality: String, backend: AppleMusicBackend) async throws -> Resource {
        try Task.checkCancellation()
        let key = Key(source: script.id, code: script.code, song: songID, quality: quality)
        if let resource = cached[key], Self.contains(resource.url) { return resource }
        let waiter = UUID()
        let work: Work
        if var existing = pending[key] {
            existing.waiters.insert(waiter)
            pending[key] = existing
            work = existing
        } else {
            // shortcut: retain delivered files for the session; use resource leases before adding live eviction.
            let reservation = min(byteLimit, 512 * 1024 * 1024)
            guard reservation <= byteLimit - completedBytes - pending.count * reservation else {
                throw MusicScriptError("Apple Music 临时空间已满，请重新启动应用。")
            }
            let destination = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("partial")
            let prepare = self.prepare
            let task = Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                do {
                    let result = try await prepare(backend, songID, quality, destination)
                    try Task.checkCancellation()
                    guard result.url.isFileURL else { return result }
                    guard result.url == destination else { throw MusicLibraryError.invalidURL }
                    let finished = destination.deletingPathExtension().appendingPathExtension("m4a")
                    try FileManager.default.moveItem(at: destination, to: finished)
                    return Resource(url: finished, quality: result.quality)
                } catch {
                    try? FileManager.default.removeItem(at: destination)
                    throw error
                }
            }
            work = Work(id: UUID(), task: task, waiters: [waiter])
            pending[key] = work
        }
        return try await withTaskCancellationHandler {
            defer { release(key, workID: work.id, waiter: waiter) }
            let result = try await work.task.value
            try Task.checkCancellation()
            guard pending[key]?.id == work.id else { throw CancellationError() }
            if result.url.isFileURL, !Self.completed.contains(result.url) {
                let size = try result.url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard size.isRegularFile == true, let count = size.fileSize, count > 0,
                      count <= byteLimit - completedBytes else {
                    try? FileManager.default.removeItem(at: result.url)
                    throw MusicScriptError("Apple Music 临时文件超出空间限制。")
                }
                completedBytes += count
                Self.completed.insert(result.url)
                cached[key] = result
            }
            return result
        } onCancel: {
            Task { @MainActor [weak self] in self?.release(key, workID: work.id, waiter: waiter) }
        }
    }

    private func release(_ key: Key, workID: UUID, waiter: UUID) {
        guard var work = pending[key], work.id == workID else { return }
        work.waiters.remove(waiter)
        if work.waiters.isEmpty {
            pending.removeValue(forKey: key)
            cancel(work)
        } else { pending[key] = work }
    }

    private func cancel(_ work: Work) {
        work.task.cancel()
        Task {
            if let result = try? await work.task.value, result.url.isFileURL,
               !Self.completed.contains(result.url) {
                try? FileManager.default.removeItem(at: result.url)
            }
        }
    }

    func invalidate(sourceID: UUID? = nil, songID: String? = nil) {
        func matches(_ key: Key) -> Bool {
            (sourceID == nil || key.source == sourceID) && (songID == nil || key.song == songID)
        }
        for (key, work) in pending where matches(key) {
            cancel(work)
            pending.removeValue(forKey: key)
        }
        cached = cached.filter { !matches($0.key) }
    }

    nonisolated private static func prepareMedia(_ backend: AppleMusicBackend, _ songID: String,
                                                 _ quality: String, _ destination: URL) async throws -> Resource {
        let media = try await backend.media(songID: songID, quality: quality)
        guard media.isHLS else {
            try await backend.validateDirect(media)
            return Resource(url: media.url, quality: media.quality)
        }
        try await AppleMusicPreparation.prepare(url: media.url, quality: media.quality, destination: destination,
            load: { try await backend.load(url: $0, range: $1, limit: $2) },
            template: { try await backend.template(media: media, uri: $0) })
        return Resource(url: destination, quality: media.quality)
    }
}
