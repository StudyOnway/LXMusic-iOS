import Foundation

/// 断点恢复档案：记录退出时的队列、曲目与进度，下次启动恢复队列但不自动播放。
struct MusicPlaybackResumeArchive: Codable, Equatable {
    var items: [CatalogItem]
    var index: Int
    var position: Double
    var savedAt: Date
}

/// 队列只在改变时写入，进度以关联队列版本的小记录更新；旧 v1 档案仍可读取。
enum MusicPlaybackResume {
    static let storageKey = "music.playbackResume.v1"
    static let progressKey = "music.playbackResume.progress.v1"

    private struct StoredQueue: Codable {
        let revision: UUID
        let archive: MusicPlaybackResumeArchive
    }

    private struct Progress: Codable {
        let revision: UUID
        let index: Int
        let position: Double
        let savedAt: Date
    }

    @discardableResult
    static func save(_ archive: MusicPlaybackResumeArchive, defaults: UserDefaults = .standard) -> UUID? {
        guard !archive.items.isEmpty, archive.items.indices.contains(archive.index),
              archive.position.isFinite, archive.position >= 0 else { return nil }
        let revision = UUID()
        guard let data = try? JSONEncoder().encode(StoredQueue(revision: revision, archive: archive)) else { return nil }
        defaults.set(data, forKey: storageKey)
        defaults.removeObject(forKey: progressKey)
        return revision
    }

    static func saveProgress(revision: UUID, index: Int, position: Double, savedAt: Date = Date(),
                             defaults: UserDefaults = .standard) {
        guard index >= 0, position.isFinite, position >= 0,
              let data = try? JSONEncoder().encode(Progress(revision: revision, index: index, position: position, savedAt: savedAt)) else { return }
        defaults.set(data, forKey: progressKey)
    }

    static func load(defaults: UserDefaults = .standard) -> MusicPlaybackResumeArchive? {
        guard let data = defaults.data(forKey: storageKey) else { return nil }
        let stored = try? JSONDecoder().decode(StoredQueue.self, from: data)
        guard var archive = stored?.archive ?? (try? JSONDecoder().decode(MusicPlaybackResumeArchive.self, from: data)),
              !archive.items.isEmpty, archive.items.indices.contains(archive.index),
              archive.position.isFinite, archive.position >= 0 else { return nil }
        if let stored, let data = defaults.data(forKey: progressKey),
           let progress = try? JSONDecoder().decode(Progress.self, from: data), progress.revision == stored.revision,
           archive.items.indices.contains(progress.index), progress.position.isFinite, progress.position >= 0 {
            archive.index = progress.index
            archive.position = progress.position
            archive.savedAt = progress.savedAt
        }
        return archive
    }

    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: storageKey)
        defaults.removeObject(forKey: progressKey)
    }
}
