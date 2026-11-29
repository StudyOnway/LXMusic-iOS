import Foundation
#if canImport(Combine)
import Combine
#endif

@MainActor final class CatalogPager {
    #if canImport(Combine)
    @Published
    #endif
    private(set) var items: [CatalogItem] = []
    #if canImport(Combine)
    @Published
    #endif
    private(set) var total: Int?
    #if canImport(Combine)
    @Published
    #endif
    private(set) var hasMore = true
    #if canImport(Combine)
    @Published
    #endif
    private(set) var busy = false
    #if canImport(Combine)
    @Published
    #endif
    private(set) var failure: String?
    private(set) var key = ""
    private(set) var nextPage = 1
    private var generation = UUID()
    private var seenIDs = Set<String>()

    func reset(for key: String) {
        generation = UUID()
        self.key = key
        seenIDs.removeAll(keepingCapacity: true)
        items = []; total = nil; hasMore = true; busy = false; failure = nil; nextPage = 1
    }

    func loadNext(_ fetch: (Int) async throws -> CatalogPage) async {
        guard !busy, hasMore else { return }
        let token = generation
        busy = true; failure = nil
        defer { if generation == token { busy = false } }
        do {
            let page = try await fetch(nextPage)
            try Task.checkCancellation()
            guard generation == token else { return }
            let added = page.items.filter { seenIDs.insert($0.id).inserted }
            guard page.items.isEmpty || !added.isEmpty else {
                failure = "站点重复返回上一页内容，暂时无法继续加载。请重试。"
                return
            }
            items += added
            total = page.total
            hasMore = page.hasMore
            nextPage += 1
        } catch {
            guard generation == token, !Task.isCancelled, !(error is CancellationError) else { return }
            failure = error.localizedDescription
        }
    }

    /// 首页下拉刷新：保留旧内容，只有第一页成功后才替换；旧页在途结果因 generation 失效。
    func refresh(_ fetch: (Int) async throws -> CatalogPage) async {
        guard !busy else { return }
        let token = UUID()
        generation = token
        busy = true; failure = nil
        defer { if generation == token { busy = false } }
        do {
            let page = try await fetch(1)
            try Task.checkCancellation()
            guard generation == token else { return }
            var ids = Set<String>()
            let fresh = page.items.filter { ids.insert($0.id).inserted }
            guard page.items.isEmpty || !fresh.isEmpty else {
                failure = "站点重复返回上一页内容，暂时无法刷新。请重试。"
                return
            }
            items = fresh; seenIDs = ids; total = page.total; hasMore = page.hasMore; nextPage = 2
        } catch {
            guard generation == token, !Task.isCancelled, !(error is CancellationError) else { return }
            failure = error.localizedDescription
        }
    }
}

#if canImport(Combine)
extension CatalogPager: ObservableObject {}
#endif
