#if canImport(UIKit)
import SwiftUI
import AVFoundation
import AVKit
import MediaPlayer
import MusicKit
import Combine

/// Remote command handlers live in a system singleton; remove this session's registrations on release.
private final class MusicRemoteCommands {
    private var targets: [(MPRemoteCommand, Any)] = []

    func add(_ command: MPRemoteCommand,
             handler: @escaping @Sendable (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus) {
        targets.append((command, command.addTarget(handler: handler)))
    }

    deinit {
        for (command, target) in targets { command.removeTarget(target) }
    }
}

enum MusicPanel: Identifiable {
    case scripts, settings, downloads, add(CatalogItem), playlists, album(CatalogItem)
    case fileImport(URL), shareFile(URL), songInfo(CatalogItem)
    case player
    /// 播放页底部行的待播清单入口（T3）；面板本体见 MusicQueuePanel.swift（T4）。
    case queue
    var id: String {
        switch self {
        case .shareFile(let url): "share-file:\(url.lastPathComponent)"
        case .songInfo(let item): "song-info:\(item.id)"
        case .scripts: "scripts"
        case .fileImport(let url): "file-import:\(url.standardizedFileURL.absoluteString)"
        case .settings: "settings"
        case .downloads: "downloads"
        case .player: "player"
        case .add(let item): "add:\(item.id)"
        case .playlists: "playlists"
        case .album(let item): "album:\(item.id)"
        case .queue: "queue"
        }
    }
}

@MainActor
final class MusicSession: ObservableObject {
    let catalog = NativeCatalog()
    let scripts = MusicScriptStore()
    let library = MusicLibraryStore()
    let player = NativePlaybackEngine()
    let preferences: MusicPreferences
    /// 专辑下载编排（T11）：整张添加/续传/单首重试/整张移除与封面缓存。
    let albums: MusicAlbumStore
    /// 口令去重状态（FR-014/BR-002）：已提示集持久化 + 会话内已生成集免提示；
    /// 分享与剪贴板检测逻辑见 MusicShareClipboard.swift。
    var shareDedupe = TokenDedupe()
    @Published var panel: MusicPanel?
    @Published var error: String?
    @Published private(set) var playbackError: String?
    @Published private(set) var pending: CatalogItem?
    @Published private(set) var playing: CatalogItem?
    /// 音源协商档（协议 type，非内容测量）；音轨和输出参数由 player.audioDiagnostics 提供。
    @Published private(set) var playingQuality: String?
    @Published private(set) var requestedQuality: String?
    @Published private(set) var playingLocalURL: URL?
    private let transition = MusicNaturalTransition()
    private var preparationSubscriptions = Set<AnyCancellable>()
    @Published private(set) var queue: [CatalogItem] = [] {
        didSet { resumeRevision = nil }
    }
    @Published private(set) var stopAfterCurrentSong = false
    private var playTask: Task<Void, Never>?
    private var playbackRequested = false
    private var pendingOfficial = false
    var showingOfficialPlayback: Bool { pending == nil ? player.usesOfficialPlayer : pendingOfficial }
    private let loadOfficialSong: @MainActor (String) async throws -> Song
    private let urlCache = MusicURLCache()
    /// 播放会话级（条目,音源）失败负缓存（FR-005/BR-003）：内存态、不落盘；
    /// 一次播放链路（含换站与恢复路径）内已失败组合不再重复请求；显式新播放重置。
    private let sourceFailures = MusicSourceNegativeCache()
    private var cacheSourceIDs: [UUID] {
        preferences.autoSwitchSource ? scripts.enabledIDs : Array(scripts.enabledIDs.prefix(1))
    }
    private var recovery = MusicPlaybackRecovery()
    private var resumePosition: Double?
    private var resumeRevision: UUID?
    private var interruptedPlayback: (item: CatalogItem, queue: [CatalogItem], position: Double)?
    private var lastResumePosition = 0.0
    private let resumeDefaults: UserDefaults
    private let loadPlaybackResource: (@MainActor (CatalogItem, String) async throws -> MusicPlaybackResource)?
    @Published private(set) var sleepUntil: Date?
    private var sleepTask: Task<Void, Never>?
    private let artworkCache = NSCache<NSString, MusicDecodedArtwork>()
    private var artworkRequest: Task<Void, Never>?
    private var artworkRequestKey: String?
    private var artworkRequestID = UUID()
    private let remoteCommands = MusicRemoteCommands()
    /// 播放模式存储键：待播清单药丸（T4）与播放页「更多」菜单共用同一存储，天然联动。
    static let playModeKey = "music.playMode"
    /// 随机药丸开启时记忆的非随机回退模式键（T4）。
    static let shuffleMemoryKey = "music.playMode.preRandom"
    private var playMode: MusicPlayMode { MusicPlayMode(rawValue: UserDefaults.standard.string(forKey: Self.playModeKey) ?? "list") ?? .list }

    init(resumeDefaults: UserDefaults = .standard,
         preferencesDefaults: UserDefaults = .standard,
         loadOfficialSong: @escaping @MainActor (String) async throws -> Song = AppleMusicAccess.playableSong,
         loadPlaybackResource: (@MainActor (CatalogItem, String) async throws -> MusicPlaybackResource)? = nil) {
        self.resumeDefaults = resumeDefaults
        preferences = MusicPreferences(defaults: preferencesDefaults)
        self.loadOfficialSong = loadOfficialSong
        self.loadPlaybackResource = loadPlaybackResource
        // 账号能力已整块下线（FR-031）：每次启动一次性清理旧版本残留的
        // Keychain 账号凭据与会话存档；无残留时为无害空操作（幂等）。
        #if canImport(Darwin)
        LegacyAccountCleanup.perform(keychain: SecurityAccountKeychainCleaner())
        #endif
        albums = MusicAlbumStore(
            library: library,
            coversDirectory: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("LXMusicMedia", isDirectory: true)
                .appendingPathComponent("Covers", isDirectory: true),
            resolve: { [scripts] item, quality in
                // 下载意图（T6/FR-010）：am 走独立整文件准备（传统 M4A），与播放流互不等待。
                let resolved = try await scripts.musicURLInfo(for: item, quality: quality, allowRotation: false,
                                                              completeFile: true)
                return (resolved.url, resolved.type)
            },
            quality: { [preferences] in preferences.downloadQuality },
            // 下载持久化歌词的取词链（T7）：沿用内置站点优先、音源脚本兜底，
            // 此时不依赖播放状态；失败抛错由调用方静默跳过。
            fetchLyrics: { [scripts] item in
                do { return try await BuiltinLyrics().lyric(for: item) }
                catch { return try await scripts.lyric(for: item) }
            })
        artworkCache.countLimit = 8
        artworkCache.totalCostLimit = 32 * 1024 * 1024
        // 旧「下载→转码」路径的遗留临时目录就地清理（该路径已整体移除）。
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("LXPlayback"))
        player.canTransition = { [weak self] id in self?.canTransition(to: id) ?? false }
        player.onTransition = { [weak self] id in self?.didTransition(to: id) }
        player.onFinish = { [weak self] in
            guard let self, pending == nil, playbackRequested else { return }
            if stopAfterCurrentSong {
                stopAfterCurrentSong = false
                pausePlayback()
                SystemAccessibilityAnnouncer().announce("定时暂停：已播完当前歌曲")
                return
            }
            if let playing, let index = queue.firstIndex(where: { $0.id == playing.id }),
               let next = nextFinishedIndex(from: index) {
                play(queue[next], in: queue)
            } else {
                MusicPlaybackResume.clear(defaults: resumeDefaults)
                resumeRevision = nil
            }
        }
        let commands = MPRemoteCommandCenter.shared()
        remoteCommands.add(commands.playCommand) { @Sendable [weak self] _ in
            Task { @MainActor in
                guard let self, self.pending == nil else { return }
                if self.player.state == .paused { self.resumePlayback() }
                else if self.player.state == .stopped || self.player.state == .failed { self.togglePlayback() }
            }
            return .success
        }
        remoteCommands.add(commands.pauseCommand) { @Sendable [weak self] _ in
            Task { @MainActor in self?.pausePlayback() }; return .success
        }
        remoteCommands.add(commands.togglePlayPauseCommand) { @Sendable [weak self] _ in
            Task { @MainActor in self?.togglePlayback() }; return .success
        }
        remoteCommands.add(commands.nextTrackCommand) { @Sendable [weak self] _ in
            Task { @MainActor in self?.skip(1) }; return .success
        }
        remoteCommands.add(commands.previousTrackCommand) { @Sendable [weak self] _ in
            Task { @MainActor in self?.skip(-1) }; return .success
        }
        remoteCommands.add(commands.changePlaybackPositionCommand) { @Sendable [weak self] event in
            guard let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else { return .commandFailed }
            Task { @MainActor in self?.seek(position) }; return .success
        }
        player.onEvent = { [weak self] state, position in self?.updateSystemPlayer(state, position) }
        player.onFailure = { [weak self] message in self?.handlePlaybackFailure(message) }
        player.onSystemPause = { [weak self] in self?.pausePlayback() }
        player.onInterruptionBegan = { [weak self] in
            guard let self else { return }
            let item = pending ?? playing
            let items = activeQueue
            let position = pending == nil ? playbackPosition : (resumePosition ?? 0)
            let shouldResume = playbackRequested
            pausePlayback()
            if shouldResume, let item { interruptedPlayback = (item, items, position) }
        }
        player.onInterruptionEnded = { [weak self] shouldResume in
            guard let self else { return }
            let request = interruptedPlayback
            interruptedPlayback = nil
            guard shouldResume else { pausePlayback(); return }
            guard let request else {
                if playbackRequested, pending == nil { player.resume() }
                return
            }
            resumePosition = request.position
            play(request.item, in: request.queue, allowSourceSwitch: true)
        }
        // 停用/删除使用中源的播放联动（AC-007）：切到接续源继续播当前曲目，无接续源则停止。
        scripts.onActiveSourceRemoved = { [weak self] _, replacement in
            self?.handleActiveSourceRemoved(replacement)
        }
        preferences.$naturalTransition.combineLatest(preferences.$skipSilence, preferences.$crossfade, preferences.$crossfadeDuration)
            .sink { [weak self] _, skipSilence, crossfade, duration in
                guard let self else { return }
                cancelPreparation()
                player.configureTransitions(skipSilence: skipSilence, crossfadeDuration: crossfade ? duration : 0)
            }.store(in: &preparationSubscriptions)
        preferences.$playbackQuality.dropFirst().sink { [weak self] _ in self?.cancelPreparation() }.store(in: &preparationSubscriptions)
        preferences.$officialAppleMusic.dropFirst().sink { [weak self] _ in self?.cancelPreparation() }.store(in: &preparationSubscriptions)
        preferences.$autoSwitchSource.dropFirst().sink { [weak self] _ in self?.cancelPreparation() }.store(in: &preparationSubscriptions)
        library.objectWillChange.sink { [weak self] _ in self?.cancelPreparation() }.store(in: &preparationSubscriptions)
        scripts.objectWillChange.sink { [weak self] _ in self?.cancelPreparation() }.store(in: &preparationSubscriptions)
        restorePlaybackResume()
    }

