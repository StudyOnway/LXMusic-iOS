import Foundation

struct MusicPlaybackResource: Sendable {
    let url: URL
    var quality: String?
    var sourceID: UUID?
    var notices: [String] = []
}

struct MusicTransitionContext: Equatable {
    let currentID: String
    let queueIDs: [String]
    let quality: String
    let sourceIDs: [UUID]
    let mode: MusicPlayMode
    static func shouldPrepare(position: Double, duration: Double) -> Bool {
        duration.isFinite && position.isFinite && duration > 0 &&
            position >= 0 && position < duration && duration - position <= 30
    }
}

/// 一次只准备下一首；随机结果在预取和实际切歌之间保持一致。
@MainActor
final class MusicNaturalTransition {
    private(set) var context: MusicTransitionContext?
    private(set) var target: CatalogItem?
    private(set) var resource: MusicPlaybackResource?
    private var task: Task<MusicPlaybackResource?, Never>?
    private var generation = UUID()

    func prepare(context: MusicTransitionContext, target: CatalogItem,
                 resolve: @escaping @MainActor () async throws -> MusicPlaybackResource,
                 ready: @escaping @MainActor (MusicPlaybackResource) -> Void) {
        guard self.context != context else { return }
        cancel()
        self.context = context
        self.target = target
        let generation = self.generation
        task = Task { [weak self] in
            do {
                let resource = try await resolve()
                try Task.checkCancellation()
                if self?.generation == generation {
                    self?.resource = resource
                    ready(resource)
                }
                return resource
            } catch { return nil }
        }
    }

    func take(context: MusicTransitionContext, targetID: String) -> Task<MusicPlaybackResource?, Never>? {
        guard self.context == context, target?.id == targetID else { cancel(); return nil }
        let prepared = task
        task = nil
        self.context = nil
        target = nil
        resource = nil
        generation = UUID()
        return prepared
    }

    func cancel() {
        task?.cancel()
        task = nil
        context = nil
        target = nil
        resource = nil
        generation = UUID()
    }

    deinit { task?.cancel() }
}
