import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 断点恢复档案：记录退出时的队列、曲目与进度，下次启动恢复队列但不自动播放。
struct MusicPlaybackResumeArchive: Codable, Equatable {
    var items: [CatalogItem]
    var index: Int
    var position: Double
    var savedAt: Date
}

/// 断点恢复存取（UserDefaults JSON，键 music.playbackResume.v1）。
/// 写入前校验 index/队列一致性，非法档案不落盘也不读出，避免恢复出不可用状态。
enum MusicPlaybackResume {
    static let storageKey = "music.playbackResume.v1"

    static func save(_ archive: MusicPlaybackResumeArchive, defaults: UserDefaults = .standard) {
        guard !archive.items.isEmpty, archive.items.indices.contains(archive.index),
              archive.position.isFinite, archive.position >= 0 else { return }
        guard let data = try? JSONEncoder().encode(archive) else { return }
        defaults.set(data, forKey: storageKey)
    }

    static func load(defaults: UserDefaults = .standard) -> MusicPlaybackResumeArchive? {
        guard let data = defaults.data(forKey: storageKey),
              let archive = try? JSONDecoder().decode(MusicPlaybackResumeArchive.self, from: data),
              !archive.items.isEmpty, archive.items.indices.contains(archive.index),
              archive.position.isFinite, archive.position >= 0 else { return nil }
        return archive
    }

    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: storageKey)
    }
}