    private func updateSystemPlayer(_ state: PlaybackState, _ position: Double, force: Bool = false) {
        prepareNextIfNeeded(state: state, position: position)
        guard let item = playing else { return }
        let center = MPNowPlayingInfoCenter.default(), commands = MPRemoteCommandCenter.shared()
        let rate = state == .playing ? 1.0 : 0.0
        // The system advances the clock itself; refresh metadata on a state change or seek, not every tick.
        let old = center.nowPlayingInfo
        let lastTime = old?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double ?? -60
        if force || old?[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String != item.id ||
            old?[MPNowPlayingInfoPropertyPlaybackRate] as? Double != rate ||
            old?[MPMediaItemPropertyPlaybackDuration] as? Double != player.duration || abs(lastTime - position) > 8 {
            center.nowPlayingInfo = [MPMediaItemPropertyTitle: item.title, MPMediaItemPropertyArtist: item.subtitle,
                                     MPMediaItemPropertyAlbumTitle: item.album, MPMediaItemPropertyPlaybackDuration: player.duration,
                                     MPNowPlayingInfoPropertyExternalContentIdentifier: item.id,
                                     MPNowPlayingInfoPropertyElapsedPlaybackTime: position, MPNowPlayingInfoPropertyPlaybackRate: rate]
            refreshNowPlayingArtwork(for: item)
            commands.nextTrackCommand.isEnabled = adjacent(1) != nil
            commands.previousTrackCommand.isEnabled = adjacent(-1) != nil
        }
        if state == .playing, abs(position - lastResumePosition) > 5 { saveResume(position: position) }
        commands.changePlaybackPositionCommand.isEnabled = pending == nil && player.duration > 0
    }

    // MARK: 锁屏封面

    /// 异步拉取封面并写入 nowPlayingInfo；拷贝现字典只补 MPMediaItemPropertyArtwork，
    /// 不整字典重建（不打乱节流判定）。失败静默：锁屏无封面不是错误。
    private func refreshNowPlayingArtwork(for item: CatalogItem) {
        let localURL = library.artworkLocation(for: item)
        let key = "\(item.id)|\(item.artwork?.absoluteString ?? "")|\(localURL?.path ?? "")"
        if artworkRequestKey != key {
            artworkRequest?.cancel()
            artworkRequest = nil
            artworkRequestKey = key
            artworkRequestID = UUID()
        }
        if let decoded = artworkCache.object(forKey: key as NSString) {
            guard MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil else { return }
            applyArtworkIfCurrent(decoded.image, item: item)
            return
        }
        guard artworkRequest == nil else { return }
        let requestID = UUID()
        artworkRequestID = requestID
        // Bound the transfer and downsample off the main actor before touching UI state.
        artworkRequest = Task.detached(priority: .utility) { [weak self] in
            let decoded = await Self.loadNowPlayingArtwork(item, localURL: localURL)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.artworkRequestID == requestID else { return }
                self.artworkRequest = nil
                guard let decoded else { return }
                self.artworkCache.setObject(decoded, forKey: key as NSString, cost: decoded.cost)
                guard let current = self.playing, current.id == item.id else { return }
                self.applyArtworkIfCurrent(decoded.image, item: current)
            }
        }
    }

    nonisolated private static func loadNowPlayingArtwork(_ item: CatalogItem, localURL: URL?) async -> MusicDecodedArtwork? {
        if let localURL, let decoded = MusicDecodedArtwork.decode(localURL, maxPixelSize: 1024) { return decoded }
        var attempted: URL?
        for fallback in [false, true] {
            guard !Task.isCancelled,
                  let url = await MusicArtworkResolver.shared.url(for: item, ignoringExisting: fallback),
                  url != attempted else { continue }
            attempted = url
            if let (data, http) = try? await MusicScriptHTTP.fetch(
                MusicScriptHTTP.defaultRequest(url, timeout: 20), session: .shared, limit: 16 * 1024 * 1024),
               http.statusCode == 200, let decoded = MusicDecodedArtwork.decode(data, maxPixelSize: 1024) {
                return decoded
            }
        }
        return nil
    }

    deinit {
        artworkRequest?.cancel()
        playTask?.cancel()
        sleepTask?.cancel()
    }

