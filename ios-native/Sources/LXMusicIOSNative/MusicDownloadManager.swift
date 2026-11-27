import Foundation
#if canImport(Combine)
import Combine
#endif

enum MusicDownloadState: String, Sendable {
    case queued, downloading, paused, completed, failed, cancelled

    var title: String {
        switch self {
        case .queued: "等待下载"
        case .downloading: "正在下载"
        case .paused: "已暂停"
        case .completed: "已完成"
        case .failed: "下载失败"
        case .cancelled: "已取消"
        }
    }

    var unfinished: Bool { self == .queued || self == .downloading || self == .paused }
}

struct MusicDownloadJob: Identifiable, Sendable {
    let id: UUID
    let item: CatalogItem
    let quality: String
    var state: MusicDownloadState = .queued
    var received: Int64 = 0
    var expected: Int64 = 0
    var error: String?

    var fraction: Double? {
        expected > 0 ? min(1, max(0, Double(received) / Double(expected))) : nil
    }
}

/// Single songs and album tracks share one transfer; cancellation drains it before the next starts.
@MainActor
final class MusicDownloadManager {
    typealias Progress = @MainActor @Sendable (Int64, Int64) -> Void
    typealias Download = @MainActor (CatalogItem, String, @escaping Progress) async throws -> Void

    #if canImport(Combine)
    @Published
    #endif
    private(set) var jobs: [MusicDownloadJob] = []
    private(set) var activeID: UUID?
    private var activeToken: UUID?
    private var task: Task<Void, Never>?
    private let download: Download
    private var waiters: [UUID: [CheckedContinuation<Void, Error>]] = [:]

    init(download: @escaping Download) { self.download = download }

    @discardableResult
    func enqueue(_ item: CatalogItem, quality: String) -> UUID {
        let quality = MusicQuality.normalized(quality)
        if let job = jobs.first(where: { $0.item.id == item.id && $0.quality == quality && $0.state.unfinished }) { return job.id }
        let id = UUID()
        jobs.append(.init(id: id, item: item, quality: quality))
        startNext()
        return id
    }

    func isBusy(itemIDs: Set<String>) -> Bool {
        jobs.contains { itemIDs.contains($0.item.id) && ($0.state.unfinished || activeID == $0.id) }
    }

    var activeItemID: String? { jobs.first { $0.id == activeID }?.item.id }

    func pause(_ id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }),
              jobs[i].state == .queued || jobs[i].state == .downloading else { return }
        jobs[i].state = .paused
        if activeID == id { task?.cancel() }
    }

    func cancel(_ id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].state.unfinished else { return }
        jobs[i].state = .cancelled
        if activeID == id { task?.cancel() }
        finishWaiters(id, result: .failure(CancellationError()))
    }

    func retry(_ id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }),
              [.failed, .cancelled, .paused].contains(jobs[i].state),
              !jobs.contains(where: { $0.id != id && $0.item.id == jobs[i].item.id && $0.quality == jobs[i].quality && $0.state.unfinished }) else { return }
        jobs[i].state = .queued
        jobs[i].received = 0
        jobs[i].expected = 0
        jobs[i].error = nil
        startNext()
    }

    func clearFinished() {
        jobs.removeAll { !$0.state.unfinished && $0.id != activeID }
    }

    func wait(for id: UUID) async throws {
        if Task.isCancelled { cancel(id); throw CancellationError() }
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        switch job.state {
        case .completed: return
        case .failed: throw MusicScriptError(job.error ?? job.state.title)
        case .cancelled: throw CancellationError()
        default: break
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiters[id, default: []].append($0) }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(id) }
        }
    }

    private func startNext() {
        guard activeID == nil, let i = jobs.firstIndex(where: { $0.state == .queued }) else { return }
        let job = jobs[i]
        let token = UUID()
        activeID = job.id
        activeToken = token
        jobs[i].state = .downloading
        task = Task { [weak self, download] in
            let result: Result<Void, Error>
            do {
                try await download(job.item, job.quality) { [weak self] received, expected in
                    guard let self, activeID == job.id, activeToken == token,
                          let i = jobs.firstIndex(where: { $0.id == job.id }), jobs[i].state == .downloading else { return }
                    let received = max(0, received)
                    let expected = max(0, expected)
                    // Publish whole percentages, not every network packet.
                    let bucket = expected > 0 ? Int(min(1, max(0, Double(received) / Double(expected))) * 100) : Int(received / 65_536)
                    let previous = jobs[i].expected > 0
                        ? Int(min(1, Double(jobs[i].received) / Double(jobs[i].expected)) * 100) : Int(jobs[i].received / 65_536)
                    guard bucket != previous || expected != jobs[i].expected else { return }
                    jobs[i].received = max(0, received)
                    jobs[i].expected = max(0, expected)
                }
                result = .success(())
            } catch { result = .failure(error) }
            self?.finished(job.id, result: result)
        }
    }

    private func finished(_ id: UUID, result: Result<Void, Error>) {
        guard activeID == id else { return }
        if let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].state == .downloading {
            switch result {
            case .success:
                jobs[i].state = .completed
                if jobs[i].expected > 0 { jobs[i].received = jobs[i].expected }
            case .failure(let error):
                jobs[i].state = error is CancellationError ? .cancelled : .failed
                jobs[i].error = error is CancellationError ? nil : MusicFallbackNotice.attributed(error)
            }
            finishWaiters(id, result: result)
        }
        activeID = nil
        activeToken = nil
        task = nil
        startNext()
    }

    private func finishWaiters(_ id: UUID, result: Result<Void, Error>) {
        for waiter in waiters.removeValue(forKey: id) ?? [] { waiter.resume(with: result) }
    }

    deinit { task?.cancel() }
}

#if canImport(Combine)
extension MusicDownloadManager: ObservableObject {}
#endif
