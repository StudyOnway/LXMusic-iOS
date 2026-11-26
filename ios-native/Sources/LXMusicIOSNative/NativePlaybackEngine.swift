#if canImport(UIKit)
import AVFoundation
import Foundation

/// Own the observations with their player so releasing an engine also stops callbacks and audio.
final class PlaybackObservations {
    var player: AVPlayer?
    var timeObserver: Any?
    var statusObservation: NSKeyValueObservation?
    var itemObservation: NSKeyValueObservation?
    var endObserver: NSObjectProtocol?
    var failureObserver: NSObjectProtocol?
    var routeObserver: NSObjectProtocol?
    var metadataTask: Task<Void, Never>?
    var preparationTimeoutTask: Task<Void, Never>?

    func remove() {
        metadataTask?.cancel()
        metadataTask = nil
        preparationTimeoutTask?.cancel()
        preparationTimeoutTask = nil
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        statusObservation?.invalidate()
        statusObservation = nil
        itemObservation?.invalidate()
        itemObservation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        failureObserver = nil
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        player = nil
    }

    deinit {
        player?.pause()
        remove()
    }
}

/// AVPlayer + 原生播放队列骨架（T17）。最小播放面：队列/索引/播放控制 +
/// 状态快照出口，供页面任务（T7-T10）与 T18 在此路径上扩展；T17 验证 (3)
/// 走同一 AVPlayer 路径出声。状态复用 PlaybackPresentation.PlaybackState。
/// 系统回调（KVO/时间观察/通知）均经 Task{@MainActor} 派发进入隔离体。
@MainActor
final class NativePlaybackEngine: NSObject, ObservableObject {
    struct QueueItem: Identifiable, Equatable {
        let id: String
        let title: String
        let url: URL
    }

    @Published private(set) var queue: [QueueItem] = []
    @Published private(set) var currentIndex: Int?
    @Published private(set) var state: PlaybackState = .stopped
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    /// 倍速（0.5…3.0，对齐 PlaybackSnapshot.rate）；用户偏好，不随 stop 丢失。
    @Published private(set) var rate: Double = 1.0
    @Published private(set) var audioDiagnostics = PlaybackAudioDiagnostics()
    /// 断点恢复起始位置：调用方在 playQueue 前设置，引擎首次拿到时长后自动补 seek。
    var pendingSeek: Double?
    var onFinish: (() -> Void)?
    var onFailure: ((String) -> Void)?
    private var generation = UUID()
    private var wantsPlayback = false
    private var preparingAudio = false
    private var hasActivatedSession = false

    /// 状态/进度快照出口（主队列；UI 亦可直接订阅 @Published）。
    var onEvent: ((PlaybackState, Double) -> Void)?

    private var player: AVPlayer?
    private let observations = PlaybackObservations()
    private let preparation = PlaybackObservations()
    private var preparedItem: QueueItem?
    private var preparedMetadata: PlaybackAudioDiagnostics?
    private let loadAudioMetadata: @MainActor @Sendable (AVAsset) async -> PlaybackAudioDiagnostics

    init(loadAudioMetadata: (@MainActor @Sendable (AVAsset) async -> PlaybackAudioDiagnostics)? = nil) {
        self.loadAudioMetadata = loadAudioMetadata ?? Self.readAudioMetadata
        super.init()
    }

    func hasPrepared(id: String, url: URL) -> Bool {
        preparedItem?.id == id && preparedItem?.url == url && preparation.player != nil
    }

    func cancelPrepared() {
        preparation.player?.cancelPendingPrerolls()
        preparation.player?.pause()
        preparation.remove()
        preparedItem = nil
        preparedMetadata = nil
    }

    private func makePlayer(for item: QueueItem) -> AVPlayer {
        let playerItem = AVPlayerItem(url: item.url)
        playerItem.preferredForwardBufferDuration = item.url.isFileURL ? 0 : 10
        playerItem.preferredPeakBitRate = 0
        playerItem.audioTimePitchAlgorithm = .spectral
        let player = AVPlayer(playerItem: playerItem)
        player.automaticallyWaitsToMinimizeStalling = true
        return player
    }