    private func applyArtworkIfCurrent(_ image: UIImage, item: CatalogItem) {
        let center = MPNowPlayingInfoCenter.default()
        guard var info = center.nowPlayingInfo,
              info[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String == item.id else { return }
        // artwork 回调由 MediaPlayer 在任意串行队列执行；闭包若从 @MainActor 上下文构造会
        // 继承隔离，iOS 27 动态隔离检查下后台回调直接 brk（crash 1C715011）。改经 nonisolated
        // 辅助函数构造——闭包无隔离推断。UIImage 不可变，只读线程安全。
        info[MPMediaItemPropertyArtwork] = Self.makeNowPlayingArtwork(image)
        center.nowPlayingInfo = info
    }

    nonisolated private static func makeNowPlayingArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    // MARK: 断点恢复

    private func restorePlaybackResume() {
        guard let archive = MusicPlaybackResume.load(defaults: resumeDefaults) else { return }
        queue = archive.items
        playing = archive.items[archive.index]
        resumePosition = archive.position
    }

    private func saveResume(position: Double) {
        guard pending == nil, let item = playing,
              let index = queue.firstIndex(where: { $0.id == item.id }) else { return }
        let position = player.pendingSeek ?? resumePosition ?? position
        if let resumeRevision {
            MusicPlaybackResume.saveProgress(revision: resumeRevision, index: index, position: position, defaults: resumeDefaults)
        } else {
            resumeRevision = MusicPlaybackResume.save(.init(items: queue, index: index, position: position, savedAt: Date()), defaults: resumeDefaults)
        }
        lastResumePosition = position
    }

    private var playbackPosition: Double { player.pendingSeek ?? resumePosition ?? player.position }

    /// 载入中的目标队列（landPlayback 将整体发布的队列）；@Published 让面板编辑即时刷新。
    @Published private var pendingQueue: [CatalogItem] = []
    /// 活跃队列坐标（T4 放开 private 供面板切播复用 skip 同款调用形）：
    /// 载入中取 pendingQueue，否则取已发布 queue。
    var activeQueue: [CatalogItem] { pending == nil ? queue : pendingQueue }

    func adjacent(_ offset: Int) -> CatalogItem? {
        guard let active = pending ?? playing, let index = activeQueue.firstIndex(where: { $0.id == active.id }),
              let next = playMode.nextIndex(from: index, count: activeQueue.count, direction: offset) else { return nil }
        return activeQueue[next]
    }

    func skip(_ offset: Int) { if let next = adjacent(offset) { play(next, in: activeQueue) } }

    // MARK: 待播清单面板（T4）

    /// 面板待播列表：活跃曲目之后的队列尾部（找不到活跃曲目时回退整个队列）。
    var upcomingQueue: [CatalogItem] {
        guard let active = pending ?? playing,
              let index = activeQueue.firstIndex(where: { $0.id == active.id }) else { return activeQueue }
        return Array(activeQueue[(index + 1)...])
    }

    /// 移除待播曲目：只动队列数据、不碰引擎 → 当前播放不中断；移除当前曲目被拒（无操作）。
    func removeQueueItem(at index: Int) {
        applyQueueMutation(MusicQueueMutation.removing(activeQueue, at: index, activeID: (pending ?? playing)?.id))
    }

    /// 重排待播曲目（SwiftUI onMove 语义）：活跃曲目可被跨过，播放按曲目身份连续。
    func reorderQueue(from offsets: IndexSet, to destination: Int) {
        applyQueueMutation(MusicQueueMutation.reordered(activeQueue, from: offsets, to: destination, activeID: (pending ?? playing)?.id))
    }

    /// 清空队列至仅剩当前曲目；无播放则清空全部。
    func clearQueue() {
        applyQueueMutation(MusicQueueMutation.cleared(activeQueue, activeID: (pending ?? playing)?.id))
    }

    /// 队列编辑落地：载入中改 pendingQueue（landPlayback 原样发布），否则直接发布 queue。
    /// 无效编辑（MusicQueueMutation 返回 nil）原样保留队列。
    private func applyQueueMutation(_ updated: [CatalogItem]?) {
        guard let updated else { return }
        interruptedPlayback = nil
        cancelPreparation()
        if pending != nil { pendingQueue = updated }
        else {
            queue = updated
            if updated.isEmpty { MusicPlaybackResume.clear(defaults: resumeDefaults) }
            else { saveResume(position: playbackPosition) }
        }
        updateSystemPlayer(player.state, player.position, force: true)
    }

    /// 待播清单「随机播放」药丸（T4）：开=记忆当前非随机模式后切随机；关=恢复记忆（缺省顺序）。
    func setShuffle(_ enabled: Bool) {
        if enabled {
            guard playMode != .random else { return }
            UserDefaults.standard.set(playMode.rawValue, forKey: Self.shuffleMemoryKey)
            setPlayMode(.random)
        } else {
            guard playMode == .random else { return }
            setPlayMode(MusicPlayMode.restoredNonRandom(from: UserDefaults.standard.string(forKey: Self.shuffleMemoryKey)))
        }
    }

    /// 待播清单「重复播放」药丸（T4）：顺序→列表循环→单曲循环→顺序；
    /// 随机/播完停止下点按进入列表循环（映射见 MusicPlayMode.repeatCycleNext）。
    func cycleRepeatMode() {
        setPlayMode(playMode.repeatCycleNext())
    }

    func setPlayMode(_ mode: MusicPlayMode) {
        cancelPreparation()
        UserDefaults.standard.set(mode.rawValue, forKey: Self.playModeKey)
        updateSystemPlayer(player.state, player.position, force: true)
    }

    // MARK: 播放（在线一律 AVPlayer 直接流播；本地文件播本地）

    func playInOrder(_ items: [CatalogItem]) {
        guard let first = items.first else { return }
        setPlayMode(.list)
        play(first, in: items)
    }

    func play(_ item: CatalogItem, in items: [CatalogItem]) {
        recovery = MusicPlaybackRecovery()
        sourceFailures.reset() // 新的一次 play：负缓存仅会话内（BR-003）
        interruptedPlayback = nil
        if playing?.id != item.id { resumePosition = nil; player.pendingSeek = nil }
        play(item, in: items, allowSourceSwitch: true)
    }

    private func play(_ item: CatalogItem, in items: [CatalogItem], allowSourceSwitch: Bool, startFrom: MusicScript? = nil) {
        let official = usesOfficialPlayback(for: item)
        let prepared = !official && resumePosition == nil && preferences.preparesNextTrack && startFrom == nil && items == queue
            ? transitionContext.flatMap { transition.take(context: $0, targetID: item.id) } : nil
        if prepared == nil { cancelPreparation() }
        playTask?.cancel()
        playbackRequested = true
        playbackError = nil
        playingQuality = nil
        requestedQuality = official ? nil : preferences.playbackQuality
        if player.state == .playing || player.state == .buffering { player.pause() }
        pendingQueue = items
        pendingOfficial = official
        pending = item
        playTask = Task {
            if official {
                do {
                    let song = try await loadOfficialSong(item.key)
                    try Task.checkCancellation()
                    AppleMusicPlayback.shared.cancelStreaming(except: nil)
                    landPlayback(item, localURL: nil, audioType: nil) { player.playOfficial(song) }
                } catch {
                    guard !Task.isCancelled else { return }
                    pending = nil
                    reportPlaybackError("无法播放「\(item.title)」：\(error.localizedDescription)")
                }
                return
            }
            if let prepared {
                let resource = await withTaskCancellationHandler { await prepared.value } onCancel: { prepared.cancel() }
                guard !Task.isCancelled, playbackRequested else { return }
                if let resource {
                    use(resource, for: item)
                    return
                }
                player.cancelPrepared()
            }
            await resolveAndPlay(item, allowSourceSwitch: allowSourceSwitch, startFrom: startFrom)
        }
    }

    private func resolveAndPlay(_ item: CatalogItem, allowSourceSwitch: Bool, startFrom: MusicScript? = nil) async {
        let quality = requestedQuality ?? preferences.playbackQuality
        do {
            let resource = try await resolveResource(item, quality: quality, startFrom: startFrom)
            try Task.checkCancellation()
            guard playbackRequested else { return }
            use(resource, for: item)
        } catch {
            guard !Task.isCancelled, playbackRequested else { return }
            guard !item.key.hasPrefix("local:"), item.fields["sharedPlaybackURL"] == nil,
                  allowSourceSwitch, preferences.autoSwitchSource else {
                pending = nil
                reportPlaybackError("无法播放「\(item.title)」：\(MusicPlaybackFailure.atSite(MusicFallbackNotice.attributed(error), site: item.site))")
                return
            }
            await switchSource(for: item, quality: quality, originalError: error)
        }
    }

    private func usesOfficialPlayback(for item: CatalogItem) -> Bool {
        preferences.usesOfficialPlayback(for: item) && library.localURL(for: item, quality: preferences.playbackQuality) == nil
    }

    private func resolveResource(_ item: CatalogItem, quality: String, startFrom: MusicScript? = nil) async throws -> MusicPlaybackResource {
        if let loadPlaybackResource { return try await loadPlaybackResource(item, quality) }
        if let local = library.localURL(for: item, quality: quality) {
            return MusicPlaybackResource(url: local, quality: library.downloadedQuality(for: item))
        }
        if item.key.hasPrefix("local:") { throw MusicLibraryError.invalidAudio }
        if let shared = MusicStreamShare.playbackURL(for: item) { return MusicPlaybackResource(url: shared) }
        if item.fields["sharedPlaybackURL"] != nil { throw MusicLibraryError.invalidURL }
        let sourceIDs = cacheSourceIDs
        // T5：urlCache 优先命中判定提取为 PlaybackCachedLinkGate（Linux 单测覆盖
        // 死链不复用）；看门狗判死链清缓存后本判定返回 nil，重解析落回脚本重取。
        if startFrom == nil, let cached = PlaybackCachedLinkGate.resource(from: urlCache, item: item,
                                                                          quality: quality, sourceIDs: sourceIDs) {
            return cached
        }
        let resolved = try await scripts.musicURLInfo(for: item, quality: quality,
            allowRotation: preferences.autoSwitchSource, startingFrom: startFrom, markAsUsed: false,
            negativeCache: sourceFailures)
        try Task.checkCancellation()
        urlCache.store(url: resolved.url, item: item, quality: quality, type: resolved.type,
                       sourceID: resolved.source.id, sourceIDs: sourceIDs)
        return MusicPlaybackResource(url: resolved.url, quality: resolved.type, sourceID: resolved.source.id)
    }

    private func use(_ resource: MusicPlaybackResource, for item: CatalogItem) {
        if let id = resource.sourceID { scripts.markUsed(id) }
        landPlayback(item, url: resource.url, audioType: resource.quality)
    }

    private var transitionContext: MusicTransitionContext? {
        guard let playing else { return nil }
        return MusicTransitionContext(currentID: playing.id, queueIDs: queue.map(\.id), quality: preferences.playbackQuality,
                                      sourceIDs: cacheSourceIDs, mode: playMode)
    }

    private func nextFinishedIndex(from index: Int) -> Int? {
        if preferences.preparesNextTrack, let context = transitionContext, transition.context == context,
           let target = transition.target, let next = queue.firstIndex(where: { $0.id == target.id }) { return next }
        return playMode.nextIndex(from: index, count: queue.count, finished: true)
    }

    private func cancelPreparation() {
        transition.cancel()
        player.cancelPrepared()
    }

    private func canTransition(to id: String) -> Bool {
        guard preferences.preparesNextTrack, !stopAfterCurrentSong, pending == nil, playbackRequested,
              transition.target?.id == id, transition.resource != nil,
              let context = transition.context else { return false }
        // Queue mutations cancel preparation; avoid rebuilding every queue ID on each fade tick.
        return context.currentID == playing?.id && context.quality == preferences.playbackQuality &&
            context.sourceIDs == cacheSourceIDs && context.mode == playMode
    }

    private func didTransition(to id: String) {
        guard canTransition(to: id), let item = transition.target, let resource = transition.resource else { return }
        transition.cancel()
        recovery = MusicPlaybackRecovery()
        sourceFailures.reset() // 自动切歌落地即新的一次播放
        // 与 landPlayback 相同的跳歌联动：上一曲已播完，取消其余仍在流式中的歌曲。
        AppleMusicPlayback.shared.cancelStreaming(except: item.site == .am ? item.key : nil)
        playing = item
        playingQuality = resource.quality
        requestedQuality = preferences.playbackQuality
        playingLocalURL = resource.url.isFileURL ? resource.url : nil
        resumePosition = nil
        if let sourceID = resource.sourceID { scripts.markUsed(sourceID) }
        saveResume(position: player.position)
        updateSystemPlayer(player.state, player.position, force: true)
    }

    private func prepareNextIfNeeded(state: PlaybackState, position: Double) {
        guard !player.usesOfficialPlayer, preferences.preparesNextTrack, !stopAfterCurrentSong,
              state == .playing, pending == nil, playbackRequested,
              MusicTransitionContext.shouldPrepare(position: position, duration: player.duration),
              transition.context == nil, let context = transitionContext,
              let index = queue.firstIndex(where: { $0.id == context.currentID }),
              let next = playMode.nextIndex(from: index, count: queue.count, finished: true) else { return }
        let target = queue[next]
        guard !usesOfficialPlayback(for: target) else { return }
        transition.prepare(context: context, target: target, resolve: { [weak self] in
            guard let self else { throw CancellationError() }
            return try await resolveResource(target, quality: context.quality)
        }, ready: { [weak self] resource in
            guard let self, preferences.preparesNextTrack, transitionContext == context else { return }
            player.prepareNext(.init(id: target.id, title: target.title, url: resource.url))
        })
    }

    private func landPlayback(_ item: CatalogItem, url: URL, audioType: String?) {
        // 跳歌/切歌（BR-005）：落地即取消其它仍在流式中的 am 歌曲（清理产物、不登记缓存）；
        // 当前歌曲自身的预取流保留。静音扫描/文件头元数据对通道代理 URL 由分析器与引擎跳过。
        AppleMusicPlayback.shared.cancelStreaming(except: item.site == .am ? item.key : nil)
        landPlayback(item, localURL: url.isFileURL ? url : nil, audioType: audioType) {
            player.playQueue([.init(id: item.id, title: item.title, url: url)])
        }
    }

    private func landPlayback(_ item: CatalogItem, localURL: URL?, audioType: String?, start: () -> Void) {
        let position = resumePosition ?? 0
        if queue != pendingQueue { queue = pendingQueue }
        pending = nil
        playing = item
        playingQuality = audioType
        playingLocalURL = localURL
        // 恢复场景（引擎队列被重新填充）：首次拿到时长前由引擎消费 pendingSeek。
        player.pendingSeek = resumePosition
        resumePosition = nil
        start()
        saveResume(position: position)
    }

    /// 播放中途致命失败（签名 URL 失效/网络中断/流 item 失败——引擎 onFailure 接入）：
    /// 走既有恢复预算机（重取 1 次→跨站换源 1 次）；恢复落点从头播放（BR-006），
    /// 恢复穷尽保留断点并明确报错（不静默吞错）。
    private func handlePlaybackFailure(_ message: String) {
        guard pending == nil, playbackRequested, let item = playing else { return }
        let breakpoint = playbackPosition
        saveResume(position: breakpoint)
        if player.usesOfficialPlayer {
            resumePosition = breakpoint
            reportPlaybackError("无法播放「\(item.title)」：\(message)")
            return
        }
        let action = recovery.next(isLocal: playingLocalURL != nil || item.key.hasPrefix("local:"),
                                   isShared: item.fields["sharedPlaybackURL"] != nil,
                                   allowSwitch: preferences.autoSwitchSource)
        resumePosition = MusicPlaybackRecovery.landingResume(breakpoint: breakpoint, action: action)
        urlCache.clear(item: item)
        if item.site == .am { AppleMusicPlayback.shared.invalidate(songID: item.key) }
        cancelPreparation()
        guard let action else {
            let detail = item.fields["sharedPlaybackURL"] == nil
                ? MusicPlaybackFailure.explain(message) : "分享链接可能已过期，请重新获取分享链接。"
            reportPlaybackError("无法播放「\(item.title)」：\(MusicPlaybackFailure.atSite(detail, site: item.site))")
            return
        }
        if action == .reload { play(item, in: queue, allowSourceSwitch: true) }
        else {
            playTask?.cancel()
            pendingQueue = queue
            pending = item
            playTask = Task {
                await switchSource(for: item, quality: requestedQuality ?? preferences.playbackQuality,
                                   originalError: MusicScriptError(message))
            }
        }
    }

    /// 停用/删除使用中源的播放联动（AC-007）：正在播放（含载入中）时，有接续源则清当前曲缓存直链
    /// （旧源直链不再复用）、从接续源起重解析继续播当前曲目（成功换源静默，T2/BR-002）；
    /// 无接续源（唯一启用源被停用/删除）则停止播放并播报。暂停/空闲态不联动，下次播放自然走新池序；
    /// 本地文件播放不依赖脚本源，不联动。
    private func handleActiveSourceRemoved(_ replacement: MusicScript?) {
        guard !showingOfficialPlayback, let item = pending ?? playing,
              pending != nil || player.state == .playing || player.state == .buffering,
              library.localURL(for: item, quality: requestedQuality ?? preferences.playbackQuality) == nil, item.fields["sharedPlaybackURL"] == nil else { return }
        urlCache.clear(item: item)
        if pending == nil {
            resumePosition = playbackPosition
            saveResume(position: playbackPosition)
        }
        guard let replacement else {
            interruptedPlayback = nil
            cancelPreparation()
            playbackRequested = false
            playTask?.cancel()
            pending = nil
            AppleMusicPlayback.shared.cancelStreaming(except: nil)
            player.stop()
            SystemAccessibilityAnnouncer().announce("没有其他启用音源，已停止播放")
            return
        }
        play(item, in: activeQueue, allowSourceSwitch: true, startFrom: replacement)
    }

    /// 自动换源：启用池内轮换穷尽后，按站点顺序在其余内置站点搜索同名歌曲重试
    /// （查询词剥版本括注＋艺人串归一化，见 MusicSourceMatcher.searchQuery）；
    /// 每站至多一次匹配＋一次池内解析，已失败（条目,音源）组合经会话负缓存整段跳过（T3/AC-007）；
    /// 成功换站静默（T2/BR-002）；用户取消立即退出不换源；全部失败时报原错误并注明已尝试换源。
    /// 换站算法核心提取为 MusicCrossSiteSwitcher（Linux 可编译可测，am-crosssite-play T4）；
    /// 此处仅保留落地接线（urlCache/队列条目替换/landPlayback/终态播报，行为与原实现等价）。
    private func switchSource(for item: CatalogItem, quality: String, originalError: Error) async {
        var switcher = MusicCrossSiteSwitcher(recovery: recovery)
        let outcome = await switcher.run(
            for: item, quality: quality, originalError: originalError, sites: MusicSite.allCases,
            search: { query, site in try await self.catalog.search(query, site: site, kind: .song) },
            resolve: { matched, quality in
                let resolved = try await self.scripts.musicURLInfo(for: matched, quality: quality,
                    allowRotation: self.preferences.autoSwitchSource, negativeCache: self.sourceFailures)
                return (url: resolved.url, type: resolved.type, source: resolved.source, downgrade: resolved.downgrade)
            },
            autoSwitchSource: { self.preferences.autoSwitchSource },
            playbackRequested: { self.playbackRequested },
            pendingQueue: { self.pendingQueue })
        recovery = switcher.recovery
        switch outcome {
        case .aborted:
            return
        case .exhausted(let message):
            pending = nil
            reportPlaybackError(message)
        case .landed(let matched, let resolved, let slot):
            urlCache.store(url: resolved.url, item: matched, quality: quality, type: resolved.type,
                           sourceID: resolved.source.id, sourceIDs: cacheSourceIDs)
            if let slot { pendingQueue[slot] = matched }
            landPlayback(matched, url: resolved.url, audioType: resolved.type)
        }
    }

    private func reportPlaybackError(_ message: String) {
        playbackRequested = false
        playbackError = message
        error = message
        SystemAccessibilityAnnouncer().announce(message)
    }

    func togglePlayback() {
        if pending != nil { pausePlayback(); return }
        switch player.state {
        case .playing, .buffering: pausePlayback()
        case .stopped, .failed: if let playing { play(playing, in: queue) }
        case .paused: resumePlayback()
        }
    }

    func pausePlayback() {
        interruptedPlayback = nil
        cancelPreparation()
        playbackRequested = false
        playTask?.cancel()
        let settled = pending == nil
        pending = nil
        let position = playbackPosition
        player.pause()
        if settled { saveResume(position: position) }
    }

    private func resumePlayback() {
        interruptedPlayback = nil
        let sourceChanged = playing.map { usesOfficialPlayback(for: $0) != player.usesOfficialPlayer } ?? false
        if player.needsReload || resumePosition != nil || sourceChanged {
            resumePosition = playbackPosition
            if let playing { play(playing, in: queue) }
            return
        }
        playbackRequested = true
        player.resume()
    }

    func seek(_ seconds: Double) {
        guard pending == nil, seconds.isFinite, player.duration > 0 else { return }
        cancelPreparation()
        player.seek(seconds)
        resumePosition = nil
        saveResume(position: player.position)
        updateSystemPlayer(player.state, player.position, force: true)
    }

    // MARK: 定时暂停

    func setSleepTimer(minutes: Int?) {
        stopAfterCurrentSong = false
        sleepTask?.cancel()
        sleepUntil = minutes.map { Date().addingTimeInterval(Double($0) * 60) }
        guard let minutes, minutes > 0 else { return }
        sleepTask = Task {
            do { try await Task.sleep(nanoseconds: UInt64(minutes) * 60_000_000_000) }
            catch { return }
            pausePlayback()
            sleepUntil = nil
            SystemAccessibilityAnnouncer().announce("定时暂停已结束播放")
        }
    }

    /// 定时暂停「播完当前歌曲」：不再计时，当前曲结束时在 onFinish 里暂停。
    func setStopAfterCurrentSong() {
        cancelPreparation()
        stopAfterCurrentSong = true
        sleepTask?.cancel()
        sleepUntil = nil
    }

    // MARK: 链接缓存

    func clearMusicURL(for item: CatalogItem) {
        cancelPreparation()
        urlCache.clear(item: item)
        if item.site == .am { AppleMusicPlayback.shared.invalidate(songID: item.key) }
        SystemAccessibilityAnnouncer().announce("已清除播放链接缓存")
    }

    func downloadTitle(for item: CatalogItem, fileAvailable: Bool? = nil) -> String? {
        if preferences.usesOfficialPlayback(for: item) { return "前往 Apple Music 下载" }
        return library.downloadTitle(for: item, quality: preferences.downloadQuality, fileAvailable: fileAvailable)
    }

    func openAppleMusicForDownload(_ item: CatalogItem) {
        Task {
            do {
                let page: URL
                if let saved = AppleMusicCatalog.musicPageURL(item.fields["appleMusicPage"]) { page = saved }
                else {
                    let detail = try await catalog.detail(item)
                    guard let url = AppleMusicCatalog.musicPageURL(detail.fields["appleMusicPage"]) else {
                        throw AppleMusicCatalogError.songUnavailable
                    }
                    page = url
                }
                if await UIApplication.shared.open(page) { return }
                error = "无法打开 Apple Music。"
            } catch { self.error = error.localizedDescription }
        }
    }

    func download(_ item: CatalogItem) {
        if preferences.usesOfficialPlayback(for: item) { openAppleMusicForDownload(item); return }
        guard library.downloadTitle(for: item, quality: preferences.downloadQuality) != nil else {
            error = "「\(item.title)」已在资料库中。"
            return
        }
        albums.downloads.enqueue(item, quality: preferences.downloadQuality)
        SystemAccessibilityAnnouncer().announce("已加入下载队列：\(item.title)")
    }

    /// 播放页取词（T5 四级优先链，决策纯函数见 LyricSource.resolve）：
    /// 持久化 .lrc（下载过的歌离线命中）→ 本地文件内嵌 → 音源脚本 → 在线内置站点。
    /// 前两级就地取值（持久化为小文本同步读，内嵌沿用 AVURLAsset 元数据读取；
    /// 空串=未命中）；网络两级为 Sendable 惰性闭包（命中即不发起请求）。音源段的多源
    /// 尝试跟随「自动换源」（FR-017/BR-005），开关值在主线程读定后捕获进闭包。
    func lyrics(_ item: CatalogItem) async throws -> String {
        let persisted = library.lyricLocation(for: item)
            .map { (try? String(contentsOf: $0, encoding: .utf8)) ?? "" } ?? ""
        var embedded = ""
        if let url = library.localURL(for: item) {
            embedded = (try? await AVURLAsset(url: url).load(.lyrics)) ?? ""
        }
        let allowRotation = preferences.autoSwitchSource
        return try await LyricSource.resolve(
            localOnly: item.key.hasPrefix("local:"),
            persisted: persisted,
            embedded: embedded,
            builtin: { try await BuiltinLyrics().lyric(for: item) },
            script: { [scripts] in try await scripts.lyric(for: item, allowRotation: allowRotation) })
    }

    private var lyricCache = LyricLineCache()

    /// 歌词手动校准（T22，全局记忆不分歌）：音源歌词数据本身偏移（无 offset 标签
    /// 可解析）时由用户 ±0.5s 步进校正（±10s 封顶，见 LyricSource.clampedLyricOffset）。
    /// 正 = 歌词提前（有效行时间 = 原时间 − 偏移，与 LRC offset 标签/T17 同向）；
    /// 默认 0 = 与无校准完全一致。
    @Published var lyricOffsetSeconds: Double = UserDefaults.standard.double(forKey: "music.lyricOffsetSeconds") {
        didSet { UserDefaults.standard.set(lyricOffsetSeconds, forKey: "music.lyricOffsetSeconds") }
    }

    /// 缓存未校准的有效行。请求失败或取消后，再次打开可以重试。
    func lyricLines(for item: CatalogItem) async -> [BuiltinLyrics.LyricLine]? {
        guard let document = await lyricDocument(for: item) else { return nil }
        return LyricSource.applying(offset: lyricOffsetSeconds, to: document.lines)
    }

    func lyricDocument(for item: CatalogItem) async -> LyricLineCache.Entry? {
        if let cached = lyricCache[item.id] { return cached }
        guard let text = try? await lyrics(item), !Task.isCancelled else { return nil }
        let document = LyricLineCache.Entry(text)
        guard !document.lines.isEmpty else { return nil }
        lyricCache[item.id] = document
        return document
    }

    private var karaokeCache = KaraokeLyricsCache()

    /// 播放页逐字歌词（T9/FR-033 双通道决策，优先级纯逻辑见 KaraokeSource.resolve）：
    /// 脚本 lyric 回包的 lxlyric 字段优先（官方预留通道，任意站点可用），原生直连兜底
    /// （网易 yrc / QQ qrc / 酷狗 kwlrc，解密链见 KaraokeDecryptor）。
    /// 双通道皆未命中返回 nil（覆盖层回退既有逐行高亮）。命中/未命中/失败都按 item.id
    /// 缓存（KaraokeLyricsCache），打开覆盖层不反复探测；关页取消不落缓存，重开再试。
    func karaokeLyrics(for item: CatalogItem) async -> KaraokeLyrics? {
        if karaokeCache[item.id] == nil {
            do {
                let lyrics = try await KaraokeSource.resolve(script: scriptWordLyric(item), native: nativeWordLyric(item))
                guard !Task.isCancelled else { return nil }
                karaokeCache[item.id] = .success(lyrics)
            } catch {
                guard !Task.isCancelled else { return nil }
                karaokeCache[item.id] = .failure(error)
            }
        }
        guard case .success(let lyrics)? = karaokeCache[item.id] else { return nil }
        return lyrics
    }

    /// 脚本通道：lyric 回包 data.lxlyric（官方预留字级 JSON）→ 统一字级时间轴；
    /// 老音源不回传该字段或形态非法 = 通道未命中（抛错 → 原生兜底）。
    private func scriptWordLyric(_ item: CatalogItem) -> KaraokeSource.Fetch {
        { [scripts] in
            let payload = try await scripts.lyricPayload(for: item)
            guard let json = payload.lxlyric?.trimmingCharacters(in: .whitespacesAndNewlines), !json.isEmpty,
                  let lyrics = KaraokeLyrics.parse(lxlyricJSON: json) else { throw BuiltinLyricsError.noLyrics }
            return lyrics
        }
    }

    /// 原生直连通道：按站点取字级原文并解析（网易 yrc / QQ qrc / 酷狗 kwlrc）；其余
    /// 站点或解析失败 = 未命中 → 上层回退逐行。
    private func nativeWordLyric(_ item: CatalogItem) -> KaraokeSource.Fetch {
        {
            let text = try await BuiltinLyrics().wordLyric(for: item)
            let lyrics: KaraokeLyrics? = switch item.site {
            case .kg: KaraokeLyrics.parse(kwlrc: text)
            case .tx: KaraokeLyrics.parse(qrc: text)
            case .wy: KaraokeLyrics.parse(yrc: text)
            case .kw, .mg, .am: nil
            }
            guard let lyrics else { throw NativeCatalogError.malformed }
            return lyrics
        }
    }
}

struct MusicAppView: View {
    @StateObject private var session = MusicSession()
    @StateObject private var shareClipboard = MusicShareClipboardCenter()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("music.appearance") private var appearance = "system"

