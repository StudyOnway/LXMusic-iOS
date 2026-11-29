import Foundation
#if canImport(Combine)
import Combine
#endif

enum MusicHomeContents: Equatable, Sendable {
    case categories([CatalogCategory])
    case boards([CatalogItem])
}

extension NativeCatalog {
    func homeContents(_ site: MusicSite, kind: CatalogKind, refresh: Bool = false) async throws -> MusicHomeContents {
        // Apple 的这些入口已经直接打开具体歌曲/专辑榜；其他站跳过榜单分组。
        guard kind == .board, site != .am else { return .categories(try await categories(site, kind: kind)) }
        var boards: [CatalogItem] = [], seen = Set<String>(), page = 1
        while true {
            let query = CatalogQuery(page: page, pageSize: 100)
            let result = try await refresh
                ? refreshCollectionsPage(site, kind: .board, query: query)
                : collectionsPage(site, kind: .board, query: query)
            try Task.checkCancellation()
            let fresh = result.items.filter { seen.insert($0.id).inserted }
            boards += fresh
            if !result.hasMore { return .boards(boards) }
            guard !fresh.isEmpty else { throw NativeCatalogError.malformed }
            page += 1
        }
    }
}

@MainActor final class MusicHomeCatalog {
    #if canImport(Combine)
    @Published
    #endif
    private(set) var contents: MusicHomeContents?
    #if canImport(Combine)
    @Published
    #endif
    private(set) var busy = false
    #if canImport(Combine)
    @Published
    #endif
    private(set) var failure: String?

    // 首个异步任务启动前也必须有可见内容，避免惰性容器将空页面折叠。
    var showsInitialLoading: Bool { contents == nil && failure == nil }

    func load(refresh: Bool = false, _ fetch: () async throws -> MusicHomeContents) async {
        guard !busy, refresh || (contents == nil && failure == nil) else { return }
        busy = true; failure = nil
        defer { busy = false }
        do {
            let next = try await fetch()
            try Task.checkCancellation()
            contents = next
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            failure = error.localizedDescription
        }
    }
}

#if canImport(Combine)
extension MusicHomeCatalog: ObservableObject {}
#endif
