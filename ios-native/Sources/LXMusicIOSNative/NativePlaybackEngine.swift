#if canImport(UIKit)
import AVFoundation
@preconcurrency import MusicKit
import Foundation

/// Own the observations with their player so releasing an engine also stops callbacks and audio.
final class PlaybackObservations {
    var player: AVPlayer?
    var timeObserver: Any?
    var boundaryObserver: Any?
    var statusObservation: NSKeyValueObservation?
    var itemObservation: NSKeyValueObservation?
    var endObserver: NSObjectProtocol?
    var failureObserver: NSObjectProtocol?
    var routeObserver: NSObjectProtocol?
    var interruptionObserver: NSObjectProtocol?
    var resetObserver: NSObjectProtocol?
    var metadataTask: Task<Void, Never>?
    var silenceTask: Task<Void, Never>?
    var silenceTimeoutTask: Task<Void, Never>?
    var preparationTimeoutTask: Task<Void, Never>?

    func remove() {
        metadataTask?.cancel()
        metadataTask = nil
        silenceTask?.cancel()
        silenceTask = nil
        silenceTimeoutTask?.cancel()
        silenceTimeoutTask = nil
        preparationTimeoutTask?.cancel()
        preparationTimeoutTask = nil
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let boundaryObserver { player?.removeTimeObserver(boundaryObserver) }
        boundaryObserver = nil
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
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        interruptionObserver = nil
        if let resetObserver { NotificationCenter.default.removeObserver(resetObserver) }
        resetObserver = nil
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
    @Published private(set) var audioDiagnostics = PlaybackAudioDiagnostics()
    /// 断点恢复起始位置：调用方在 playQueue 前设置，引擎首次拿到时长后自动补 seek。
    var pendingSeek: Double?
    var onFinish: (() -> Void)?
    var onFailure: ((String) -> Void)?
    var onSystemPause: (() -> Void)?
    var onInterruptionBegan: (() -> Void)?
    var onInterruptionEnded: ((Bool) -> Void)?
    var canTransition: ((String) -> Bool)?
    var onTransition: ((String) -> Void)?
    private var officialSong: Song?
    private var officialQueueInstalled = false
    private var officialTask: Task<Void, Never>?
    var usesOfficialPlayer: Bool { officialSong != nil }
    var needsReload: Bool { usesOfficialPlayer ? state == .failed : player == nil || player?.currentItem?.status == .failed }
    private var generation = UUID()
    private var wantsPlayback = false
    private var preparingAudio = false
    private var hasActivatedSession = false
    private var interrupted = false
    private var resumeAfterInterruption = false
    private var seekingResume = false

    /// 状态/进度快照出口（主队列；UI 亦可直接订阅 @Published）。
    var onEvent: ((PlaybackState, Double) -> Void)?

    private var player: AVPlayer?
    private let observations = PlaybackObservations()
    private let preparation = PlaybackObservations()
    private let sessionObservations = PlaybackObservations()
    private var preparedItem: QueueItem?
    private var preparedMetadata: PlaybackAudioDiagnostics?
    private var preparedBounds: MusicSilenceBounds?
    private var audioBounds: MusicSilenceBounds?
    private var preparedReady = false
    private var preparationStarted = false
    private var preparedSilencePending = false
    private var skipSilence = false
    private var crossfadeDuration: Double = 0
    private var silencePending = false
    private var startingSeek = false
    private var fadeTask: Task<Void, Never>?
    private var fadeGeneration = UUID()
    private var manualSeek = false
    private var seekGeneration = UUID()
    private var transitionTimes: [Double] = []
    /// T5 缓冲看门狗（FR-203/AC-203）：仅远端项在 `.buffering` 且等待播放时武装；
    /// 零推进窗口判定见 PlaybackBufferWatchdog 纯逻辑（Linux 单测覆盖两态）。
    /// 判死链经 failPlayback 走既有失败/恢复路径（C-004 不另起一套）。
    private var bufferWatchdog = PlaybackBufferWatchdog()
    private var bufferWatchdogTask: Task<Void, Never>?
    private var activeStreamRoute: PlaybackStreamRoute?
    private var startupTiming = AppleMusicStartupTiming()
    private let loadAudioMetadata: @MainActor @Sendable (AVAsset) async -> PlaybackAudioDiagnostics
    private let loadSilenceBounds: @Sendable (URL) async -> MusicSilenceBounds?
    private let preroll: @MainActor (AVPlayer, @escaping @Sendable (Bool) -> Void) -> Void

    init(loadAudioMetadata: (@MainActor @Sendable (AVAsset) async -> PlaybackAudioDiagnostics)? = nil,
         loadSilenceBounds: @escaping @Sendable (URL) async -> MusicSilenceBounds? = { await MusicSilenceAnalyzer.shared.bounds(for: $0) },
         preroll: @escaping @MainActor (AVPlayer, @escaping @Sendable (Bool) -> Void) -> Void = { $0.preroll(atRate: 1, completionHandler: $1) }) {
        self.loadAudioMetadata = loadAudioMetadata ?? Self.readAudioMetadata
        self.loadSilenceBounds = loadSilenceBounds
        self.preroll = preroll
        super.init()
        sessionObservations.interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                if type == AVAudioSession.InterruptionType.began.rawValue {
                    guard !interrupted else { return }
                    interrupted = true
                    resumeAfterInterruption = wantsPlayback
                    player?.pause()
                    cancelPrepared()
                    state = .paused
                    emit()
                    onInterruptionBegan?()
                } else if type == AVAudioSession.InterruptionType.ended.rawValue {
                    guard interrupted else { return }
                    interrupted = false
                    let allowed = AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
                    let resume = resumeAfterInterruption
                    resumeAfterInterruption = false
                    if let onInterruptionEnded { onInterruptionEnded(allowed) }
                    else if allowed && resume { self.resume() }
                    else { pause() }
                }
            }
        }
        sessionObservations.routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self else { return }
                if fadeTask != nil { cancelPrepared() }
                if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                    pause()
                    cancelPrepared()
                    onSystemPause?()
                }
                guard !preparingAudio, hasActivatedSession, !interrupted else { return }
                configureOutput(requestSampleRate: reason != AVAudioSession.RouteChangeReason.routeConfigurationChange.rawValue)
            }
        }
        sessionObservations.resetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let position = pendingSeek ?? self.position
                stop()
                interrupted = false
                self.position = position
                pendingSeek = position
                state = .paused
                emit()
                // Media services reset requires a fresh user action before restarting audio.
                onSystemPause?()
            }
        }
    }

    func hasPrepared(id: String, url: URL) -> Bool {
        preparedReady && preparedItem?.id == id && preparedItem?.url == url && preparation.player?.currentItem?.status == .readyToPlay
    }

    func configureTransitions(skipSilence: Bool, crossfadeDuration: Double) {
        let duration = crossfadeDuration.isFinite ? min(8, max(0, crossfadeDuration)) : 0
        guard self.skipSilence != skipSilence || self.crossfadeDuration != duration else { return }
        let wasSkippingSilence = self.skipSilence
        cancelPrepared()
        self.skipSilence = skipSilence
        self.crossfadeDuration = duration
        if !skipSilence {
            audioBounds = nil
            silencePending = false
            observations.silenceTask?.cancel()
            if startingSeek {
                startingSeek = false
                manualSeek = true
                player?.currentItem?.cancelPendingSeeks()
                beginPlayback(generation: generation)
            } else if preparingAudio, audioDiagnostics.codec != nil {
                finishPreparing(generation: generation)
            }
        } else if !wasSkippingSilence, let currentIndex, queue.indices.contains(currentIndex) {
            inspectSilence(queue[currentIndex].url, generation: generation)
        }
    }

    func cancelPrepared() {
        fadeGeneration = UUID()
        fadeTask?.cancel()
        fadeTask = nil
        player?.volume = 1
        preparation.player?.cancelPendingPrerolls()
        preparation.player?.currentItem?.cancelPendingSeeks()
        preparation.player?.pause()
        preparation.remove()
        preparedItem = nil
        preparedMetadata = nil
        preparedBounds = nil
        preparedReady = false
        preparationStarted = false
        preparedSilencePending = false
        if let observer = observations.boundaryObserver { player?.removeTimeObserver(observer) }
        observations.boundaryObserver = nil
        transitionTimes = []
    }

    private func makePlayer(for item: QueueItem, route: PlaybackStreamRoute) -> AVPlayer {
        // T3 流式通道：已注册的流式文件经自定义 scheme 走 AVAssetResourceLoader
        // 供给（AVPlayer 侧 URL 宿主为不透明 token，真实路径不进 URL），
        // 其余项保持既有直连行为；水位策略见 PlaybackStreamRoute.forwardBufferDuration。
        let playerItem: AVPlayerItem
        switch route {
        case .proxied(let proxy):
            let asset = AVURLAsset(url: proxy)
            asset.resourceLoader.setDelegate(StreamingMediaResourceLoader.shared, queue: StreamingMediaResourceLoader.shared.queue)
            playerItem = AVPlayerItem(asset: asset)
        case .direct(let url):
            playerItem = AVPlayerItem(url: url)
        }
        playerItem.preferredForwardBufferDuration = route.startupBufferDuration
        playerItem.preferredPeakBitRate = 0
        let player = AVPlayer(playerItem: playerItem)
        player.automaticallyWaitsToMinimizeStalling = true
        return player
    }

    func prepareNext(_ item: QueueItem) {
        if preparedItem == item, preparation.player != nil { return }
        cancelPrepared()
        preparedItem = item
        let player = makePlayer(for: item, route: PlaybackStreamRoute.resolve(item.url))
        preparation.player = player
        preparation.itemObservation = player.currentItem?.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor [weak self] in
                guard let self, preparation.player === player else { return }
                cancelPrepared()
            }
        }
        preparation.statusObservation = player.observe(\.status, options: [.initial, .new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                guard let self, preparation.player === player else { return }
                if player.status == .failed { cancelPrepared(); return }
                guard player.status == .readyToPlay, !preparationStarted,
                      let asset = player.currentItem?.asset else { return }
                preparationStarted = true
                preparation.metadataTask = Task { [weak self, loadAudioMetadata] in
                    let metadata = await loadAudioMetadata(asset)
                    guard !Task.isCancelled, let self, preparation.player === player else { return }
                    preparedMetadata = metadata
                    let enriched = await Self.enrichAudioMetadata(metadata, asset: asset)
                    guard !Task.isCancelled, preparation.player === player else { return }
                    preparedMetadata = enriched
                }
                let shouldInspect = skipSilence
                preparedSilencePending = true
                preparation.silenceTask = Task { [weak self, loadSilenceBounds] in
                    let bounds = shouldInspect ? await loadSilenceBounds(item.url) : nil
                    guard !Task.isCancelled else { return }
                    self?.finishPreparedSilence(player, bounds: bounds)
                }
                // Optional analysis must leave time for preroll before the overall preparation deadline.
                preparation.silenceTimeoutTask = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
                    self?.finishPreparedSilence(player, bounds: nil)
                }
            }
        }
        preparation.preparationTimeoutTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
            guard let self, preparation.player === player, !preparedReady else { return }
            cancelPrepared()
        }
    }

    private func finishPreparedSilence(_ player: AVPlayer, bounds: MusicSilenceBounds?) {
        guard preparation.player === player, preparedSilencePending else { return }
        preparedSilencePending = false
        preparation.silenceTimeoutTask?.cancel()
        preparation.silenceTimeoutTask = nil
        preparation.silenceTask?.cancel()
        preparation.silenceTask = nil
        preparedBounds = bounds
        if let bounds, bounds.start > 0 {
            player.seek(to: CMTime(seconds: bounds.start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] success in
                Task { @MainActor [weak self] in
                    guard let self, preparation.player === player else { return }
                    if success { prerollPrepared(player) }
                    else { cancelPrepared() }
                }
            }
        } else { prerollPrepared(player) }
    }

    private func prerollPrepared(_ player: AVPlayer) {
        guard preparation.player === player else { return }
        preroll(player) { [weak self] success in
            Task { @MainActor [weak self] in
                guard let self, preparation.player === player else { return }
                guard success, player.currentItem?.status == .readyToPlay else { cancelPrepared(); return }
                preparedReady = true
                preparation.preparationTimeoutTask?.cancel()
                preparation.preparationTimeoutTask = nil
                armTransitionBoundary()
            }
        }
    }

    func playQueue(_ items: [QueueItem], startIndex: Int = 0) {
        guard !items.isEmpty, items.indices.contains(startIndex) else { return }
        queue = items
        play(at: startIndex)
    }

    func play(at index: Int) {
        play(at: index, continuingPrepared: false)
    }

    private func play(at index: Int, continuingPrepared: Bool) {
        guard queue.indices.contains(index) else { return }
        let startupBeganAt = ProcessInfo.processInfo.systemUptime
        stopOfficial()
        currentIndex = index
        let item = queue[index]
        observations.remove()
        self.player?.pause()
        generation = UUID()
        let token = generation
        wantsPlayback = true
        preparingAudio = true
        if !continuingPrepared { hasActivatedSession = false }
        let oldOutput = audioDiagnostics
        audioDiagnostics = PlaybackAudioDiagnostics()
        let warmed = preparedItem == item && preparation.player?.currentItem?.status != .failed ? preparation.player : nil
        let metadata = warmed == nil ? nil : preparedMetadata
        let bounds = warmed == nil ? nil : preparedBounds
        // 移交同一个播放器，保留已缓冲的音频；只撤销预备阶段的观察者。
        if warmed != nil { preparation.player = nil }
        cancelPrepared()
        // T5：路由随项解析并存档，供看门狗按通道选取进展信号（直链=loadedTimeRanges，
        // 流式通道=受控缓存文件落盘推进）；本地文件不武装看门狗（无网络死链面）。
        // 换项即解除旧窗口：跳歌/自动切歌可在旧项 buffering 中直入本函数，
        // 不解除会让新项继承旧窗口且轮询任务随旧 generation 退出。
        disarmBufferWatchdog()
        let route = PlaybackStreamRoute.resolve(item.url)
        activeStreamRoute = route
        let player = warmed ?? makePlayer(for: item, route: route)
        player.cancelPendingPrerolls()
        self.player = player
        player.volume = 1
        observations.player = player
        seekingResume = false
        startingSeek = false
        manualSeek = pendingSeek != nil
        audioBounds = bounds
        silencePending = false
        state = .buffering
        position = player.currentTime().seconds.isFinite ? max(0, player.currentTime().seconds) : 0
        let startupToken: UUID? = if case .proxied = route { token } else { nil }
        startupTiming.begin(generation: startupToken, at: startupBeganAt, position: position)
        duration = player.currentItem?.duration.seconds.isFinite == true ? max(0, player.currentItem!.duration.seconds) : 0
        if continuingPrepared {
            preparingAudio = false
            audioDiagnostics = metadata ?? PlaybackAudioDiagnostics()
            audioDiagnostics.outputSampleRate = oldOutput.outputSampleRate
            audioDiagnostics.outputChannels = oldOutput.outputChannels
            audioDiagnostics.outputName = oldOutput.outputName
            player.play()
        } else if skipSilence, bounds == nil {
            inspectSilence(item.url, generation: token)
        }

        observations.timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, generation == token,
                      let seconds = self.player?.currentTime().seconds, seconds.isFinite else { return }
                if let event = startupTiming.progress(generation: token, at: ProcessInfo.processInfo.systemUptime,
                    position: seconds, isPlaying: wantsPlayback && !interrupted && !preparingAudio &&
                        !startingSeek && !seekingResume && pendingSeek == nil && self.player?.timeControlStatus == .playing) {
                    AppleMusicStreamTiming.emit(phase: event.phase.rawValue, milliseconds: event.milliseconds)
                }
                position = max(0, seconds)
                if let length = self.player?.currentItem?.duration.seconds, length.isFinite, length > 0, duration != length {
                    duration = length
                    armTransitionBoundary()
                }
                // 断点恢复：手动 seek 有 duration>0 guard，此前会 no-op；首次拿到时长后补 seek。
                // 防抖 0.5s：位置已接近目标（如目标 <0.5s）则免 seek，但仍消费掉避免残留到下一曲。
                if let target = pendingSeek, duration > 0 {
                    let target = target.isFinite ? max(0, min(duration, target)) : 0
                    pendingSeek = target
                    if seekingResume { position = target }
                    else if abs(position - target) > 0.5 {
                        seekingResume = true
                        self.player?.seek(to: CMTime(seconds: target, preferredTimescale: 600)) { [weak self] finished in
                            Task { @MainActor [weak self] in
                                guard let self, generation == token, pendingSeek == target else { return }
                                seekingResume = false
                                if finished { pendingSeek = nil; position = target }
                                emit()
                            }
                        }
                        position = target
                    } else { pendingSeek = nil }
                }
                updateTransition()
                guard generation == token else { return }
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
                    if let event = startupTiming.itemReady(generation: token, at: ProcessInfo.processInfo.systemUptime) {
                        AppleMusicStreamTiming.emit(phase: event.phase.rawValue, milliseconds: event.milliseconds)
                    }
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
        if continuingPrepared { onTransition?(item.id) }
        emit()
    }

    func pause() {
        resumeAfterInterruption = false
        wantsPlayback = false
        if fadeTask != nil { cancelPrepared() }
        if usesOfficialPlayer {
            officialTask?.cancel()
            ApplicationMusicPlayer.shared.pause()
        }
        player?.pause()
        state = .paused
        emit()
    }

    func resume() {
        wantsPlayback = true
        if interrupted { resumeAfterInterruption = true; return }
        if let song = officialSong { startOfficial(song); return }
        if needsReload, let currentIndex {
            pendingSeek = pendingSeek ?? position
            play(at: currentIndex)
            return
        }
        guard !preparingAudio else { return }
        configureOutput(requestSampleRate: true, activate: true)
        player?.play()
    }

    func seek(_ seconds: Double) {
        guard duration > 0, seconds.isFinite else { return }
        if usesOfficialPlayer {
            position = min(duration, max(0, seconds))
            if officialQueueInstalled, ApplicationMusicPlayer.shared.isPreparedToPlay {
                pendingSeek = nil
                ApplicationMusicPlayer.shared.playbackTime = position
            } else { pendingSeek = position }
            emit()
            return
        }
        cancelPrepared()
        manualSeek = true
        startingSeek = false
        let token = generation
        let seekToken = UUID()
        seekGeneration = seekToken
        player?.currentItem?.cancelPendingSeeks()
        pendingSeek = nil // 手动 seek 即明确意图，取消待恢复位置
        seekingResume = true
        let target = max(0, min(duration, seconds))
        player?.seek(to: CMTime(seconds: target, preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, generation == token, seekGeneration == seekToken else { return }
                seekingResume = false
                if preparingAudio { beginPlayback(generation: token) }
            }
        }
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
        stopOfficial()
        resumeAfterInterruption = false
        if !preservingPreparation || fadeTask != nil { cancelPrepared() }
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
        pendingSeek = nil
        seekingResume = false
        startingSeek = false
        silencePending = false
        audioBounds = nil
        emit()
    }

    // MARK: Apple Music 订阅播放

    func playOfficial(_ song: Song) {
        let offset = pendingSeek
        stop()
        currentIndex = nil
        queue = []
        activeStreamRoute = nil
        officialSong = song
        wantsPlayback = true
        duration = song.duration ?? 0
        pendingSeek = offset
        position = offset ?? 0
        startOfficial(song)
    }

    private func stopOfficial() {
        guard usesOfficialPlayer else { return }
        officialTask?.cancel()
        ApplicationMusicPlayer.shared.stop()
        officialSong = nil
        officialQueueInstalled = false
    }

    private func startOfficial(_ song: Song) {
        let previous = officialTask
        previous?.cancel()
        let token = generation
        let music = ApplicationMusicPlayer.shared
        state = .buffering
        emit()
        officialTask = Task { [weak self] in
            // MusicKit 播放器是共享实例，等旧 play() 返回后再操作下一首的队列。
            await previous?.value
            guard !Task.isCancelled, self?.generation == token else { return }
            do {
                if self?.officialQueueInstalled == false {
                    music.queue = .init(for: [song])
                    music.state.repeatMode = MusicPlayer.RepeatMode.none
                    music.state.shuffleMode = MusicPlayer.ShuffleMode.off
                    self?.officialQueueInstalled = true
                }
                if !music.isPreparedToPlay { try await music.prepareToPlay() }
                try Task.checkCancellation()
                if let offset = self?.pendingSeek {
                    music.playbackTime = max(0, min(song.duration ?? offset, offset))
                    self?.pendingSeek = nil
                }
                try await music.play()
                if Task.isCancelled { music.pause(); return }
                let started = ProcessInfo.processInfo.systemUptime
                var heardPlayback = false
                while !Task.isCancelled, self?.generation == token {
                    let status = music.state.playbackStatus
                    if status == .playing { heardPlayback = true }
                    // play() can return before MusicKit publishes the new queue's playing state.
                    if !heardPlayback && (status == .stopped || status == .paused) {
                        if ProcessInfo.processInfo.systemUptime - started >= 15 {
                            self?.failPlayback("Apple Music 未能开始播放。", generation: token)
                            return
                        }
                    } else if self?.syncOfficialPlayback(music) != true { return }
                    try await Task.sleep(nanoseconds: 250_000_000)
                }
            } catch {
                guard !Task.isCancelled, let self, self.generation == token else { return }
                self.failPlayback(error.localizedDescription, generation: token)
            }
        }
    }

    private func syncOfficialPlayback(_ music: ApplicationMusicPlayer) -> Bool {
        let time = music.playbackTime
        switch music.state.playbackStatus {
        case .playing, .seekingForward, .seekingBackward:
            let started = state != .playing
            state = .playing
            if started { configureOutput(requestSampleRate: false) }
            if #available(iOS 16, *) {
                let quality = music.state.audioVariant?.playbackQualityName
                if audioDiagnostics.officialQuality != quality { audioDiagnostics.officialQuality = quality }
            }
        case .interrupted:
            state = .paused
        case .paused where music.queue.currentEntry != nil && !(duration > 0 && position >= duration - 1 && time == 0):
            state = .paused
        case .paused, .stopped:
            let ended = music.queue.currentEntry == nil || (duration > 0 && max(position, time) >= duration - 1)
            if ended {
                stop()
                onFinish?()
            } else {
                failPlayback("Apple Music 播放已停止。", generation: generation)
            }
            return false
        @unknown default: return true
        }
        if time.isFinite { position = max(0, time) }
        emit()
        return true
    }

    // MARK: 内部

    private func inspectSilence(_ url: URL, generation token: UUID) {
        observations.silenceTask?.cancel()
        silencePending = preparingAudio
        observations.silenceTask = Task { [weak self, loadSilenceBounds] in
            let bounds = await loadSilenceBounds(url)
            guard !Task.isCancelled, let self, generation == token, skipSilence else { return }
            audioBounds = bounds
            silencePending = false
            armTransitionBoundary()
            if preparingAudio, audioDiagnostics.codec != nil { finishPreparing(generation: token) }
        }
    }

    private func armTransitionBoundary() {
        guard let player, let next = preparation.player, preparedReady,
              let end = PlaybackTransitionPolicy.end(duration: duration, silenceEnd: skipSilence ? audioBounds?.end : nil) else { return }
        let nextEnd = PlaybackTransitionPolicy.end(duration: next.currentItem?.duration.seconds ?? 0,
                                                   silenceEnd: skipSilence ? preparedBounds?.end : nil) ?? 0
        let contentLength = end - (skipSilence ? audioBounds?.start ?? 0 : 0)
        let overlap = PlaybackTransitionPolicy.overlap(requested: crossfadeDuration, currentEnd: contentLength,
                                                       nextStart: next.currentTime().seconds, nextEnd: nextEnd)
        let times = overlap > 0 ? [end - overlap, end] : [end]
        guard times != transitionTimes else { return }
        if let observer = observations.boundaryObserver { player.removeTimeObserver(observer) }
        transitionTimes = times
        let token = generation
        observations.boundaryObserver = player.addBoundaryTimeObserver(
            forTimes: times.map { NSValue(time: CMTime(seconds: $0, preferredTimescale: 600)) }, queue: .main
        ) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, generation == token, let time = self.player?.currentTime().seconds, time.isFinite else { return }
                position = max(0, time)
                updateTransition()
            }
        }
    }

    private func updateTransition() {
        guard wantsPlayback, !interrupted, !preparingAudio, !seekingResume, pendingSeek == nil,
              state == .playing, let player, player.timeControlStatus == .playing,
              let item = preparedItem, hasPrepared(id: item.id, url: item.url),
              canTransition?(item.id) == true, let next = preparation.player,
              let end = PlaybackTransitionPolicy.end(duration: duration, silenceEnd: skipSilence ? audioBounds?.end : nil) else { return }
        if position >= end {
            // Never discard audible content just because the next URL exists.
            if fadeTask == nil || next.timeControlStatus == .playing { promotePrepared() }
            return
        }
        guard fadeTask == nil else { return }
        let nextStart = next.currentTime().seconds
        let nextDuration = next.currentItem?.duration.seconds ?? 0
        let nextEnd = PlaybackTransitionPolicy.end(duration: nextDuration, silenceEnd: skipSilence ? preparedBounds?.end : nil) ?? 0
        let contentLength = end - (skipSilence ? audioBounds?.start ?? 0 : 0)
        let overlap = PlaybackTransitionPolicy.overlap(requested: crossfadeDuration, currentEnd: contentLength,
                                                       nextStart: nextStart, nextEnd: nextEnd)
        guard overlap > 0, end - position <= overlap else { return }
        startFade(to: next, item: item, end: end, overlap: overlap)
    }

    private func startFade(to next: AVPlayer, item: QueueItem, end: Double, overlap: Double) {
        let token = generation
        let fadeToken = UUID()
        fadeGeneration = fadeToken
        let initialTime = next.currentTime().seconds
        next.volume = 0
        next.play()
        fadeTask = Task { [weak self] in
            var startedAt: Double?
            let deadline = ProcessInfo.processInfo.systemUptime + 1
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
                guard let self, generation == token, fadeGeneration == fadeToken else { return }
                guard wantsPlayback, !interrupted, canTransition?(item.id) == true,
                      preparation.player === next, next.currentItem?.status == .readyToPlay,
                      let outgoing = player, outgoing.timeControlStatus == .playing else {
                    cancelPrepared(); return
                }
                let nextTime = next.currentTime().seconds
                guard next.timeControlStatus == .playing, nextTime.isFinite, nextTime > initialTime else {
                    if startedAt != nil || ProcessInfo.processInfo.systemUptime >= deadline { cancelPrepared(); return }
                    continue
                }
                let now = outgoing.currentTime().seconds
                guard now.isFinite else { cancelPrepared(); return }
                if startedAt == nil { startedAt = now }
                let length = min(overlap, max(0.01, end - startedAt!))
                let gains = PlaybackTransitionPolicy.gains(elapsed: now - startedAt!, duration: length)
                outgoing.volume = gains.outgoing
                next.volume = gains.incoming
                if gains.incoming >= 1 { promotePrepared(); return }
            }
        }
    }

    private func promotePrepared() {
        guard let item = preparedItem, hasPrepared(id: item.id, url: item.url),
              wantsPlayback, !interrupted, canTransition?(item.id) == true else { return }
        pendingSeek = nil
        queue = [item]
        play(at: 0, continuingPrepared: true)
    }

    private func prepareAudio(generation token: UUID, initialMetadata: PlaybackAudioDiagnostics? = nil) {
        guard observations.metadataTask == nil, let item = player?.currentItem else { return }
        let asset = item.asset
        let headerFormat = (asset as? AVURLAsset).flatMap { StreamingMediaChannel.startupFormat(for: $0.url) }
        if let format = initialMetadata ?? headerFormat { receiveAudioMetadata(format, generation: token) }
        observations.metadataTask = Task { [weak self, loadAudioMetadata] in
            let metadata: PlaybackAudioDiagnostics
            if let initialMetadata { metadata = initialMetadata }
            else {
                let measured = await loadAudioMetadata(asset)
                metadata = measured.sampleRate == nil ? (headerFormat ?? measured) : measured
            }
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
            self?.finishPreparing(generation: token, force: true)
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

    private func finishPreparing(generation token: UUID, force: Bool = false) {
        guard generation == token, preparingAudio, !startingSeek, state != .failed,
              force || !silencePending else { return }
        if skipSilence, !manualSeek, pendingSeek == nil, let start = audioBounds?.start, start > position,
           let player {
            startingSeek = true
            player.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] success in
                Task { @MainActor [weak self] in
                    guard let self, generation == token, startingSeek else { return }
                    startingSeek = false
                    manualSeek = true
                    if success { position = start }
                    beginPlayback(generation: token)
                }
            }
            observations.preparationTimeoutTask?.cancel()
            observations.preparationTimeoutTask = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
                guard let self, generation == token, startingSeek else { return }
                startingSeek = false
                manualSeek = true
                player.currentItem?.cancelPendingSeeks()
                beginPlayback(generation: token)
            }
            return
        }
        beginPlayback(generation: token)
    }

    private func beginPlayback(generation token: UUID) {
        guard generation == token, preparingAudio, state != .failed else { return }
        preparingAudio = false
        observations.preparationTimeoutTask?.cancel()
        observations.preparationTimeoutTask = nil
        if wantsPlayback && !interrupted {
            configureOutput(requestSampleRate: true, activate: true)
            if case .proxied = activeStreamRoute {
                // Try available samples now; keep automatic waiting for later underruns.
                player?.playImmediately(atRate: 1)
            } else { player?.play() }
        }
    }

    private static func readAudioMetadata(_ asset: AVAsset) async -> PlaybackAudioDiagnostics {
        var info = PlaybackAudioDiagnostics()
        do {
            if let track = try await asset.loadTracks(withMediaType: .audio).first {
                if (asset as? AVURLAsset)?.url.scheme?.lowercased() != StreamingMediaChannel.scheme {
                    let bitRate = try? await track.load(.estimatedDataRate)
                    info.estimatedBitRate = bitRate.flatMap { $0.isFinite && $0 > 0 ? Double($0) : nil }
                    if info.estimatedBitRate != nil { info.bitRateSource = "系统音轨估算" }
                }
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
        if !Task.isCancelled, (asset as? AVURLAsset)?.url.scheme?.lowercased() == StreamingMediaChannel.scheme {
            // Estimate bitrate after publishing the format needed for hardware configuration.
            if let track = try? await asset.loadTracks(withMediaType: .audio).first,
               let bitRate = try? await track.load(.estimatedDataRate), bitRate.isFinite, bitRate > 0 {
                info.estimatedBitRate = Double(bitRate)
                info.bitRateSource = "系统音轨估算"
            }
            return info
        }
        // 只跳过流式通道代理 URL（文件增长中，头部启发式不可靠）；本地文件与远程直链是完整来源，走 inspect 富化。
        guard !Task.isCancelled, let url = (asset as? AVURLAsset)?.url,
              StreamingAudioMetadata.headerInspectionApplies(to: url),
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
        let activeOutput = hasActivatedSession || (usesOfficialPlayer && state == .playing)
        info.setOutput(sampleRate: activeOutput ? session.sampleRate : 0,
                       channels: activeOutput ? session.outputNumberOfChannels : 0,
                       name: activeOutput ? session.currentRoute.outputs.map(\.portName).joined(separator: "、") : "",
                       note: note)
        if info != audioDiagnostics { audioDiagnostics = info }
    }

    private func failPlayback(_ message: String, generation token: UUID) {
        guard generation == token, state != .failed else { return }
        wantsPlayback = false
        cancelPrepared()
        preparingAudio = false
        observations.metadataTask?.cancel()
        observations.metadataTask = nil
        observations.preparationTimeoutTask?.cancel()
        observations.preparationTimeoutTask = nil
        if usesOfficialPlayer { ApplicationMusicPlayer.shared.pause() }
        player?.pause()
        state = .failed
        emit()
        onFailure?(message)
    }

    private func applyTimeControl(_ status: AVPlayer.TimeControlStatus) {
        guard state != .failed else { return }
        if interrupted { state = .paused; emit(); return }
        switch status {
        case .playing:
            if case .proxied = activeStreamRoute {
                player?.currentItem?.preferredForwardBufferDuration = StreamingMediaChannel.streamingForwardBufferDuration
            }
            state = .playing
        case .waitingToPlayAtSpecifiedRate:
            if fadeTask != nil { cancelPrepared() }
            state = wantsPlayback ? .buffering : .paused
        case .paused:
            state = wantsPlayback && (preparingAudio || position < 0.05) ? .buffering : .paused
        @unknown default:
            break
        }
        emit()
    }

    private func advanceOrStop() {
        if let item = preparedItem, hasPrepared(id: item.id, url: item.url), wantsPlayback,
           canTransition?(item.id) == true {
            promotePrepared()
            return
        }
        if let index = currentIndex, index + 1 < queue.count {
            play(at: index + 1)
        } else {
            stop(preservingPreparation: true)
            onFinish?()
        }
    }

    private func emit() {
        syncBufferWatchdog()
        onEvent?(state, position)
    }

    // MARK: T5 缓冲看门狗（FR-203/AC-203/BR-201）

    /// 随状态快照对齐看门狗武装态：仅远端项 `.buffering` + 等待播放 + 非中断时武装；
    /// 其余状态（playing/paused/failed/stopped/本地文件）一律解除。
    private func syncBufferWatchdog() {
        var eligible = false
        if state == .buffering, wantsPlayback, !interrupted, let route = activeStreamRoute {
            if case .direct(let url) = route { eligible = !url.isFileURL }
            else { eligible = true }
        }
        guard eligible else { disarmBufferWatchdog(); return }
        guard !bufferWatchdog.armed else { return }
        bufferWatchdog = PlaybackBufferWatchdog()
        bufferWatchdog.arm(at: ProcessInfo.processInfo.systemUptime)
        let token = generation
        bufferWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: UInt64(PlaybackBufferWatchdog.pollInterval * 1_000_000_000)) }
                catch { return }
                guard let self, self.generation == token else { return }
                self.pollBufferWatchdog()
            }
        }
    }

    private func disarmBufferWatchdog() {
        bufferWatchdog.disarm()
        bufferWatchdogTask?.cancel()
        bufferWatchdogTask = nil
    }

    /// 网络接收与落盘分别采样，整片回退尚未落盘时也能识别持续下载。
    private func currentBufferProgressSample() -> PlaybackBufferWatchdog.Sample {
        var sample = PlaybackBufferWatchdog.Sample()
        if let frontier = player?.currentItem?.loadedTimeRanges.map({ $0.timeRangeValue.end.seconds })
            .filter({ $0.isFinite }).max(), frontier > 0 {
            sample.loadedSeconds = frontier
        }
        if case .proxied(let proxy) = activeStreamRoute,
           let file = StreamingMediaChannel.fileURL(for: proxy) {
            sample.diskBytes = GrowingFileByteSource(url: file).availableByteCount()
            sample.networkBytes = StreamingMediaChannel.receivedByteCount(for: file)
        } else if let events = player?.currentItem?.accessLog()?.events {
            sample.networkBytes = events.reduce(0) { $0 + max(0, $1.numberOfBytesTransferred) }
        }
        return sample
    }

    /// 零推进达 stallTimeout 即以既有失败路径上报（failPlayback → onFailure →
    /// MusicSession.handlePlaybackFailure 恢复预算机：清 urlCache 条目 → 重取/换源）。
    private func pollBufferWatchdog() {
        guard state == .buffering, wantsPlayback, !interrupted, bufferWatchdog.armed else { return }
        let now = ProcessInfo.processInfo.systemUptime
        bufferWatchdog.observe(currentBufferProgressSample(), at: now)
        guard bufferWatchdog.stalled(at: now) else { return }
        disarmBufferWatchdog()
        failPlayback("网络长时间无数据进展", generation: generation)
    }
}
#endif