    var body: some View {
        tabs
        .tint(Color(uiColor: .systemPink))
        .preferredColorScheme(appearance == "dark" ? .dark : appearance == "light" ? .light : nil)
        .transaction { if reduceMotion { $0.animation = nil; $0.disablesAnimations = true } }
        .environmentObject(session)
        .environmentObject(session.preferences)
        .accessibilityAction(.magicTap) { session.togglePlayback() }
        .sheet(item: $session.panel) { panel in
            NavigationView {
                Group {
                    switch panel {
                    case .shareFile(let url): MusicAudioFileShare(url: url)
                    case .songInfo(let item): MusicSongInformationScreen(item: item)
                    case .scripts: MusicScriptManagerView(store: session.scripts)
                    case .fileImport(let url): MusicFileImportScreen(url: url).id(url)
                    case .settings: MusicPreferencesView(preferences: session.preferences)
                    case .downloads: MusicDownloadManagementView(downloads: session.albums.downloads)
                    case .player: PlayerScreen(session: session, player: session.player)
                    case .add(let item): AddSongToPlaylistScreen(store: session.library, item: item)
                    case .playlists: MusicPlaylistManagementView(store: session.library)
                    case .album(let item): CatalogDetailScreen(item: item)
                    case .queue: MusicQueuePanel(session: session)
                    }
                }.toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("关闭") { session.panel = nil } }
                }
            }.navigationViewStyle(.stack).environmentObject(session).environmentObject(session.preferences)
        }
        .alert("播放失败", isPresented: Binding(get: { session.error != nil }, set: { if !$0 { session.error = nil } })) {
            if session.scripts.enabledScripts.isEmpty && session.panel == nil {
                Button("音源管理") { session.error = nil; session.panel = .scripts }
            }
            Button("好", role: .cancel) { session.error = nil }
        } message: { Text(session.error ?? "") }
        // BR-008（T1）：脚本 updateAlert 呈现——门控在 store 入队处收口；队首弹出后呈现下一个。
        .alert(item: Binding(
            get: { session.scripts.pendingUpdateAlerts.first },
            set: { if $0 == nil { session.scripts.dismissUpdateAlert() } }
        ), content: sourceUpdateAlert)
        .musicShareClipboardMonitor(center: shareClipboard, session: session)
        .onOpenURL { url in
            if url.isFileURL { session.panel = .fileImport(url) }
            else { shareClipboard.handleOpenURL(url, session: session) }
        }
    }

    /// 音源更新弹窗：log 正文 + 「打开更新页」（updateUrl 已在会话侧按 webURL 同类校验
    /// http/https、拒绝 userinfo，此处仅打开校验通过的地址）。
    private func sourceUpdateAlert(_ alert: MusicScriptUpdateAlert) -> Alert {
        let title = Text("音源更新" + (alert.scriptName.isEmpty ? "" : "：\(alert.scriptName)"))
        if let updateURL = alert.updateURL {
            return Alert(title: title, message: Text(alert.log),
                         primaryButton: .default(Text("打开更新页")) { UIApplication.shared.open(updateURL) },
                         secondaryButton: .cancel(Text("关闭")))
        }
        return Alert(title: title, message: Text(alert.log), dismissButton: .cancel(Text("关闭")))
    }

    @ViewBuilder private var tabs: some View {
        if #available(iOS 26.0, *) {
            TabView {
                Tab("主页", systemImage: "house") { tab { MusicHomeScreen() } }
                Tab("资料库", systemImage: "square.stack") {
                    tab { MusicLibraryScreen(store: session.library, play: session.play(_:in:)) }
                }
                Tab("搜索", systemImage: "magnifyingglass", role: .search) { tab { MusicSearchScreen() } }
            }
        } else {
            TabView {
                tab { MusicHomeScreen() }.tabItem { Label("主页", systemImage: "house") }
                tab { MusicLibraryScreen(store: session.library, play: session.play(_:in:)) }
                    .tabItem { Label("资料库", systemImage: "square.stack") }
                tab { MusicSearchScreen() }.tabItem { Label("搜索", systemImage: "magnifyingglass") }
            }
        }
    }

    @ViewBuilder private func tab<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if #available(iOS 16.0, *) {
            NavigationStack { content() }
        } else {
            NavigationView { content() }.navigationViewStyle(.stack)
        }
    }
}

