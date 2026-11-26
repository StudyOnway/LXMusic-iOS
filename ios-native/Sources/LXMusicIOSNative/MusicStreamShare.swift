import Foundation

struct MusicStreamShare: Hashable, Sendable {
    let name: String
    let singer: String
    let url: URL

    init?(name: String, singer: String, url: URL) {
        guard MusicLinkValidator.classify(url).isPlayable, url.user == nil, url.password == nil else { return nil }
        self.name = name
        self.singer = singer
        self.url = url
    }

    var text: String {
        let title = name.components(separatedBy: .newlines).joined(separator: " ")
        let artist = singer.isEmpty ? "" : " - " + singer.components(separatedBy: .newlines).joined(separator: " ")
        return "【落雪音乐】《\(title)》\(artist)\n\(url.absoluteString)"
    }

    // 只用于会话去重与条目 ID，日志不记录含签名的完整链接。
    var fingerprint: String {
        let hash = url.absoluteString.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return "stream:\(String(hash, radix: 16))"
    }

    var catalogItem: CatalogItem {
        CatalogItem(site: .kw, kind: .song, key: fingerprint, title: name, subtitle: singer,
                    fields: ["sharedPlaybackURL": url.absoluteString])
    }

    static func playbackURL(for item: CatalogItem) -> URL? {
        guard let raw = item.fields["sharedPlaybackURL"], let url = URL(string: raw),
              let share = Self(name: item.title, singer: item.subtitle, url: url) else { return nil }
        return share.url
    }

    static func extract(from text: String) -> Self? {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let raw = lines.first(where: { $0.hasPrefix("https://") || $0.hasPrefix("http://") }),
              !raw.contains(where: \.isWhitespace), let url = URL(string: raw) else { return nil }
        let prefix = lines.prefix(while: { $0 != raw }).joined(separator: " ")
        if prefix.contains("【落雪音乐】"), let start = prefix.firstIndex(of: "《"), let end = prefix.lastIndex(of: "》"), start < end {
            let name = String(prefix[prefix.index(after: start)..<end])
            var singer = prefix[prefix.index(after: end)...].trimmingCharacters(in: .whitespaces)
            if singer.hasPrefix("-") { singer = String(singer.dropFirst()).trimmingCharacters(in: .whitespaces) }
            return Self(name: name, singer: singer, url: url)
        }
        guard lines.filter({ !$0.isEmpty }).count == 1,
              ["mp3", "m4a", "aac", "flac", "wav", "ogg", "m3u8"].contains(url.pathExtension.lowercased()) else { return nil }
        return Self(name: url.deletingPathExtension().lastPathComponent, singer: "", url: url)
    }
}

#if canImport(UIKit)
import SwiftUI

struct MusicAudioFileShare: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
