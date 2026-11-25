#if canImport(UIKit)
import SwiftUI
import ImageIO

/// All remote artwork uses the same URL repair and missing-song lookup, including cached-file fallbacks.
struct MusicRemoteArtwork: View {
    let artwork: URL?
    var item: CatalogItem? = nil
    @State private var resolvedURL: URL?
    @State private var loadedRequest: Request?

    private struct Request: Hashable {
        let artwork: URL?
        let item: CatalogItem?
    }

    var body: some View {
        let request = Request(artwork: artwork, item: item)
        ZStack {
            Color.clear
            if loadedRequest == request, let resolvedURL {
                AsyncImage(url: resolvedURL) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        Color.clear.task(id: phase.error != nil) {
                            guard phase.error != nil, let item else { return }
                            let fallback = await MusicArtworkResolver.shared.url(for: item, ignoringExisting: true)
                            guard !Task.isCancelled, let fallback, fallback != resolvedURL else { return }
                            self.resolvedURL = fallback
                        }
                    }
                }
            }
        }
        .task(id: request) {
            let url: URL?
            if let item { url = await MusicArtworkResolver.shared.url(for: item) }
            else { url = artwork.flatMap { catalogArtwork($0.absoluteString) } }
            guard !Task.isCancelled else { return }
            resolvedURL = url
            loadedRequest = request
        }
    }
}

/// Local artwork is read and downsampled off the main actor; the caller owns layout and semantics.
struct MusicCachedArtwork: View {
    let localURL: URL
    let fallbackURL: URL?
    var fallbackItem: CatalogItem? = nil
    var maxPixelSize = 1024
    @State private var image: UIImage?
    @State private var loadedRequest: Request?

    private struct Request: Hashable {
        let url: URL
        let maxPixelSize: Int
    }

    var body: some View {
        let request = Request(url: localURL, maxPixelSize: max(1, min(maxPixelSize, 1024)))
        ZStack {
            Color.clear
            if loadedRequest == request {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    MusicRemoteArtwork(artwork: fallbackURL, item: fallbackItem)
                }
            }
        }
        .task(id: request) {
            let result = await MusicLocalArtworkCache.shared.load(request.url, maxPixelSize: request.maxPixelSize)
            guard !Task.isCancelled else { return }
            image = result?.image
            loadedRequest = request
        }
    }
}

// The image is immutable after creation and is only displayed on the main actor.
final class MusicDecodedArtwork: @unchecked Sendable {
    let image: UIImage
    let cost: Int

    init(_ image: UIImage, cost: Int) {
        self.image = image
        self.cost = cost
    }

    static func decode(_ url: URL, maxPixelSize: Int) -> MusicDecodedArtwork? {
        decode(CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary), maxPixelSize: maxPixelSize)
    }

    static func decode(_ data: Data, maxPixelSize: Int) -> MusicDecodedArtwork? {
        decode(CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary), maxPixelSize: maxPixelSize)
    }

    private static func decode(_ source: CGImageSource?, maxPixelSize: Int) -> MusicDecodedArtwork? {
        guard let source,
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(1, min(maxPixelSize, 1024)),
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        return MusicDecodedArtwork(UIImage(cgImage: thumbnail), cost: thumbnail.bytesPerRow * thumbnail.height)
    }
}

private actor MusicLocalArtworkCache {
    static let shared = MusicLocalArtworkCache()
    private let images = NSCache<NSString, MusicDecodedArtwork>()

    private init() {
        images.countLimit = 64
        images.totalCostLimit = 32 * 1024 * 1024
    }

    func load(_ url: URL, maxPixelSize: Int) async -> MusicDecodedArtwork? {
        let key = await Task.detached(priority: .utility) {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { return nil as String? }
            return "\(url.absoluteString)|\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(values.fileSize ?? 0)|\(maxPixelSize)"
        }.value
        guard let key else { return nil }
        if let cached = images.object(forKey: key as NSString) { return cached }
        let decoded = await Task.detached(priority: .utility) {
            MusicDecodedArtwork.decode(url, maxPixelSize: maxPixelSize)
        }.value
        if let decoded { images.setObject(decoded, forKey: key as NSString, cost: decoded.cost) }
        return decoded
    }
}
#endif