struct MusicArtwork: View {
    let item: CatalogItem
    /// 本地缓存封面（T7 下载持久化）：离线优先读它，缺失退化在线 URL，再缺占位。
    var cachedFile: URL? = nil
    let size: CGFloat?
    @AppStorage("music.showArtwork") private var showArtwork = true
    var body: some View {
        Color(uiColor: .secondarySystemFill).aspectRatio(1, contentMode: .fit).overlay {
            ZStack {
                Image(systemName: item.kind == .artist ? "person.fill" : "music.note").foregroundStyle(.secondary)
                if showArtwork {
                    if let cachedFile {
                        MusicCachedArtwork(localURL: cachedFile, fallbackURL: item.artwork, fallbackItem: item,
                                           maxPixelSize: size.map { max(160, Int($0 * 3)) } ?? 1024)
                    } else {
                        MusicRemoteArtwork(artwork: item.artwork, item: item)
                    }
                }
            }
        }.frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: 6)).accessibilityHidden(true)
    }
}

/// 迷你播放器本体：由 MiniPlayerInset.swift 的逐屏 inset 修饰符挂载。
struct MusicMiniPlayer: View {
    @ObservedObject var session: MusicSession
    let player: NativePlaybackEngine
    @State private var playbackState: PlaybackState = .stopped
    @Environment(\.sizeCategory) private var size
    @AccessibilityFocusState private var titleFocused: Bool
    @State private var returnToTitle = false
    private var item: CatalogItem? { session.pending ?? session.playing }