    func prepareNext(_ item: QueueItem) {
        if hasPrepared(id: item.id, url: item.url) { return }
        cancelPrepared()
        preparedItem = item
        let player = makePlayer(for: item)
        preparation.player = player
        preparation.statusObservation = player.observe(\.status, options: [.initial, .new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                guard let self, preparation.player === player else { return }
                if player.status == .failed { cancelPrepared(); return }
                guard player.status == .readyToPlay, preparation.metadataTask == nil,
                      let asset = player.currentItem?.asset else { return }
                // preroll 要求 readyToPlay 且 rate 为零；它不会提前发声。
                player.preroll(atRate: Float(rate), completionHandler: nil)
                preparation.metadataTask = Task { [weak self, loadAudioMetadata] in
                    let metadata = await loadAudioMetadata(asset)
                    guard !Task.isCancelled, let self, preparation.player === player else { return }
                    preparedMetadata = metadata
                    let enriched = await Self.enrichAudioMetadata(metadata, asset: asset)
                    guard !Task.isCancelled, preparation.player === player else { return }
                    preparedMetadata = enriched
                }
            }
        }
    }

    func playQueue(_ items: [QueueItem], startIndex: Int = 0) {
        guard !items.isEmpty, items.indices.contains(startIndex) else { return }
        queue = items
        play(at: startIndex)
    }

