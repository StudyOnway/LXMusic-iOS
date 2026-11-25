#if canImport(UIKit)
import SwiftUI

struct MusicPlaybackQualityView: View {
    @ObservedObject var session: MusicSession
    let player: NativePlaybackEngine
    @Environment(\.dismiss) private var dismiss
    @State private var audio = PlaybackAudioDiagnostics()
    @State private var rate = 1.0

    private var localFormat: String? {
        session.playing.flatMap { session.library.localURL(for: $0)?.pathExtension }
    }

    var body: some View {
        Form {
            if session.pending != nil {
                Section {
                    ProgressView("正在请求音频")
                    detail("本次请求", session.requestedQuality.map(MusicQuality.displayName) ?? "未知")
                }
            } else {
                Section("当前音频") {
                    if let localFormat {
                        detail("播放来源", "本地 \(localFormat.uppercased()) 文件")
                        Text("播放音质设置用于在线取链。本次播放资料库中的原文件。")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        detail("本次请求", session.requestedQuality.map(MusicQuality.displayName) ?? "未知")
                        detail("音源协商", session.playingQuality.map(MusicQuality.displayName) ?? "未知")
                        if PlaybackQualityPresentation.isDowngraded(requested: session.requestedQuality, resolved: session.playingQuality) {
                            Text("所选音质不可用，本次已降级播放。")
                        }
                        if let mismatch = PlaybackQualityPresentation.formatMismatch(quality: session.playingQuality, codec: audio.codec) {
                            Text(mismatch)
                        }
                    }
                    detail("音频编码", audio.codec ?? "未知")
                    detail("音轨采样率", PlaybackQualityPresentation.sampleRate(audio.sampleRate))
                    detail("音轨位深", PlaybackAudioDiagnostics.isLossy(audio.codec) ? "不适用（有损编码）" : audio.bitDepth.map { "\($0) bit" } ?? "未知")
                    if let source = audio.bitDepthSource { detail("位深依据", source) }
                    detail("音轨声道", audio.channels.map(String.init) ?? "未知")
                    detail("估算码率", PlaybackQualityPresentation.bitRate(audio.estimatedBitRate))
                    if let source = audio.bitRateSource { detail("码率依据", source) }
                    detail("文件总大小", audio.fileBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "未知")
                    Text("参数来自音轨或音频流头，载入后会继续补齐。平均码率不等于下载速度；有损编码无法据此推断原始 PCM 位深。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text("文件总大小包含容器元数据，不是当前已加载的数据量；无法取得总大小时显示未知。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("当前输出") {
                    detail("输出设备", audio.outputName ?? "未知")
                    detail("输出采样率", PlaybackQualityPresentation.sampleRate(audio.outputSampleRate))
                    detail("输出声道", audio.outputChannels.map(String.init) ?? "未知")
                    detail("播放速度", "\(rate.formatted(.number.precision(.fractionLength(0...2))))×")
                    if audio.sampleRatesDiffer {
                        Text("设备当前输出采样率与音轨不同。")
                    }
                    if let note = audio.outputNote { Text(note) }
                    if rate != 1 { Text("当前启用了变速播放；对比音质时可恢复为 1×。") }
                    Text("输出参数来自系统音频会话，不代表 DAC 的输出位深，也不证明逐位无损输出。")
                        .font(.footnote).foregroundStyle(.secondary)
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
        .onReceive(player.$rate.removeDuplicates()) { rate = $0 }
    }

    private func detail(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value)
        }.accessibilityElement(children: .combine)
    }
}
#endif