    var body: some View {
        AdaptiveActionStack(spacing: 4) {
            if let item {
                Button { returnToTitle = true; session.panel = .player } label: {
                    HStack(spacing: 8) {
                        if !size.isAccessibilityCategory {
                            MusicArtwork(item: item, cachedFile: session.library.artworkLocation(for: item), size: 36)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).font(.headline).lineLimit(1)
                            if !item.subtitle.isEmpty && !size.isAccessibilityCategory {
                                Text(item.subtitle).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel([item.title, item.subtitle].filter { !$0.isEmpty }.joined(separator: "，"))
                    .accessibilityValue(session.pending == nil ? playbackState.accessibilityState : "正在载入")
                    .accessibilityHint("打开播放页")
                    .accessibilityFocused($titleFocused)
                    .accessibilitySortPriority(3)
            }
            HStack(spacing: 0) {
                TransportButton(session: session, player: player)
                    .accessibilitySortPriority(2)
                skipButton(1, session: session)
                    .accessibilitySortPriority(1)
            }
        }.padding(.horizontal, 10).padding(.vertical, 3)
            .modifier(MusicMiniPlayerSurface())
            .accessibilityElement(children: .contain)
            .accessibilityLabel("迷你播放器")
            .onReceive(player.$state.removeDuplicates()) { playbackState = $0 }
            .accessibilityAction(.magicTap) { session.togglePlayback() }
            .onChange(of: session.panel?.id) { panel in
                if panel == nil && returnToTitle, item != nil {
                    returnToTitle = false; titleFocused = true
                }
            }
    }
}

/// The system button owns route discovery, selection and the accessible route state.
private struct AirPlayPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView { AVRoutePickerView() }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

private struct TransportButton: View {
    @ObservedObject var session: MusicSession
    let player: NativePlaybackEngine
    @State private var playbackState: PlaybackState = .stopped
    /// 播放页放大档（T3 Apple Music 版式：播放/暂停居中且明显更大）；
    /// 迷你播放条走默认尺寸，零改动。
    var prominent = false
    var body: some View {
        let busy = session.pending != nil
        let active = playbackState == .playing || playbackState == .buffering
        Button { session.togglePlayback() } label: {
            Image(systemName: busy ? "xmark" : (active ? "pause.fill" : "play.fill"))
                .font(prominent ? .system(size: 44) : .title2)
                .frame(minWidth: 48, minHeight: 48)
        }.disabled(session.pending == nil && session.playing == nil)
            .accessibilityLabel(busy ? "取消载入" : (active ? "暂停" : "播放"))
            .onReceive(player.$state.removeDuplicates()) { playbackState = $0 }
    }
}

@MainActor private func skipButton(_ direction: Int, session: MusicSession) -> some View {
    Button { session.skip(direction) } label: {
        Image(systemName: direction > 0 ? "forward.end.fill" : "backward.end.fill").frame(minWidth: 44, minHeight: 44)
    }.disabled(session.adjacent(direction) == nil).accessibilityLabel(direction > 0 ? "下一首" : "上一首")
}

/// 歌词状态由稳定的播放页持有，仅内容区与开关观察它。
@MainActor private final class LyricsVisibilityBridge: ObservableObject {
    @Published var isVisible = true
}

/// 内容与控制是并列滚动容器；尺寸变化不切换两套视图树。
struct PlayerScreen: View {
    @ObservedObject var session: MusicSession
    let player: NativePlaybackEngine
    @AppStorage("music.playMode") private var playMode = "list"
    @State private var lyricsBridge = LyricsVisibilityBridge()
    @State private var sharingFile: URL?
    @AccessibilityFocusState private var optionsFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            if let item = currentItem {
                VStack(spacing: 0) {
                    PlayerContentArea(session: session, player: player, item: item, lyricsBridge: lyricsBridge)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilitySortPriority(1)
                    Divider().accessibilityHidden(true)
                    PlayerControlsRegion(session: session, player: player, item: item, lyrics: lyricsBridge,
                                         maximumHeight: geometry.size.height * 0.55)
                        .accessibilitySortPriority(0)
                }
                .accessibilityElement(children: .contain)
            }
        }
        .navigationTitle("正在播放")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) { moreMenu }
        }
        .sheet(isPresented: Binding(get: { sharingFile != nil }, set: { if !$0 { sharingFile = nil } }),
               onDismiss: { optionsFocused = true }) {
            if let sharingFile { MusicAudioFileShare(url: sharingFile) }
        }
        .accessibilityAction(.magicTap) { session.togglePlayback() }
    }

    // MARK: 更多（右上角 Menu；选项一律 Button 直调，内嵌 Picker 不触发）

    private var currentItem: CatalogItem? { session.pending ?? session.playing }

    private var moreMenu: some View {
        Menu {
            Section {
                Button {
                    if let currentItem {
                        if currentItem.key.hasPrefix("local:"), let url = session.library.localURL(for: currentItem) {
                            sharingFile = url
                        } else { session.shareSong(currentItem) }
                    }
                } label: { Label("分享歌曲", systemImage: "square.and.arrow.up") }
                if let currentItem,
                   let title = session.downloadTitle(for: currentItem) {
                    Button { session.download(currentItem) } label: { Label(title, systemImage: "arrow.down.circle") }
                }
            }
            Section("播放模式") {
                // Button 直调而非内嵌 Picker：「Menu+Section+Picker」组合真机选档
                // 不触发绑定 set；经会话取消旧预备曲目，
                // 勾选标记当前模式（@AppStorage 变更重建本视图 → 勾选态准确）。
                ForEach(MusicPlayMode.allCases, id: \.rawValue) { mode in
                    Button {
                        session.setPlayMode(mode)
                    } label: {
                        if playMode == mode.rawValue {
                            Label(mode.title, systemImage: "checkmark")
                        } else {
                            Text(mode.title)
                        }
                    }
                }
            }
            Section("定时暂停") {
                Button("播完当前歌曲后暂停") { session.setStopAfterCurrentSong() }
                ForEach([15, 30, 60, 90], id: \.self) { minutes in
                    Button("\(minutes) 分钟后暂停") { session.setSleepTimer(minutes: minutes) }
                }
                if session.sleepUntil != nil || session.stopAfterCurrentSong {
                    Button("取消定时暂停") { session.setSleepTimer(minutes: nil) }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title2)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }.accessibilityLabel("播放选项")
            .accessibilityFocused($optionsFocused)
    }

}

