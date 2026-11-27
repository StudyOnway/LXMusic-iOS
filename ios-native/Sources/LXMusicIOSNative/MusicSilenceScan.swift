#if canImport(AVFoundation)
import AVFoundation
import Foundation

/// The deadline also resolves the caller if a system decoder does not promptly cancel.
final class MusicSilenceScan: @unchecked Sendable {
    static let windowSeconds = 6.0
    static let timeoutSeconds = 8.0
    private let lock = NSLock()
    private var finished = false
    private var continuation: CheckedContinuation<MusicSilenceBounds?, Never>?
    private var worker: Task<Void, Never>?
    private var asset: AVURLAsset?
    private var reader: AVAssetReader?
    private var loader: MusicSilenceRangeLoader?

    static func read(_ url: URL) async -> MusicSilenceBounds? {
        let scan = MusicSilenceScan()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { scan.start(url, continuation: $0) }
        } onCancel: { scan.finish(nil) }
    }

    private func start(_ url: URL, continuation: CheckedContinuation<MusicSilenceBounds?, Never>) {
        lock.lock()
        guard !finished else { lock.unlock(); continuation.resume(returning: nil); return }
        self.continuation = continuation
        worker = Task.detached(priority: .utility) { [self] in
            do { finish(try await inspect(url)) }
            catch { finish(nil) }
        }
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.timeoutSeconds) { self.finish(nil) }
    }

    private func finish(_ value: MusicSilenceBounds?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation, worker = self.worker
        let reader = self.reader, asset = self.asset, loader = self.loader
        self.continuation = nil
        self.worker = nil
        self.reader = nil
        self.asset = nil
        self.loader = nil
        lock.unlock()
        worker?.cancel()
        reader?.cancelReading()
        asset?.cancelLoading()
        loader?.cancel()
        continuation?.resume(returning: value)
    }

    private func install(asset: AVURLAsset, loader: MusicSilenceRangeLoader?) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { throw CancellationError() }
        self.asset = asset
        self.loader = loader
    }

    private func install(reader: AVAssetReader) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { throw CancellationError() }
        self.reader = reader
    }

    private func inspect(_ url: URL) async throws -> MusicSilenceBounds? {
        try Task.checkCancellation()
        let asset: AVURLAsset
        let loader: MusicSilenceRangeLoader?
        if url.isFileURL {
            asset = AVURLAsset(url: url)
            loader = nil
        } else {
            guard let parts = MusicSilenceRangeLoader.assetURL(url) else { return nil }
            loader = MusicSilenceRangeLoader(url: url)
            asset = AVURLAsset(url: parts)
            asset.resourceLoader.setDelegate(loader, queue: loader!.queue)
        }
        try install(asset: asset, loader: loader)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0,
              let track = try await asset.loadTracks(withMediaType: .audio).first,
              let description = try await track.load(.formatDescriptions).first,
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              format.mSampleRate.isFinite, (8_000...384_000).contains(format.mSampleRate),
              (1...8).contains(format.mChannelsPerFrame) else { return nil }
        try Task.checkCancellation()
        let length = min(Self.windowSeconds, duration)
        let head = try window(asset: asset, track: track, start: 0, length: length,
                              sampleRate: format.mSampleRate, channels: Int(format.mChannelsPerFrame))
        let tail = duration <= Self.windowSeconds ? head : try window(asset: asset, track: track,
            start: duration - length, length: length, sampleRate: format.mSampleRate, channels: Int(format.mChannelsPerFrame))
        return MusicSilenceWindow.bounds(head: head, tail: tail, duration: duration)
    }

    private func window(asset: AVAsset, track: AVAssetTrack, start: Double, length: Double,
                        sampleRate: Double, channels: Int) throws -> MusicSilenceWindow {
        try Task.checkCancellation()
        let reader = try AVAssetReader(asset: asset)
        try install(reader: reader)
        defer { reader.cancelReading() }
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 1_000_000),
                                      duration: CMTime(seconds: length, preferredTimescale: 1_000_000))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw CocoaError(.fileReadUnknown) }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        var result = MusicSilenceWindow(sampleRate: sampleRate, channels: channels)
        let maximumFrames = Int((length * sampleRate).rounded())
        while let buffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let data = CMSampleBufferGetDataBuffer(buffer) else { throw CocoaError(.fileReadCorruptFile) }
            let bytes = CMBlockBufferGetDataLength(data)
            guard bytes > 0, bytes <= 4 * 1024 * 1024, bytes % (channels * 4) == 0 else { throw CocoaError(.fileReadCorruptFile) }
            let timestamp = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            let expected = start + result.duration
            guard timestamp.isFinite, abs(timestamp - expected) <= max(0.002, 2 / sampleRate) else {
                // Packet-rounded or discontinuous ranges cannot establish exact silence boundaries.
                throw CocoaError(.fileReadCorruptFile)
            }
            var samples = [Float](repeating: 0, count: bytes / 4)
            let status = samples.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: bytes, destination: $0.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr else { throw CocoaError(.fileReadCorruptFile) }
            let remaining = maximumFrames - result.frames
            guard remaining > 0 else { break }
            if samples.count > remaining * channels { samples.removeLast(samples.count - remaining * channels) }
            result.append(samples)
            guard result.valid else { throw CocoaError(.fileReadCorruptFile) }
            if result.frames == maximumFrames { break }
        }
        try Task.checkCancellation()
        guard reader.status != .failed, result.frames > 0, abs(result.duration - length) <= 0.02 else {
            throw reader.error ?? CocoaError(.fileReadCorruptFile)
        }
        return result
    }
}
#endif
