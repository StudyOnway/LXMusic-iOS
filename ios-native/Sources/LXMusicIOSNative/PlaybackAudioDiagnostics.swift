import Foundation
#if os(iOS)
import MusicKit

@available(iOS 16.0, *)
extension AudioVariant {
    var playbackQualityName: String? {
        if #available(iOS 17.2, *), self == .spatialAudio { return "空间音频" }
        switch self {
        case .lossyStereo: return "有损立体声"
        case .lossless: return "无损"
        case .highResolutionLossless: return "高解析度无损"
        case .dolbyAtmos: return "杜比全景声"
        case .dolbyAudio: return "杜比音频"
        default: return nil
        }
    }
}
#endif

/// Measured stream metadata and the active session output; neither implies bit-perfect playback.
struct PlaybackAudioDiagnostics: Equatable, Sendable {
    var officialQuality: String?
    var codec: String?
    var sampleRate: Double?
    var bitDepth: Int?
    var channels: Int?
    var estimatedBitRate: Double?
    var bitDepthSource: String?
    var bitRateSource: String?
    var fileBytes: Int64?
    var outputSampleRate: Double?
    var outputChannels: Int?
    var outputName: String?
    var outputNote: String?

    init(codec: String? = nil, sampleRate: Double? = nil, bitDepth: Int? = nil,
         channels: Int? = nil, estimatedBitRate: Double? = nil,
         bitDepthSource: String? = nil, bitRateSource: String? = nil, fileBytes: Int64? = nil) {
        self.codec = codec
        self.sampleRate = Self.positive(sampleRate)
        self.bitDepth = Self.isLossy(codec) ? nil : bitDepth.flatMap { (1...64).contains($0) ? $0 : nil }
        self.channels = channels.flatMap { $0 > 0 ? $0 : nil }
        self.estimatedBitRate = Self.positive(estimatedBitRate)
        self.bitDepthSource = self.bitDepth == nil ? nil : bitDepthSource
        self.bitRateSource = self.estimatedBitRate == nil ? nil : bitRateSource
        self.fileBytes = fileBytes.flatMap { $0 > 0 ? $0 : nil }
    }

    static func isLossy(_ codec: String?) -> Bool {
        ["MP3", "AAC", "AC-3", "E-AC-3"].contains(codec ?? "")
    }

    static func sourceBitDepth(codec: String?, bitsPerChannel: Int, formatFlags: UInt32) -> Int? {
        guard !isLossy(codec) else { return nil }
        if codec == "ALAC", let bits = [1: 16, 2: 20, 3: 24, 4: 32][formatFlags] { return bits }
        return (1...64).contains(bitsPerChannel) ? bitsPerChannel : nil
    }

    mutating func setOutput(sampleRate: Double, channels: Int, name: String, note: String?) {
        outputSampleRate = Self.positive(sampleRate)
        outputChannels = channels > 0 ? channels : nil
        outputName = name.isEmpty ? nil : name
        outputNote = note
    }

    var sampleRatesDiffer: Bool {
        guard let sampleRate, let outputSampleRate else { return false }
        return abs(sampleRate - outputSampleRate) >= 1
    }

    static func codecName(_ formatID: UInt32) -> String? {
        switch formatID {
        case 0x664c6143: return "FLAC"
        case 0x616c6163: return "ALAC"
        case 0x6c70636d: return "PCM"
        case 0x2e6d7033: return "MP3"
        case 0x61616320, 0x61616368, 0x61616370: return "AAC"
        case 0x61632d33: return "AC-3"
        case 0x65632d33: return "E-AC-3"
        default:
            let bytes = (0..<4).reversed().map { UInt8(truncatingIfNeeded: formatID >> ($0 * 8)) }
            guard bytes.allSatisfy({ (32...126).contains($0) }) else { return nil }
            return String(bytes: bytes, encoding: .ascii)
        }
    }

    private static func positive(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }
}