private struct PlayerContentArea: View {
    @ObservedObject var session: MusicSession
    let player: NativePlaybackEngine
    let item: CatalogItem
    @ObservedObject var lyricsBridge: LyricsVisibilityBridge
    @Environment(\.sizeCategory) private var size

    var body: some View {
        Group {
            if lyricsBridge.isVisible {
                LyricsArea(session: session, player: player, item: item, onClose: { lyricsBridge.isVisible = false })
            } else {
                ScrollView { metadata }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("曲目信息")
            }
        }
    }

    private var metadata: some View {
        VStack(spacing: 16) {
            MusicArtwork(item: item, cachedFile: session.library.artworkLocation(for: item), size: nil)
                .frame(maxWidth: size.isAccessibilityCategory ? 96 : 300)
            Text(item.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            Text(item.subtitle).foregroundStyle(.secondary).multilineTextAlignment(.center)
            PlaybackStatusArea(session: session, player: player)
        }.padding(24).frame(maxWidth: .infinity)
    }
}

/// 品质徽标（T4）：状态映射见 PlaybackQualityBadge（纯函数，含测试）。
/// 数据源——解析中取播放音质设置（目标档位）；本地/下载文件取存储后缀
/// （后缀恒为嗅探格式，见 MusicLibraryAudio.stageFile）；在线已解析取
/// musicUrl 回包 type（session.playingQuality）；无曲目/载入失败不渲染。
private struct PlaybackQualityBadgeView: View {
    @ObservedObject var session: MusicSession
    let item: CatalogItem
    @State private var showingDetails = false
    @State private var officialQuality: String?
    @AccessibilityFocusState private var focused: Bool