    func play(at index: Int) {
        guard queue.indices.contains(index) else { return }
        currentIndex = index
        let item = queue[index]
        observations.remove()
        self.player?.pause()
        generation = UUID()
        let token = generation
        wantsPlayback = true
        preparingAudio = true
        hasActivatedSession = false
        audioDiagnostics = PlaybackAudioDiagnostics()
        let warmed = hasPrepared(id: item.id, url: item.url) ? preparation.player : nil
        let metadata = warmed == nil ? nil : preparedMetadata
        // 移交同一个播放器，保留已缓冲的音频；只撤销预备阶段的观察者。
        if warmed != nil { preparation.player = nil }
        cancelPrepared()
        let player = warmed ?? makePlayer(for: item)
        player.cancelPendingPrerolls()
        self.player = player
        observations.player = player
        state = .buffering
        position = 0
        duration = 0

        observations.timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            let seconds = time.seconds
            Task { @MainActor [weak self] in
                guard let self, generation == token, seconds.isFinite else { return }
                position = max(0, seconds)
                if let length = self.player?.currentItem?.duration.seconds, length.isFinite, length > 0, duration != length { duration = length }
                // 断点恢复：手动 seek 有 duration>0 guard，此前会 no-op；首次拿到时长后补 seek。
                // 防抖 0.5s：位置已接近目标（如目标 <0.5s）则免 seek，但仍消费掉避免残留到下一曲。
                if let target = pendingSeek, duration > 0 {
                    pendingSeek = nil
                    if abs(position - target) > 0.5 {
                        self.player?.seek(to: CMTime(seconds: target, preferredTimescale: 600))
                        position = target
                    }
                }
                emit()
            }
        }
        observations.statusObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                guard let self, generation == token else { return }
                applyTimeControl(player.timeControlStatus)
            }
        }
        observations.itemObservation = player.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            let status = item.status
            let message = item.error?.localizedDescription ?? "系统无法解码此音频。"
            Task { @MainActor [weak self] in
                guard let self, generation == token else { return }
                if status == .failed { failPlayback(message, generation: token) }
                else if status == .readyToPlay {
                    prepareAudio(generation: token, initialMetadata: metadata)
                }
            }
        }
        observations.failureObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: player.currentItem, queue: .main
        ) { [weak self] notification in
            let message = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError)?.localizedDescription
                ?? "音频播放中断。"
            Task { @MainActor [weak self] in self?.failPlayback(message, generation: token) }
        }
        observations.endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, generation == token else { return }
                advanceOrStop()
            }
        }
        observations.routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, generation == token, state != .failed else { return }
                if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { pause() }
                guard !preparingAudio, hasActivatedSession else { return }
                // A preference change can itself issue a route notification; do not negotiate recursively.
                configureOutput(requestSampleRate: reason != AVAudioSession.RouteChangeReason.routeConfigurationChange.rawValue)
            }
        }
        emit()
    }

    func pause() {
        wantsPlayback = false
        player?.pause()
        state = .paused
        emit()
    }

    func resume() {
        wantsPlayback = true
        guard !preparingAudio else { return }
        configureOutput(requestSampleRate: true, activate: true)
        player?.play()
        // iOS 15 的 play() 会把 rate 重置为 1.0，恢复播放后需补设倍速。
        if rate != 1.0 { player?.rate = Float(rate) }
    }

    /// 设置倍速（clamp 0.5…3.0）。播放/缓冲态直接落写（缓冲态写入被 AVPlayer 尊重，
    /// 等待结束按新倍速起播）；暂停/无播放器时仅存值，下次 play/resume 生效。
    func setRate(_ newRate: Double) {
        let clamped = PlaybackRatePolicy.clamped(newRate)
        rate = clamped
        if let player, PlaybackRatePolicy.writesToPlayer(avTimeControlStatusRaw: player.timeControlStatus.rawValue) {
            player.rate = Float(clamped)
        }
    }

    func seek(_ seconds: Double) {
        guard duration > 0, seconds.isFinite else { return }
        pendingSeek = nil // 手动 seek 即明确意图，取消待恢复位置
        let target = max(0, min(duration, seconds))
        player?.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        position = target
    }

    func next() {
        guard let index = currentIndex, index + 1 < queue.count else { return }
        play(at: index + 1)
    }

    func previous() {
        guard let index = currentIndex, index > 0 else { return }
        play(at: index - 1)
    }

    func stop(preservingPreparation: Bool = false) {
        if !preservingPreparation { cancelPrepared() }
        generation = UUID()
        wantsPlayback = false
        preparingAudio = false
        hasActivatedSession = false
        player?.pause()
        observations.remove()
        player = nil
        state = .stopped
        position = 0
        duration = 0
        audioDiagnostics = PlaybackAudioDiagnostics()
        pendingSeek = nil // 清除待恢复位置；rate 保留（用户偏好，不随 stop 丢失）
        emit()
    }

    // MARK: 内部

    private func prepareAudio(generation token: UUID, initialMetadata: PlaybackAudioDiagnostics? = nil) {
        guard preparingAudio, observations.metadataTask == nil, let item = player?.currentItem else { return }
        let asset = item.asset
        if let initialMetadata { receiveAudioMetadata(initialMetadata, generation: token) }
        observations.metadataTask = Task { [weak self, loadAudioMetadata] in
            let metadata: PlaybackAudioDiagnostics
            if let initialMetadata { metadata = initialMetadata }
            else { metadata = await loadAudioMetadata(asset) }
            guard !Task.isCancelled, self?.generation == token, self?.state != .failed else { return }
            self?.receiveAudioMetadata(metadata, generation: token)
            let enriched = await Self.enrichAudioMetadata(metadata, asset: asset)
            guard !Task.isCancelled, self?.generation == token, self?.state != .failed else { return }
            self?.receiveAudioMetadata(enriched, generation: token)
            self?.observations.metadataTask = nil
        }
        // Diagnostic reads must not indefinitely hold a ready-to-play stream at the start.
        guard preparingAudio else { return }
        observations.preparationTimeoutTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 1_500_000_000) }
            catch { return }
            self?.finishPreparing(generation: token)
        }
    }

    private func receiveAudioMetadata(_ metadata: PlaybackAudioDiagnostics, generation token: UUID) {
        guard generation == token, state != .failed else { return }
        var updated = metadata
        updated.outputSampleRate = audioDiagnostics.outputSampleRate
        updated.outputChannels = audioDiagnostics.outputChannels
        updated.outputName = audioDiagnostics.outputName
        updated.outputNote = audioDiagnostics.outputNote
        if !preparingAudio, updated.sampleRatesDiffer, updated.outputNote == nil {
            updated.outputNote = "参数在起播后取得，暂停再播放可尝试匹配音轨采样率。"
        }
        if updated != audioDiagnostics { audioDiagnostics = updated }
        // Late diagnostics must not restart playback or change the active hardware clock mid-song.
        if preparingAudio { finishPreparing(generation: token) }
    }

    private func finishPreparing(generation token: UUID) {
        guard generation == token, preparingAudio, state != .failed else { return }
        preparingAudio = false
        observations.preparationTimeoutTask?.cancel()
        observations.preparationTimeoutTask = nil
        if wantsPlayback {
            configureOutput(requestSampleRate: true, activate: true)
            player?.play()
            if rate != 1 { player?.rate = Float(rate) }
        }
    }

    private static func readAudioMetadata(_ asset: AVAsset) async -> PlaybackAudioDiagnostics {
        var info = PlaybackAudioDiagnostics()
        do {
            if let track = try await asset.loadTracks(withMediaType: .audio).first {
                let bitRate = try? await track.load(.estimatedDataRate)
                info.estimatedBitRate = bitRate.flatMap { $0.isFinite && $0 > 0 ? Double($0) : nil }
                if info.estimatedBitRate != nil { info.bitRateSource = "系统音轨估算" }
                if let format = try await track.load(.formatDescriptions).first,
                   let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                    let codec = PlaybackAudioDiagnostics.codecName(stream.mFormatID)
                    let bits = PlaybackAudioDiagnostics.sourceBitDepth(codec: codec, bitsPerChannel: Int(stream.mBitsPerChannel),
                                                                      formatFlags: stream.mFormatFlags)
                    info = .init(codec: codec, sampleRate: stream.mSampleRate, bitDepth: bits,
                                 channels: Int(stream.mChannelsPerFrame), estimatedBitRate: info.estimatedBitRate,
                                 bitDepthSource: codec == "ALAC" ? "ALAC 源位深标记" : "音轨格式描述",
                                 bitRateSource: info.bitRateSource)
                }
            }
        } catch { /* A failed system metadata read can still be recovered from the stream header. */ }
        return info
    }

    private static func enrichAudioMetadata(_ metadata: PlaybackAudioDiagnostics, asset: AVAsset) async -> PlaybackAudioDiagnostics {
        var info = metadata
        guard !Task.isCancelled, let url = (asset as? AVURLAsset)?.url,
              info.fileBytes == nil || info.estimatedBitRate == nil ||
                (info.bitDepth == nil && !PlaybackAudioDiagnostics.isLossy(info.codec)) else { return info }
        let duration = try? await asset.load(.duration).seconds
        if let header = try? await StreamingAudioMetadata.inspect(url: url, duration: duration) {
            info.fileBytes = header.fileBytes
            if let codec = header.codec { info.codec = codec }
            if let sampleRate = header.sampleRate { info.sampleRate = sampleRate }
            if let bits = header.bitDepth { info.bitDepth = bits; info.bitDepthSource = header.bitDepthSource }
            if let channels = header.channels { info.channels = channels }
            if let bitRate = header.estimatedBitRate {
                info.estimatedBitRate = bitRate
                info.bitRateSource = header.bitRateSource
            }
        }
        return info
    }

    private func configureOutput(requestSampleRate: Bool, activate: Bool = false) {
        let session = AVAudioSession.sharedInstance()
        var note = requestSampleRate ? nil : audioDiagnostics.outputNote
        do {
            if activate && (session.category != .playback || session.mode != .default || !session.categoryOptions.isEmpty) {
                try session.setCategory(.playback, mode: .default, options: [])
            }
            if requestSampleRate, let sampleRate = audioDiagnostics.sampleRate,
               session.preferredSampleRate != sampleRate {
                do { try session.setPreferredSampleRate(sampleRate) }
                catch { note = "设备未接受音轨采样率，使用系统可用输出。" }
            }
            if activate {
                try session.setActive(true)
                hasActivatedSession = true
            }
        } catch {
            if activate { hasActivatedSession = false }
            note = "音频输出配置失败：\(error.localizedDescription)"
        }
        var info = audioDiagnostics
        info.setOutput(sampleRate: hasActivatedSession ? session.sampleRate : 0,
                       channels: hasActivatedSession ? session.outputNumberOfChannels : 0,
                       name: hasActivatedSession ? session.currentRoute.outputs.map(\.portName).joined(separator: "、") : "",
                       note: note)
        if info != audioDiagnostics { audioDiagnostics = info }
    }

    private func failPlayback(_ message: String, generation token: UUID) {
        guard generation == token, state != .failed else { return }
        wantsPlayback = false
        preparingAudio = false
        observations.metadataTask?.cancel()
        observations.metadataTask = nil
        observations.preparationTimeoutTask?.cancel()
        observations.preparationTimeoutTask = nil
        player?.pause()
        state = .failed
        emit()
        onFailure?(message)
    }

    private func applyTimeControl(_ status: AVPlayer.TimeControlStatus) {
        guard state != .failed else { return }
        switch status {
        case .playing:
            state = .playing
            // 引擎是 rate 唯一所有者：进入播放态即校正（覆盖启动缓冲窗口内的选档、
            // 以及 play() 等任何把 player.rate 拉回 1.0 的路径；幂等写、开销可忽略）。
            if let player, player.rate != Float(rate) { player.rate = Float(rate) }
        case .waitingToPlayAtSpecifiedRate:
            state = wantsPlayback ? .buffering : .paused
        case .paused:
            state = wantsPlayback && (preparingAudio || position < 0.05) ? .buffering : .paused
        @unknown default:
            break
        }
        emit()
    }

    private func advanceOrStop() {
        if let index = currentIndex, index + 1 < queue.count {
            play(at: index + 1)
        } else {
            stop(preservingPreparation: true)
            onFinish?()
        }
    }

    private func emit() {
        onEvent?(state, position)
    }

}
#endif
