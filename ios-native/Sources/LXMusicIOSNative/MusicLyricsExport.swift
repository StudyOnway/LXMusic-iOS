import Foundation

enum LyricExport: String, CaseIterable {
    case lrc, txt

    static func plainText(_ lines: [BuiltinLyrics.LyricLine]) -> String {
        lines.map(\.text).joined(separator: "\n")
    }

    func write(_ document: LyricLineCache.Entry, for item: CatalogItem) throws -> URL {
        let text: String
        switch self {
        case .txt: text = Self.plainText(document.lines)
        case .lrc:
            guard document.lines.contains(where: { $0.time != nil }) else { throw BuiltinLyricsError.unsupportedFormat }
            text = BuiltinLyrics.normalizedLineBreaks(document.raw)
        }
        guard !document.lines.isEmpty else { throw BuiltinLyricsError.noLyrics }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var name = MusicLibraryAudio.templateFileName(template: item.subtitle.isEmpty ? "歌名" : "歌名 - 歌手",
                                                      title: item.title, artist: item.subtitle) ?? "歌词"
        while name.utf8.count > 240 { name.removeLast() }
        let url = directory.appendingPathComponent(name).appendingPathExtension(rawValue)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do { try Data(text.utf8).write(to: url, options: .atomic) }
        catch { try? FileManager.default.removeItem(at: directory); throw error }
        return url
    }
}

#if canImport(UIKit)
import SwiftUI

struct LyricExportFile: Identifiable {
    let url: URL
    let saveToFiles: Bool
    var id: URL { url }
}

struct LyricsSavePicker: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}
#endif