    private var label: String {
        if session.showingOfficialPlayback { return session.pending == nil ? (officialQuality ?? "Apple Music 官方") : "Apple Music 官方" }
        let tier = PlaybackQualityBadge.label(
            isResolving: session.pending != nil,
            targetQuality: session.requestedQuality,
            localFormat: session.playingLocalURL?.pathExtension,
            resolvedQuality: session.playingQuality
        ) ?? "音质详情"
        if session.playingLocalURL != nil { return tier.uppercased() }
        if session.pending != nil { return "请求 · \(tier)" }
        guard session.playingQuality != nil else { return tier }
        let suffix = PlaybackQualityPresentation.isDowngraded(requested: session.requestedQuality, resolved: session.playingQuality)
            ? " · 已降级" : ""
        return "协商 · \(tier)\(suffix)"
    }

    var body: some View {
        Button { showingDetails = true } label: {
            Text(verbatim: label)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill(Color(uiColor: .secondarySystemFill)))
                .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .onReceive(session.player.$audioDiagnostics.map(\.officialQuality).removeDuplicates()) { officialQuality = $0 }
        .accessibilityLabel("音质 \(label)")
        .accessibilityHint("查看音轨参数和当前输出")
        .accessibilityFocused($focused)
        .sheet(isPresented: $showingDetails, onDismiss: { focused = true }) {
            NavigationView {
                MusicPlaybackQualityView(session: session, player: session.player)
            }.navigationViewStyle(.stack)
        }
    }
}

/// 载入指示与错误文本：依赖 session（pending/错误）+ player.state（缓冲），
/// 独立成小容器让父级不必观察 player。
private struct PlaybackStatusArea: View {
    @ObservedObject var session: MusicSession
    let player: NativePlaybackEngine
    @State private var playbackState: PlaybackState = .stopped

    @ViewBuilder var body: some View {
        Group {
            if session.pending != nil || playbackState == .buffering { ProgressView("正在载入") }
            if let error = session.playbackError { Text(error).foregroundStyle(.secondary) }
        }.onReceive(player.$state.removeDuplicates()) { playbackState = $0 }
    }
}

/// 播放控制容器（T3 Apple Music 版式，T14 收紧：从上到下）：
/// ①进度条行（细进度条；下方双端点时间——左已播 m:ss、右剩余 −m:ss，徽标居中）
/// → ②传输三键（播放暂停居中放大）→ ③系统音量条（44pt 交互区）
/// → ④底部三钮（歌词/输出/待播清单）+ 状态小字；独立观察 player 只重算本容器。
private struct PlayerControlHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Sibling scroll regions keep lyrics and controls independently reachable, even at AX5.
private struct PlayerControlsRegion: View {
    let session: MusicSession
    let player: NativePlaybackEngine
    let item: CatalogItem
    let lyrics: LyricsVisibilityBridge
    let maximumHeight: CGFloat
    @State private var contentHeight: CGFloat?

    var body: some View {
        ScrollView {
            TransportArea(session: session, player: player, item: item, lyrics: lyrics)
                .padding(.horizontal, 24).padding(.vertical, 12)
                .frame(maxWidth: 600).frame(maxWidth: .infinity)
                .background(GeometryReader { geometry in
                    Color.clear.preference(key: PlayerControlHeightKey.self, value: geometry.size.height)
                })
        }
        .frame(height: min(contentHeight ?? maximumHeight, maximumHeight))
        .onPreferenceChange(PlayerControlHeightKey.self) { height in
            if height > 0, contentHeight != height { contentHeight = height }
        }
        .background(Color(uiColor: .systemBackground))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("播放控制")
    }
}

private struct TransportArea: View {
    @ObservedObject var session: MusicSession
    let player: NativePlaybackEngine
    @State private var showingQueue = false
    @AccessibilityFocusState private var queueFocused: Bool
    /// 进度行音质徽标的数据源（封面/歌名所在条目）。
    let item: CatalogItem
    let lyrics: LyricsVisibilityBridge

    /// 定时状态收敛成控制区末尾的一行小字，无内容时不显示。
    private var statusHint: String? {
        if session.stopAfterCurrentSong { return "播完当前歌曲后暂停" }
        if let end = session.sleepUntil { return "将在 \(end.formatted(date: .omitted, time: .shortened)) 暂停" }
        return nil
    }

    var body: some View {
        VStack(spacing: 12) {
            // ① 进度条行：解析中或 duration≤0 时整行不显示（沿用既有显示条件）。
            PlaybackProgressArea(session: session, player: player, item: item)
            // ② 传输三键行：播放/暂停居中且明显更大。
            HStack(spacing: 20) {
                skipButton(-1, session: session)
                TransportButton(session: session, player: player, prominent: true)
                skipButton(1, session: session)
            }
            // ③ 系统音量条：两端 speaker 小图标，拖动即时控制系统音量。
            volumeRow
            // ④ 底部行：歌词 / AirPlay 输出（居中，复用现有 AirPlayPicker）/ 待播清单。
            bottomRow
            if let hint = statusHint { Text(hint).font(.caption).foregroundStyle(.secondary) }
        }
    }

    // MARK: ③ 系统音量条

    private var volumeRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "speaker.wave.1")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            // 限定宿主高度，保留系统滑块尺寸与命中行为。
            SystemVolumeSlider()
                .frame(height: 44)
            Image(systemName: "speaker.wave.3")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }

    // MARK: ④ 底部行三按钮

    private var bottomRow: some View {
        HStack(spacing: 0) {
            LyricsToggleButton(visibility: lyrics)
            Spacer()
            AirPlayPicker().frame(width: 48, height: 48)
            Spacer()
            Button { showingQueue = true } label: {
                Image(systemName: "list.bullet")
                    .font(.title2)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("待播清单")
            .accessibilityFocused($queueFocused)
        }
        .sheet(isPresented: $showingQueue, onDismiss: { queueFocused = true }) {
            NavigationView {
                MusicQueuePanel(session: session)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { showingQueue = false } } }
            }.navigationViewStyle(.stack)
        }
    }
}

/// 从歌词区域关闭时，把焦点送回仍然存在的开关。
private struct LyricsToggleButton: View {
    @ObservedObject var visibility: LyricsVisibilityBridge
    @AccessibilityFocusState private var focused: Bool

    var body: some View {
        Button { visibility.isVisible.toggle() } label: {
            Image(systemName: visibility.isVisible ? "quote.bubble.fill" : "quote.bubble")
                .font(.title2)
                .foregroundStyle(visibility.isVisible ? Color.accentColor : Color.secondary)
                .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("歌词")
        .accessibilityValue(visibility.isVisible ? "已打开" : "已关闭")
        .accessibilityAddTraits(visibility.isVisible ? .isSelected : [])
        .accessibilityHint("切换歌词显示")
        .accessibilityFocused($focused)
        .onChange(of: visibility.isVisible) { if !$0 { focused = true } }
    }
}

/// Only this part of the control region observes periodic playback position updates.
private struct PlaybackProgressArea: View {
    @ObservedObject var session: MusicSession
    @ObservedObject var player: NativePlaybackEngine
    let item: CatalogItem
    @Environment(\.sizeCategory) private var size

    var body: some View {
        if session.pending == nil && player.duration > 0 {
            VStack(spacing: 4) {
                Slider(value: Binding(get: { min(player.position, player.duration) }, set: session.seek), in: 0...player.duration)
                    .frame(minHeight: 44)
                    .accessibilityLabel("播放进度")
                    .accessibilityValue(playbackProgressAccessibilityValue(position: player.position, duration: player.duration))
                AdaptiveActionStack(spacing: 4) {
                    Text(verbatim: formatPlaybackTime(player.position))
                        .accessibilityHidden(true)
                    if !size.isAccessibilityCategory { Spacer() }
                    PlaybackQualityBadgeView(session: session, item: item)
                    if !size.isAccessibilityCategory { Spacer() }
                    Text(verbatim: formatRemainingPlaybackTime(position: player.position, duration: player.duration))
                        .accessibilityHidden(true)
                }
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }
}

/// 保留系统音量滑块的外观与辅助技术行为；路由选择由独立 AirPlay 按钮提供。
private struct SystemVolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 10, height: 44))
        view.showsRouteButton = false
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        labelSlider(in: view)
        return view
    }

    func updateUIView(_ view: MPVolumeView, context: Context) {
        labelSlider(in: view)
    }

    private func labelSlider(in view: MPVolumeView) {
        guard let slider = Self.volumeSlider(in: view) else { return }
        slider.accessibilityLabel = "音量"
    }

    private static func volumeSlider(in view: UIView) -> UISlider? {
        for subview in view.subviews {
            if let slider = subview as? UISlider { return slider }
            if let slider = volumeSlider(in: subview) { return slider }
        }
        return nil
    }

}

#endif
