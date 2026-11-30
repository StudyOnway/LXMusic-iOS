import Foundation

enum LyricExport {
    static func shareText(item: CatalogItem, lines: [BuiltinLyrics.LyricLine]) -> String {
        let title = item.title.components(separatedBy: .newlines).joined(separator: " ")
        let artist = item.subtitle.components(separatedBy: .newlines).joined(separator: " ")
        return ([title + " - " + artist] + lines.map(\.text)).joined(separator: "\n")
    }
}

#if canImport(UIKit)
import SwiftUI

enum LyricShare: Identifiable {
    case text(String), file(URL)
    var id: String {
        switch self {
        case .text(let text): "text:" + text
        case .file(let url): url.absoluteString
        }
    }
}

struct LyricsActivityShare: UIViewControllerRepresentable {
    let item: LyricShare
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let value: Any = switch item {
        case .text(let text): text
        case .file(let url): url
        }
        return UIActivityViewController(activityItems: [value], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
