import XCTest
#if os(iOS)
import MusicKit
#endif
@testable import LXMusicIOSNative

final class PlaybackAudioDiagnosticsTests: XCTestCase {
    #if os(iOS)
    @available(iOS 16.0, *)
    func testOfficialQualityUsesActiveVariantWithoutInventingBitRate() {
        XCTAssertEqual(AudioVariant.lossyStereo.playbackQualityName, "有损立体声")
        XCTAssertEqual(AudioVariant.lossless.playbackQualityName, "无损")
        XCTAssertEqual(AudioVariant.highResolutionLossless.playbackQualityName, "高解析度无损")
        XCTAssertEqual(AudioVariant.dolbyAtmos.playbackQualityName, "杜比全景声")
        XCTAssertNil(PlaybackAudioDiagnostics().officialQuality)
    }
    #endif

    func testFileSizeKeepsActualTotalAndDoesNotInventUnknownSize() {
        XCTAssertEqual(PlaybackAudioDiagnostics(fileBytes: 2_000_042).fileBytes, 2_000_042)
        XCTAssertNil(PlaybackAudioDiagnostics().fileBytes)
        XCTAssertNil(PlaybackAudioDiagnostics(fileBytes: 0).fileBytes)
        XCTAssertNil(PlaybackAudioDiagnostics(fileBytes: -1).fileBytes)
    }

    func testALACSourceFlagsAndLossyFormatsDoNotUseDecoderWordWidth() {
        for (flag, depth) in [(1, 16), (2, 20), (3, 24), (4, 32)] {
            XCTAssertEqual(PlaybackAudioDiagnostics.sourceBitDepth(codec: "ALAC", bitsPerChannel: 0, formatFlags: UInt32(flag)), depth)
        }
        XCTAssertNil(PlaybackAudioDiagnostics.sourceBitDepth(codec: "ALAC", bitsPerChannel: 0, formatFlags: 99))
        XCTAssertEqual(PlaybackAudioDiagnostics.sourceBitDepth(codec: "PCM", bitsPerChannel: 24, formatFlags: 0), 24)
        for codec in ["MP3", "AAC", "AC-3", "E-AC-3"] {
            XCTAssertNil(PlaybackAudioDiagnostics.sourceBitDepth(codec: codec, bitsPerChannel: 32, formatFlags: 0))
            let info = PlaybackAudioDiagnostics(codec: codec, bitDepth: 32, bitDepthSource: "decoder")
            XCTAssertNil(info.bitDepth)
            XCTAssertNil(info.bitDepthSource)
        }
    }

    func testLosslessStreamRetainsMeasuredSourceSeparatelyFromOutput() {
        var info = PlaybackAudioDiagnostics(codec: "FLAC", sampleRate: 96_000, bitDepth: 24,
                                            channels: 2, estimatedBitRate: 2_800_000)
        info.setOutput(sampleRate: 48_000, channels: 2, name: "USB DAC", note: nil)
        XCTAssertEqual(info.sampleRate, 96_000)
        XCTAssertEqual(info.bitDepth, 24)
        XCTAssertEqual(info.estimatedBitRate, 2_800_000)
        XCTAssertEqual(info.outputSampleRate, 48_000)
        XCTAssertEqual(info.outputName, "USB DAC")
        XCTAssertTrue(info.sampleRatesDiffer)
        info.setOutput(sampleRate: 96_000, channels: 2, name: "USB DAC", note: nil)
        XCTAssertFalse(info.sampleRatesDiffer)
    }

    func testUnknownCompressedBitDepthAndInvalidValuesStayUnknown() {
        for invalid in [0.0, -1, .nan, .infinity] {
            var info = PlaybackAudioDiagnostics(codec: "AAC", sampleRate: invalid, bitDepth: 0,
                                                channels: 0, estimatedBitRate: invalid)
            info.setOutput(sampleRate: invalid, channels: 0, name: "", note: "输出不可用")
            XCTAssertNil(info.sampleRate)
            XCTAssertNil(info.bitDepth)
            XCTAssertNil(info.channels)
            XCTAssertNil(info.estimatedBitRate)
            XCTAssertNil(info.outputSampleRate)
            XCTAssertNil(info.outputChannels)
            XCTAssertNil(info.outputName)
            XCTAssertEqual(info.outputNote, "输出不可用")
            XCTAssertFalse(info.sampleRatesDiffer)
        }
        XCTAssertNil(PlaybackAudioDiagnostics(bitDepth: 128).bitDepth)
        XCTAssertNil(PlaybackAudioDiagnostics().sampleRate)
    }

    func testCodecComesFromFormatIDAndUnknownFormatsAreNotDeclaredLossless() {
        XCTAssertEqual(PlaybackAudioDiagnostics.codecName(0x664c6143), "FLAC")
        XCTAssertEqual(PlaybackAudioDiagnostics.codecName(0x616c6163), "ALAC")
        XCTAssertEqual(PlaybackAudioDiagnostics.codecName(0x6c70636d), "PCM")
        XCTAssertEqual(PlaybackAudioDiagnostics.codecName(0x2e6d7033), "MP3")
        XCTAssertEqual(PlaybackAudioDiagnostics.codecName(0x61616320), "AAC")
        XCTAssertEqual(PlaybackAudioDiagnostics.codecName(0x74657374), "test")
        XCTAssertNil(PlaybackAudioDiagnostics.codecName(0))
    }
}
