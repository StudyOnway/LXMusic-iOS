#if canImport(UIKit)
import SwiftUI

struct MusicPlaybackQualityView: View {
    @ObservedObject var session: MusicSession
    let player: NativePlaybackEngine
    @Environment(\.dismiss) private var dismiss
    @State private var audio = PlaybackAudioDiagnostics()

    private var localFormat: String? {
        session.playingLocalURL?.pathExtension
    }

    var body: some View {
        Form {
            if session.pending != nil {
                Section {
                    ProgressView("正在请求音频")
                    if session.showingOfficialPlayback { detail("播放来源", "Apple Music 官方") }
                    else { detail("本次请求", session.requestedQuality.map(MusicQuality.displayName) ?? "未知") }
                }
            } else {
                Section("当前音频") {
                    if let localFormat {
                        detail("播放来源", "本地 \(localFormat.uppercased()) 文件")
                    } else if session.showingOfficialPlayback {
                        detail("播放来源", "Apple Music 官方")
                        detail("当前播放音质", audio.officialQuality ?? "系统未提供")
                    } else {
                        detail("本次请求", session.requestedQuality.map(MusicQuality.displayName) ?? "未知")
                        detail("音源协商", session.playingQuality.map(MusicQuality.displayName) ?? "未知")
                    }
                    if !session.showingOfficialPlayback {
                        detail("音频编码", audio.codec ?? "未知")
                        detail("音轨采样率", PlaybackQualityPresentation.sampleRate(audio.sampleRate))
                        detail("音轨位深", PlaybackAudioDiagnostics.isLossy(audio.codec) ? "不适用" : audio.bitDepth.map { "\($0) bit" } ?? "未知")
                        detail("音轨声道", audio.channels.map(String.init) ?? "未知")
                        detail("估算码率", PlaybackQualityPresentation.bitRate(audio.estimatedBitRate))
                        detail("文件总大小", audio.fileBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "未知")
                    }
                }
                Section("当前输出") {
                    detail("输出设备", audio.outputName ?? "未知")
                    detail("输出采样率", PlaybackQualityPresentation.sampleRate(audio.outputSampleRate))
                    detail("输出声道", audio.outputChannels.map(String.init) ?? "未知")
                }
            }
        }
        .navigationTitle("音质详情")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }
            }
        }
        .onReceive(player.$audioDiagnostics.removeDuplicates()) { audio = $0 }
    }

    private func detail(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value)
        }.accessibilityElement(children: .combine)
    }
}
#endif
