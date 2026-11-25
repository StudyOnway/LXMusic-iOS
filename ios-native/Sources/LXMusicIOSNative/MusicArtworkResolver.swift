import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Kuwo song lists often omit pictures; resolve only artwork that a consumer needs.
actor MusicArtworkResolver {
    static let shared = MusicArtworkResolver()
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private let transport: Transport
    private let now: @Sendable () -> Date
    private var cache: [String: (url: URL?, expires: Date)] = [:]
    private var pending: [String: Task<URL?, Never>] = [:]

    init(now: @escaping @Sendable () -> Date = { Date() }, transport: Transport? = nil) {
        self.now = now
        self.transport = transport ?? { request in
            try await MusicScriptHTTP.fetch(request, session: .shared, limit: 8 * 1024)
        }
    }

    func url(for item: CatalogItem, ignoringExisting: Bool = false) async -> URL? {
        if !ignoringExisting, let artwork = item.artwork.flatMap({ catalogArtwork($0.absoluteString) }) {
            return artwork
        }
        guard item.site == .kw, item.kind == .song, !item.key.hasPrefix("local:") else { return nil }
        let rid = item.fields["songmid"] ?? item.key
        guard !rid.isEmpty, rid.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        if let entry = cache[rid], entry.expires > now() { return entry.url }
        if let task = pending[rid] { return await task.value }
        let task = Task { [transport] () -> URL? in
            let endpoint = URL(string: "https://artistpicserver.kuwo.cn/pic.web?corp=kuwo&type=rid_pic&pictype=500&size=500&rid=\(rid)")!
            guard let (data, response) = try? await transport(MusicScriptHTTP.defaultRequest(endpoint, timeout: 15)),
                  response.statusCode == 200, data.count <= 8 * 1024,
                  let text = String(data: data, encoding: .utf8) else { return nil }
            return catalogArtwork(text)
        }
        pending[rid] = task
        let result = await task.value
        pending[rid] = nil
        if cache.count >= 256, let oldest = cache.min(by: { $0.value.expires < $1.value.expires })?.key {
            cache[oldest] = nil
        }
        // Failed lookups may recover after connectivity returns; do not remember them permanently.
        cache[rid] = (result, now().addingTimeInterval(result == nil ? 30 : 3600))
        return result
    }
}
