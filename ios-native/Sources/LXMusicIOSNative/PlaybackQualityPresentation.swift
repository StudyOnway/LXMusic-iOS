import Foundation

enum PlaybackQualityPresentation {
    static func isDowngraded(requested: String?, resolved: String?) -> Bool {
        guard let requested, let resolved else { return false }
        return MusicQuality.downgrades(from: requested).contains(resolved)
    }

    static func sampleRate(_ value: Double?) -> String {
        guard let value, value.isFinite, value > 0 else { return "未知" }
        return "\((value / 1000).formatted(.number.precision(.fractionLength(0...3)))) kHz"
    }

    static func bitRate(_ value: Double?) -> String {
        guard let value, value.isFinite, value > 0 else { return "未知" }
        return "约 \((value / 1000).formatted(.number.precision(.fractionLength(0)))) kbps"
    }

    static func formatMismatch(quality: String?, codec: String?) -> String? {
        guard let quality, ["flac", "flac24bit", "hires", "master"].contains(quality),
              let codec, PlaybackAudioDiagnostics.isLossy(codec) else { return nil }
        return "音源协商为\(MusicQuality.displayName(quality))，但播放器检测到 \(codec) 有损编码。"
    }
}
