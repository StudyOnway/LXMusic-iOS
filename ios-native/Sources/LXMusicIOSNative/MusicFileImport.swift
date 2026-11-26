import Foundation

enum MusicFileImportKind: Equatable {
    case audio, script

    static func classify(_ url: URL) throws -> Self {
        guard url.isFileURL else { throw MusicScriptError("请选择本地音频或音源脚本文件。") }
        if url.pathExtension.lowercased() == "js" { return .script }
        guard ["mp3", "aac", "m4a", "flac", "wav", "wave", "aif", "aiff", "aifc", "caf"].contains(url.pathExtension.lowercased()) else {
            throw MusicScriptError("不支持这个文件类型。请选择音频或 .js 音源脚本。")
        }
        return .audio
    }
}

struct MusicAudioImportResult: Sendable {
    enum Disposition: Sendable { case moved, copied, existing }
    let item: CatalogItem
    let disposition: Disposition

    var message: String {
        switch disposition {
        case .moved:
            "已移入资料库单曲：\(item.title)。若来源应用分享的是副本，原文件仍保留在来源应用中。"
        case .copied:
            "已导入资料库单曲：\(item.title)。来源不允许移动，已导入副本，原文件仍保留。"
        case .existing:
            "资料库中已有：\(item.title)。已保留原有歌曲和歌单引用。"
        }
    }
}

#if canImport(UIKit) && canImport(SwiftUI)
import SwiftUI

@MainActor
struct MusicFileImportScreen: View {
    let url: URL
    @EnvironmentObject private var session: MusicSession
    @State private var script: MusicScript?
    @State private var message: String?
    @State private var failure: String?

    var body: some View {
        Group {
            if let script {
                ScriptPreview(store: session.scripts, script: script)
            } else {
                Form {
                    if let message { Text(message) }
                    else if let failure {
                        Section("导入失败") { Text(failure) }
                    } else { ProgressView("正在导入文件") }
                }
                .navigationTitle("文件导入")
            }
        }
        .task(id: url) {
            guard script == nil, message == nil, failure == nil else { return }
            do {
                switch try MusicFileImportKind.classify(url) {
                case .script:
                    script = try await session.scripts.preview(document: url)
                case .audio:
                    let result = try await session.library.importAudio(url)
                    session.play(result.item, in: [result.item])
                    message = result.message
                }
                if let message { SystemAccessibilityAnnouncer().announce(message) }
            } catch {
                failure = error.localizedDescription
                SystemAccessibilityAnnouncer().announce("导入失败：\(error.localizedDescription)")
            }
        }
    }
}
#endif
