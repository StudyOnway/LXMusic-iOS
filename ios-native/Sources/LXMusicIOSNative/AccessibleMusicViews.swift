#if canImport(SwiftUI)
import SwiftUI

@MainActor
public struct AccessibleMusicRootView: View {
    @ObservedObject private var model: AccessibleMusicModel

    public init(model: AccessibleMusicModel) {
        _model = ObservedObject(wrappedValue: model)
    }

    public var body: some View {
        AccessibleNavigationContainer {
            List {
                Section(header: Text(model.strings[.nowPlaying]).accessibilityAddTraits(.isHeader)) {
                    AccessibleNowPlayingCard(
                        snapshot: model.snapshot,
                        strings: model.strings,
                        onToggle: { model.send(.playbackToggle) },
                        onPrevious: { model.send(.previous) },
                        onNext: { model.send(.next) },
                        onSeek: { model.send(.seek($0)) },
                        onVolume: { model.send(.setVolume($0)) })
                }

                Section(header: Text(model.strings[.features]).accessibilityAddTraits(.isHeader)) {
                    NavigationLink(destination: AccessibleLibraryView(model: model)) {
                        Text(model.strings[.library])
                    }
                    NavigationLink(destination: AccessibleLyricsView(model: model)) {
                        Text(model.strings[.lyrics])
                    }
                    NavigationLink(destination: AccessibleDownloadsView(model: model)) {
                        Text(model.strings[.downloads])
                    }
                    NavigationLink(destination: AccessibleSyncView(model: model)) {
                        Text(model.strings[.sync])
                    }
                    NavigationLink(destination: AccessibleSearchView(model: model)) {
                        Text(model.strings[.searchMusic])
                    }
                    NavigationLink(destination: AccessibleSourceManagementView(model: model)) {
                        Text(model.strings[.sourceManagement])
                    }
                    NavigationLink(destination: AccessibleQueueView(model: model)) {
                        Text(model.strings[.queue])
                    }
                    NavigationLink(destination: AccessibleSettingsView(model: model)) {
                        Text(model.strings[.settings])
                    }
                }
            }
            .navigationBarTitle(model.strings[.appTitle])
            .listStyle(GroupedListStyle())
        }
        .onAppear { model.connect() }
    }
}

@MainActor
public struct AccessibleQueueView: View {
    @ObservedObject var model: AccessibleMusicModel

    public init(model: AccessibleMusicModel) { self.model = model }

    public var body: some View {
        List {
            Section(header: Text(model.strings[.playbackSettings])) {
                Picker(model.strings[.playMode], selection: Binding(
                    get: { model.queue.repeatMode },
                    set: { model.send(.setRepeatMode($0)) }
                )) {
                    ForEach(RepeatMode.allCases, id: \.self) { mode in
                        Text(model.repeatModeLabel(mode)).tag(mode)
                    }
                }
                Slider(value: Binding(
                    get: { model.playbackRate },
                    set: { model.send(.setRate($0)) }
                ), in: 0.6...2.0, step: 0.05)
                .accessibilityLabel(model.strings[.playbackRate])
                .accessibilityValue(String(format: "%.2f×", model.playbackRate))
            }

            Section(header: Text(model.strings[.queue])) {
                if model.queue.tracks.isEmpty {
                    AccessibleEmptyState(
                        title: model.strings[.queueEmpty],
                        message: model.strings[.chooseSongFirst])
                } else {
                    ForEach(Array(model.queue.tracks.enumerated()), id: \.element.id) { index, track in
                        Button(action: { model.playQueueTrack(track.id) }) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(track.title)
                                Text(track.artist).font(.subheadline).foregroundColor(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(track.title)，\(track.artist)")
                        .accessibilityValue(index == model.queue.currentIndex ? model.strings[.currentPlaying] : "")
                        .accessibilityAddTraits(index == model.queue.currentIndex ? .isSelected : [])
                    }
                    .onDelete { model.removeQueueTracks(at: $0) }
                    .onMove { model.moveQueueTracks(from: $0, to: $1) }
                }
                Button(model.strings[.clearQueue]) { model.clearQueue() }
                    .disabled(model.queue.tracks.isEmpty)
            }
        }
        .navigationBarTitle(model.strings[.queue])
        .navigationBarItems(trailing: EditButton())
    }
}

@MainActor
public struct AccessibleLibraryView: View {
    @ObservedObject var model: AccessibleMusicModel

    public init(model: AccessibleMusicModel) { self.model = model }

    public var body: some View {
        List {
            Section(header: Text(model.strings[.playlists])) {
                NavigationLink(destination: NewPlaylistView(model: model)) {
                    Text(model.strings[.newPlaylist])
                }
                ForEach(model.library.playlists) { playlist in
                    NavigationLink(destination: AccessiblePlaylistView(model: model, playlist: playlist)) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(playlist.name)
                            Text("\(playlist.trackCount)")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }

            Section(header: Text(model.strings[.favorites])) {
                trackButtons(model.library.favorites, playlistID: "love")
            }

            Section(header: Text(model.strings[.recent])) {
                trackButtons(model.library.recent, playlistID: nil)
            }

            Section {
                Button(model.strings[.moreLibraryTools]) { model.openLegacyLibraryTools() }
            }
        }
        .navigationBarTitle(model.strings[.library])
        .onAppear { model.refreshLibrary() }
    }

    @ViewBuilder
    private func trackButtons(_ tracks: [TrackPresentation], playlistID: String?) -> some View {
        if tracks.isEmpty {
            Text(model.strings[.emptyPlaylist]).foregroundColor(.secondary)
        } else {
            ForEach(tracks) { track in
                Button(action: { model.playLibraryTrack(track.id, playlistID: playlistID) }) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.title)
                        Text(track.artist).font(.subheadline).foregroundColor(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(track.title)，\(track.artist)")
            }
        }
    }
}

@MainActor
public struct NewPlaylistView: View {
    @ObservedObject var model: AccessibleMusicModel
    @State private var name = ""

    public var body: some View {
        Form {
            TextField(model.strings[.playlistName], text: $name)
            Button(model.strings[.createAction]) {
                model.createPlaylist(name: name)
                name = ""
            }
            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .navigationBarTitle(model.strings[.newPlaylist])
    }
}

@MainActor
public struct AccessiblePlaylistView: View {
    @ObservedObject var model: AccessibleMusicModel
    let playlist: PlaylistSummary
    @State private var name: String
    @State private var showDeleteConfirmation = false

    public init(model: AccessibleMusicModel, playlist: PlaylistSummary) {
        self.model = model
        self.playlist = playlist
        _name = State(initialValue: playlist.name)
    }

    public var body: some View {
        List {
            if !isBuiltIn {
                Section {
                    TextField(model.strings[.playlistName], text: $name)
                    Button(model.strings[.renameAction]) {
                        model.renamePlaylist(playlist.id, name: name)
                    }
                    Button(model.strings[.deletePlaylist]) { showDeleteConfirmation = true }
                }
            }

            Section {
                if model.playlistDetail?.playlist.id != playlist.id || model.playlistDetail?.tracks.isEmpty != false {
                    Text(model.strings[.emptyPlaylist]).foregroundColor(.secondary)
                } else if let tracks = model.playlistDetail?.tracks {
                    ForEach(tracks) { track in
                        Button(action: { model.playLibraryTrack(track.id, playlistID: playlist.id) }) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(track.title)
                                Text(track.artist).font(.subheadline).foregroundColor(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(track.title)，\(track.artist)")
                        .contextMenu {
                            Button(isFavoritesList
                                ? model.strings[.unfavoriteAction]
                                : model.strings[.favoriteAction]) {
                                model.setTrackFavorite(track.id, favorite: !isFavoritesList, in: playlist.id)
                            }
                        }
                    }
                    .onDelete { model.removePlaylistTracks(playlist.id, at: $0) }
                    .onMove { model.movePlaylistTracks(playlist.id, from: $0, to: $1) }
                }
            }
        }
        .navigationBarTitle(playlist.name)
        .navigationBarItems(trailing: EditButton())
        .onAppear { model.loadPlaylist(playlist.id) }
        .alert(isPresented: $showDeleteConfirmation) {
            Alert(
                title: Text(model.strings[.deletePlaylist]),
                message: Text(playlist.name),
                primaryButton: .destructive(Text(model.strings[.deletePlaylist])) {
                    model.deletePlaylist(playlist.id)
                },
                secondaryButton: .cancel())
        }
    }

    private var isBuiltIn: Bool { playlist.id == "default" || playlist.id == "love" }
    private var isFavoritesList: Bool { playlist.id == "love" }
}

@MainActor
public struct AccessibleLyricsView: View {
    @ObservedObject var model: AccessibleMusicModel

    public init(model: AccessibleMusicModel) { self.model = model }

    public var body: some View {
        List {
            Section {
                Toggle(model.strings[.showTranslation], isOn: Binding(
                    get: { model.showLyricTranslation },
                    set: { model.setLyricTranslation($0) }
                ))
                Toggle(model.strings[.showRomanization], isOn: Binding(
                    get: { model.showLyricRomanization },
                    set: { model.setLyricRomanization($0) }
                ))
            }

            Section(header: Text(model.strings[.lyrics])) {
                if model.lyric.lines.isEmpty {
                    AccessibleEmptyState(title: model.strings[.noLyrics], message: model.strings[.lyricHint])
                } else {
                    ForEach(model.lyric.lines) { line in
                        Button(action: { model.seekToLyricLine(line.id) }) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(line.text)
                                if let translation = line.translation, !translation.isEmpty {
                                    Text(translation).font(.subheadline).foregroundColor(.secondary)
                                }
                                if let romanization = line.romanization, !romanization.isEmpty {
                                    Text(romanization).font(.footnote).foregroundColor(.secondary)
                                }
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityHint(model.strings[.lyricHint])
                        .accessibilityValue(line.id == model.lyric.currentLineID ? model.strings[.currentPlaying] : "")
                        .accessibilityAddTraits(line.id == model.lyric.currentLineID ? .isSelected : [])
                    }
                }
            }
        }
        .navigationBarTitle(model.strings[.lyrics])
        .onAppear { model.refreshLyrics() }
    }
}

@MainActor
public struct AccessibleDownloadsView: View {
    @ObservedObject var model: AccessibleMusicModel

    public init(model: AccessibleMusicModel) { self.model = model }

    public var body: some View {
        List {
            Section(header: Text(model.strings[.downloads])) {
                if let error = model.error(for: .download) {
                    AccessibleEmptyState(title: model.strings[.serviceUnavailable], message: error)
                }
                if model.downloads.jobs.isEmpty {
                    Text(model.strings[.noResults]).foregroundColor(.secondary)
                } else {
                    ForEach(model.downloads.jobs) { job in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(job.track.title).font(.headline)
                            Text(model.downloadStateLabel(job.state)).foregroundColor(.secondary)
                            if let total = job.totalBytes, total > 0 {
                                Text("\(model.byteCount(job.completedBytes)) / \(model.byteCount(total))")
                                    .font(.footnote)
                            }
                            if let error = job.errorMessage, !error.isEmpty {
                                Text(error).font(.footnote).foregroundColor(.secondary)
                            }
                            AdaptiveActionStack {
                                switch job.state {
                                case .downloading, .queued:
                                    Button(model.strings[.pauseAction]) { model.downloadCommand(.pause, jobID: job.id) }
                                    Button(model.strings[.cancelAction]) { model.downloadCommand(.cancel, jobID: job.id) }
                                case .paused:
                                    Button(model.strings[.resumeAction]) { model.downloadCommand(.resume, jobID: job.id) }
                                    Button(model.strings[.cancelAction]) { model.downloadCommand(.cancel, jobID: job.id) }
                                case .failed:
                                    Button(model.strings[.retry]) { model.downloadCommand(.retry, jobID: job.id) }
                                    Button(model.strings[.removeAction]) { model.downloadCommand(.remove, jobID: job.id) }
                                case .completed, .cancelled:
                                    Button(model.strings[.removeAction]) { model.downloadCommand(.remove, jobID: job.id) }
                                }
                            }
                        }
                        .accessibilityElement(children: .contain)
                    }
                }
            }

            Section(header: Text(model.strings[.cache])) {
                Text("\(model.strings[.cache])：\(model.byteCount(model.downloads.cacheBytes))")
                Text("\(model.strings[.freeSpace])：\(model.byteCount(model.downloads.freeBytes))")
                Button(model.strings[.clearCache]) { model.downloadCommand(.clearCache) }
            }

            Section(header: Text(model.strings[.localMusic])) {
                ForEach(model.downloads.localTracks) { track in
                    Button(action: { model.playLibraryTrack(track.id, playlistID: "native_downloads") }) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(track.title)
                            Text(track.artist).font(.subheadline).foregroundColor(.secondary)
                        }
                    }
                }
                Button(model.strings[.importLocalMusic]) { model.openLegacyLocalImport() }
            }
        }
        .navigationBarTitle(model.strings[.downloads])
        .onAppear { model.refreshDownloads() }
    }
}

@MainActor
public struct AccessibleSyncView: View {
    @ObservedObject var model: AccessibleMusicModel
    @State private var host = ""
    @State private var authCode = ""

    public init(model: AccessibleMusicModel) { self.model = model }

    public var body: some View {
        Form {
            Section(header: Text(model.strings[.sync])) {
                if let error = model.error(for: .sync) {
                    AccessibleEmptyState(title: model.strings[.serviceUnavailable], message: error)
                }
                Toggle(model.strings[.enabled], isOn: Binding(
                    get: { model.settings.syncEnabled },
                    set: { model.setSyncEnabled($0) }
                ))
                TextField(model.strings[.syncHost], text: $host)
                    .autocapitalization(.none)
                SecureField(model.strings[.authCode], text: $authCode)
                Button(model.strings[.saveAction]) { model.updateSyncHost(host) }
                    .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Text(model.syncStateLabel(model.sync.state))
                if let message = model.sync.message, !message.isEmpty {
                    Text(message).foregroundColor(.secondary)
                }
                Button(model.strings[.connectAction]) { model.connectSync(host: host, authCode: authCode) }
                    .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(model.strings[.disconnectAction]) { model.disconnectSync() }
                Button(model.strings[.backupRestore]) { model.openLegacyBackupRestore() }
            }
        }
        .navigationBarTitle(model.strings[.sync])
        .onAppear {
            model.refreshSyncAndSettings()
            if host.isEmpty { host = model.sync.endpointDescription ?? "" }
        }
    }
}

@MainActor
public struct AccessibleNowPlayingCard: View {
    let snapshot: PlaybackSnapshot
    let strings: NativeStrings
    let onToggle: @MainActor @Sendable () -> Void
    let onPrevious: @MainActor @Sendable () -> Void
    let onNext: @MainActor @Sendable () -> Void
    let onSeek: @MainActor @Sendable (Double) -> Void
    let onVolume: @MainActor @Sendable (Double) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        snapshot: PlaybackSnapshot,
        strings: NativeStrings,
        onToggle: @escaping @MainActor @Sendable () -> Void,
        onPrevious: @escaping @MainActor @Sendable () -> Void,
        onNext: @escaping @MainActor @Sendable () -> Void,
        onSeek: @escaping @MainActor @Sendable (Double) -> Void,
        onVolume: @escaping @MainActor @Sendable (Double) -> Void
    ) {
        self.snapshot = snapshot
        self.strings = strings
        self.onToggle = onToggle
        self.onPrevious = onPrevious
        self.onNext = onNext
        self.onSeek = onSeek
        self.onVolume = onVolume
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(snapshot.track?.title ?? strings[.noTrack]).font(.headline)
                Text(snapshot.track?.artist ?? strings[.chooseTrack])
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(strings[.currentTrack])
            .accessibilityValue(snapshot.accessibilitySummary(language: strings.language))

            Slider(value: Binding(get: { snapshot.progressValue }, set: onSeek), in: 0...1)
                .accessibilityLabel(strings[.playbackProgress])
                .accessibilityValue(progressDescription)

            AdaptiveActionStack(spacing: 20) {
                Button(strings[.previous], action: onPrevious)
                Button(snapshot.state == .playing ? strings[.pause] : strings[.play], action: onToggle)
                    .disabled(snapshot.track == nil)
                    .accessibilityValue(snapshot.accessibilityState(language: strings.language))
                    .magicTapAction(onToggle)
                Button(strings[.next], action: onNext)
            }
            .frame(maxWidth: .infinity)

            Slider(value: Binding(get: { snapshot.volume }, set: onVolume), in: 0...1)
                .accessibilityLabel(strings[.volume])
                .accessibilityValue("\(Int(snapshot.volume * 100))%")
        }
        .padding(.vertical, 8)
        .transaction { transaction in
            if reduceMotion { transaction.animation = nil }
        }
    }

    private var progressDescription: String {
        guard snapshot.duration > 0 else { return strings[.noDuration] }
        return "\(formatTime(snapshot.position)) / \(formatTime(snapshot.duration))"
    }

    private func formatTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

@MainActor
public struct AccessibleSearchView: View {
    @ObservedObject var model: AccessibleMusicModel
    @State private var query = ""

    public init(model: AccessibleMusicModel) { self.model = model }

    public var body: some View {
        List {
            Section {
                Picker(model.strings[.searchSource], selection: $model.selectedSearchSourceID) {
                    Text(model.strings[.allSources]).tag("all")
                    ForEach(model.sources.filter { !$0.isCustom }) { source in
                        Text(source.name).tag(source.id)
                    }
                }
                TextField(model.strings[.searchPrompt], text: $query, onCommit: { model.search(query) })
                    .autocapitalization(.none)
                    .accessibilityLabel(model.strings[.searchMusic])
                Button(model.strings[.search]) { model.search(query) }
                Button(model.strings[.loadHotSearch]) { model.loadHotSearch() }
                if model.isSearching {
                    Button(model.strings[.cancelSearch]) { model.cancelSearch() }
                }
            }

            if !model.hotKeywords.isEmpty {
                Section(header: Text(model.strings[.hotSearch])) {
                    ForEach(model.hotKeywords, id: \.self) { keyword in
                        Button(keyword) {
                            query = keyword
                            model.search(keyword)
                        }
                    }
                }
            }

            Section(header: Text(model.strings[.searchResults])) {
                if model.isSearching {
                    HStack(spacing: 8) {
                        if #available(iOS 14.0, *) {
                            ProgressView()
                        }
                        Text(model.strings[.searching])
                    }
                    .accessibilityElement(children: .combine)
                } else if let error = model.error(for: .search) {
                    AccessibleEmptyState(title: model.strings[.serviceUnavailable], message: error)
                } else if model.searchResults.isEmpty {
                    AccessibleEmptyState(title: model.strings[.noResults], message: model.strings[.searchInstructions])
                } else {
                    ForEach(model.searchResults) { track in
                        VStack(alignment: .leading, spacing: 8) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(track.title).font(.headline)
                                Text(track.artist).font(.subheadline).foregroundColor(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                            AdaptiveActionStack {
                                Button(model.strings[.play]) { model.select(track) }
                                Button(model.strings[.downloadAction]) { model.enqueueDownload(track.id) }
                            }
                        }
                    }
                    if model.hasMoreSearchResults {
                        Button(model.strings[.nextPage]) { model.loadNextSearchPage() }
                    }
                }
            }
        }
        .navigationBarTitle(model.strings[.searchMusic])
        .onAppear { model.refreshSources() }
    }
}

@MainActor
public struct AccessibleSourceManagementView: View {
    @ObservedObject var model: AccessibleMusicModel
    @State private var sourceToDelete: MusicSourceSummary?

    public init(model: AccessibleMusicModel) { self.model = model }

    public var body: some View {
        List {
            Section {
                NavigationLink(destination: CustomSourceScriptView(model: model, source: nil)) {
                    Text(model.strings[.importSource])
                }
                Text(model.strings[.sourceRisk])
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }

            if model.sources.isEmpty {
                AccessibleEmptyState(
                    title: model.strings[.noSources],
                    message: model.strings[.sourceRisk])
            } else {
                ForEach(model.sources) { source in
                    Section(header: Text(source.name)) {
                        sourceSummary(source)
                        if source.isCustom {
                            Button(source.isEnabled ? model.strings[.disableSource] : model.strings[.enableSource]) {
                                model.setSource(source, enabled: !source.isEnabled)
                            }
                            NavigationLink(destination: CustomSourceScriptView(model: model, source: source)) {
                                Text(model.strings[.updateSource])
                            }
                            Button(model.strings[.deleteSource]) { sourceToDelete = source }
                        } else if !source.isEnabled {
                            Button(model.strings[.enableSource]) {
                                model.setSource(source, enabled: true)
                            }
                        }
                    }
                }
            }
        }
        .navigationBarTitle(model.strings[.sourceManagement])
        .onAppear { model.refreshSources() }
        .alert(isPresented: Binding(
            get: { sourceToDelete != nil },
            set: { if !$0 { sourceToDelete = nil } }
        )) {
            Alert(
                title: Text(model.strings[.deleteSource]),
                message: Text(sourceToDelete?.name ?? ""),
                primaryButton: .destructive(Text(model.strings[.deleteSource])) {
                    if let source = sourceToDelete { model.deleteSource(source) }
                    sourceToDelete = nil
                },
                secondaryButton: .cancel())
        }
    }

    private func sourceSummary(_ source: MusicSourceSummary) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(source.isCustom ? model.strings[.customSource] : model.strings[.builtInSource])
            if source.isEnabled { Text(model.strings[.active]).foregroundColor(.secondary) }
            if !source.domains.isEmpty {
                Text("\(model.strings[.domains])：\(source.domains.joined(separator: "，"))")
            }
            if !source.permissions.isEmpty {
                Text("\(model.strings[.permissions])：\(source.permissions.joined(separator: "，"))")
            }
            if let status = source.statusMessage, !status.isEmpty {
                Text("\(model.strings[.sourceStatus])：\(status)")
            }
        }
        .font(.footnote)
        .accessibilityElement(children: .combine)
    }
}

@MainActor
public struct CustomSourceScriptView: View {
    @ObservedObject var model: AccessibleMusicModel
    let source: MusicSourceSummary?
    @State private var script = ""

    public init(model: AccessibleMusicModel, source: MusicSourceSummary?) {
        self.model = model
        self.source = source
    }

    public var body: some View {
        Form {
            Section(header: Text(model.strings[.sourceScript])) {
                LegacyTextEditor(text: $script)
                    .frame(minHeight: 220)
                    .accessibilityLabel(model.strings[.sourceScript])
                Text(model.strings[.sourceRisk])
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            Button(source == nil ? model.strings[.importAction] : model.strings[.updateAction]) {
                model.saveSourceScript(script, replacing: source)
            }
            .disabled(script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .navigationBarTitle(source == nil ? model.strings[.importSource] : model.strings[.updateSource])
    }
}

@MainActor
public struct AccessibleSettingsView: View {
    @ObservedObject var model: AccessibleMusicModel
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var cacheSize = ""

    public init(model: AccessibleMusicModel) { self.model = model }

    public var body: some View {
        Form {
            Section(header: Text(model.strings[.settings])) {
                Picker(model.strings[.language], selection: Binding(
                    get: { model.language },
                    set: { model.setLanguage($0) }
                )) {
                    Text("简体中文").tag(NativeLanguage.simplifiedChinese)
                    Text("繁體中文").tag(NativeLanguage.traditionalChinese)
                    Text("English").tag(NativeLanguage.english)
                }
                Picker(model.strings[.quality], selection: Binding(
                    get: { model.settings.preferredQuality ?? "128k" },
                    set: { model.setQuality($0) }
                )) {
                    // 档名走 MusicQuality.displayName 单点（T10 收口：与全应用八档中文名同源，
                    // 不再裸露 128k/320k 等内部值）；tag 仍是档位原值，交互语义不变。
                    ForEach(MusicQuality.legacyPanelTiers, id: \.self) { Text(MusicQuality.displayName($0)).tag($0) }
                }
                TextField(model.strings[.cacheSize], text: $cacheSize, onCommit: {
                    model.setCacheSize(cacheSize)
                })
                    .keyboardType(.numberPad)
                Picker(model.strings[.filenameFormat], selection: Binding(
                    get: { model.settings.downloadFileName },
                    set: { model.setDownloadFilename($0) }
                )) {
                    ForEach(["歌名 - 歌手", "歌手 - 歌名", "歌名"], id: \.self) { value in
                        Text(model.filenameLabel(value)).tag(value)
                    }
                }
            }

            Section(header: Text(model.strings[.systemAccessibility])) {
                HStack {
                    Text(model.strings[.systemReduceMotion])
                    Spacer()
                    Text(systemReduceMotion ? model.strings[.enabled] : model.strings[.disabled])
                        .foregroundColor(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .navigationBarTitle(model.strings[.settings])
        .onAppear {
            model.refreshSyncAndSettings()
            cacheSize = model.settings.cacheSizeMB
        }
    }
}

@MainActor
public final class AccessibleMusicModel: ObservableObject {
    @Published public private(set) var snapshot: PlaybackSnapshot
    @Published public private(set) var searchResults: [TrackPresentation] = []
    @Published public private(set) var isSearching = false
    @Published public private(set) var errors: [BridgeService: String] = [:]
    @Published public private(set) var bridgeConnected = false
    @Published public private(set) var queue = QueueSnapshot()
    @Published public private(set) var playbackRate = 1.0
    @Published public private(set) var sources: [MusicSourceSummary] = []
    @Published public private(set) var activeSourceID: String?
    @Published public var selectedSearchSourceID = "all"
    @Published public private(set) var hotKeywords: [String] = []
    @Published public private(set) var hasMoreSearchResults = false
    @Published public private(set) var searchPage = 1
    @Published public private(set) var library = LibrarySnapshot()
    @Published public private(set) var playlistDetail: PlaylistDetail?
    @Published public private(set) var lyric = LyricSnapshot(trackID: "", lines: [])
    @Published public private(set) var showLyricTranslation = false
    @Published public private(set) var showLyricRomanization = false
    @Published public private(set) var downloads = DownloadSnapshot()
    @Published public private(set) var sync = SyncSnapshot()
    @Published public private(set) var settings = NativeSettingsSnapshot()
    @Published public var language: NativeLanguage

    private let service: NativeMusicService
    private let announcer: AccessibilityAnnouncing
    private var currentSearchQuery = ""
    private var connectGeneration = 0
    private var hasActiveConnect = false
    private var lastAnnouncedError: String?
    private var repeatAnnouncementCount = 0

    public init(
        service: NativeMusicService,
        snapshot: PlaybackSnapshot = PlaybackSnapshot(),
        language: NativeLanguage = .simplifiedChinese,
        announcer: AccessibilityAnnouncing = SystemAccessibilityAnnouncer()
    ) {
        self.service = service
        self.announcer = announcer
        self.snapshot = snapshot
        self.language = language
        if let eventSource = service as? NativeMusicEventSource {
            eventSource.eventHandler = { [weak self] event in self?.receive(event) }
            eventSource.reloadHandler = { [weak self] in self?.reconnectAfterReload() }
        }
    }

    public var strings: NativeStrings { NativeStrings(language: language) }

    public func error(for domain: BridgeService) -> String? {
        errors[domain]
    }

    public func connect() {
        guard !bridgeConnected, !hasActiveConnect else { return }
        hasActiveConnect = true
        connectGeneration += 1
        let generation = connectGeneration
        Task { [weak self] in
            guard let self, self.connectGeneration == generation else { return }
            defer { if self.connectGeneration == generation { self.hasActiveConnect = false } }
            do {
                let result = try await self.service.request(service: .system, action: .handshake, payload: .null)
                let handshake = try result.decode(BridgeHandshake.self)
                guard self.connectGeneration == generation else { return }
                self.bridgeConnected = handshake.accepts(LXMusicBridgeProtocol.currentVersion)
                if self.bridgeConnected {
                    self.errors = [:]
                    await self.refreshPlayback()
                    await self.refreshSourcesNow()
                    await self.refreshLibraryNow()
                    await self.refreshLyricsNow()
                    await self.refreshDownloadsNow()
                    await self.refreshSyncAndSettingsNow()
                } else {
                    self.handle(BridgeFailure(code: .incompatibleVersion, message: ""), domain: .system)
                }
            } catch {
                guard self.connectGeneration == generation else { return }
                self.bridgeConnected = false
                self.handle(error, domain: .system)
            }
        }
    }

    private func reconnectAfterReload() {
        connectGeneration += 1
        hasActiveConnect = false
        bridgeConnected = false
        connect()
    }

    public func send(_ intent: AccessibilityPlaybackIntent) {
        let payload: PlaybackCommandPayload
        switch intent {
        case .playbackToggle:
            payload = PlaybackCommandPayload(command: snapshot.state == .playing ? .pause : .play)
        case .previous: payload = PlaybackCommandPayload(command: .previous)
        case .next: payload = PlaybackCommandPayload(command: .next)
        case let .seek(value):
            payload = PlaybackCommandPayload(
                command: .seek,
                numberValue: snapshot.duration * min(max(value, 0), 1))
        case let .setVolume(value): payload = PlaybackCommandPayload(command: .volume, numberValue: value)
        case let .setRate(value): payload = PlaybackCommandPayload(command: .rate, numberValue: value)
        case let .setRepeatMode(mode): payload = PlaybackCommandPayload(command: .repeatMode, textValue: mode.rawValue)
        }
        perform(service: .playback, action: .playbackCommand, payload: payload)
    }

    public func search(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchResults = []
            errors[.search] = nil
            return
        }
        isSearching = true
        errors[.search] = nil
        searchPage = 1
        currentSearchQuery = trimmed
        Task {
            do {
                let result = try await service.request(
                    service: .search,
                    action: .search,
                    payload: try JSONValue.encode(SearchRequestPayload(
                        query: trimmed,
                        sourceID: selectedSearchSourceID,
                        page: 1)))
                let page = try result.decode(SearchPage.self)
                searchResults = page.items
                hasMoreSearchResults = page.hasMore
            } catch {
                searchResults = []
                hasMoreSearchResults = false
                handle(error, domain: .search)
            }
            isSearching = false
        }
    }

    public func select(_ track: TrackPresentation) {
        perform(
            service: .search,
            action: .searchResultCommand,
            payload: SearchResultCommandPayload(command: .play, trackID: track.id))
    }

    public func loadNextSearchPage() {
        guard hasMoreSearchResults, !isSearching else { return }
        let nextPage = searchPage + 1
        isSearching = true
        Task {
            do {
                let result = try await service.request(
                    service: .search,
                    action: .searchNextPage,
                    payload: try JSONValue.encode(SearchRequestPayload(
                        query: currentSearchQuery,
                        sourceID: selectedSearchSourceID,
                        page: nextPage)))
                let page = try result.decode(SearchPage.self)
                searchResults.append(contentsOf: page.items.filter { item in
                    !searchResults.contains(where: { $0.id == item.id })
                })
                searchPage = page.page
                hasMoreSearchResults = page.hasMore
            } catch {
                handle(error, domain: .search)
            }
            isSearching = false
        }
    }

    public func cancelSearch() {
        isSearching = false
        perform(service: .search, action: .cancelSearch, payload: ["cancel": true])
    }

    public func loadHotSearch() {
        Task {
            do {
                let value = try await service.request(
                    service: .search,
                    action: .hotSearch,
                    payload: try JSONValue.encode(HotSearchRequestPayload(sourceID: selectedSearchSourceID)))
                hotKeywords = try value.decode(HotSearchPage.self).keywords
            } catch {
                handle(error, domain: .search)
            }
        }
    }

    public func refreshSources() {
        Task { await refreshSourcesNow() }
    }

    public func setSource(_ source: MusicSourceSummary, enabled: Bool) {
        sourceCommand(SourceCommandPayload(
            command: enabled ? .select : .disable,
            sourceID: source.id))
    }

    public func deleteSource(_ source: MusicSourceSummary) {
        sourceCommand(SourceCommandPayload(command: .remove, sourceID: source.id))
    }

    public func saveSourceScript(_ script: String, replacing source: MusicSourceSummary?) {
        sourceCommand(SourceCommandPayload(
            command: source == nil ? .importScript : .updateScript,
            sourceID: source?.id,
            script: script))
    }

    public func playQueueTrack(_ trackID: String) {
        perform(
            service: .queue,
            action: .queueCommand,
            payload: QueueCommandPayload(command: .playTrack, trackIDs: [trackID]))
    }

    public func removeQueueTracks(at offsets: IndexSet) {
        let ids = offsets.compactMap { queue.tracks.indices.contains($0) ? queue.tracks[$0].id : nil }
        guard !ids.isEmpty else { return }
        perform(
            service: .queue,
            action: .queueCommand,
            payload: QueueCommandPayload(command: .removeTracks, trackIDs: ids))
    }

    public func moveQueueTracks(from offsets: IndexSet, to destination: Int) {
        let ids = offsets.compactMap { queue.tracks.indices.contains($0) ? queue.tracks[$0].id : nil }
        guard !ids.isEmpty else { return }
        perform(
            service: .queue,
            action: .queueCommand,
            payload: QueueCommandPayload(command: .moveTracks, trackIDs: ids, position: destination))
    }

    public func clearQueue() {
        perform(
            service: .queue,
            action: .queueCommand,
            payload: QueueCommandPayload(command: .clear))
    }

    public func refreshLibrary() {
        Task { await refreshLibraryNow() }
    }

    public func loadPlaylist(_ playlistID: String) {
        libraryCommand(
            LibraryCommandPayload(command: .detail, playlistID: playlistID),
            expectsDetail: true)
    }

    public func createPlaylist(name: String) {
        libraryCommand(LibraryCommandPayload(command: .createPlaylist, name: name))
    }

    public func renamePlaylist(_ playlistID: String, name: String) {
        libraryCommand(LibraryCommandPayload(
            command: .renamePlaylist,
            playlistID: playlistID,
            name: name))
    }

    public func deletePlaylist(_ playlistID: String) {
        libraryCommand(LibraryCommandPayload(command: .deletePlaylist, playlistID: playlistID))
    }

    public func playLibraryTrack(_ trackID: String, playlistID: String?) {
        libraryCommand(LibraryCommandPayload(
            command: .playTrack,
            playlistID: playlistID,
            trackIDs: [trackID]))
    }

    public func setTrackFavorite(_ trackID: String, favorite: Bool, in playlistID: String) {
        libraryCommand(LibraryCommandPayload(
            command: favorite ? .addFavorites : .removeFavorites,
            playlistID: playlistID,
            trackIDs: [trackID]))
    }

    public func removePlaylistTracks(_ playlistID: String, at offsets: IndexSet) {
        let ids: [String] = offsets.compactMap { index -> String? in
            guard playlistDetail?.playlist.id == playlistID,
                  let tracks = playlistDetail?.tracks,
                  tracks.indices.contains(index) else { return nil }
            return tracks[index].id
        }
        guard !ids.isEmpty else { return }
        libraryCommand(LibraryCommandPayload(
            command: .removeTracks,
            playlistID: playlistID,
            trackIDs: ids))
    }

    public func movePlaylistTracks(_ playlistID: String, from offsets: IndexSet, to destination: Int) {
        let ids: [String] = offsets.compactMap { index -> String? in
            guard playlistDetail?.playlist.id == playlistID,
                  let tracks = playlistDetail?.tracks,
                  tracks.indices.contains(index) else { return nil }
            return tracks[index].id
        }
        guard !ids.isEmpty else { return }
        libraryCommand(LibraryCommandPayload(
            command: .moveTracks,
            playlistID: playlistID,
            trackIDs: ids,
            position: destination))
    }

    public func openLegacyLibraryTools() {
        perform(
            service: .navigation,
            action: .openReactNativeRoute,
            payload: ReactNativeRouteRequest(route: "home", focusReturnID: "library-tools"))
    }

    public func refreshLyrics() {
        Task { await refreshLyricsNow() }
    }

    public func seekToLyricLine(_ lineID: String) {
        lyricCommand(LyricCommandPayload(command: .seekLine, lineID: lineID))
    }

    public func setLyricTranslation(_ enabled: Bool) {
        showLyricTranslation = enabled
        lyricCommand(LyricCommandPayload(command: .toggleTranslation, boolValue: enabled))
    }

    public func setLyricRomanization(_ enabled: Bool) {
        showLyricRomanization = enabled
        lyricCommand(LyricCommandPayload(command: .toggleRomanization, boolValue: enabled))
    }

    public func enqueueDownload(_ trackID: String) {
        downloadCommand(.enqueue, trackID: trackID, quality: settings.preferredQuality)
    }

    public func downloadCommand(
        _ command: DownloadCommandPayload.Command,
        jobID: String? = nil,
        trackID: String? = nil,
        quality: String? = nil
    ) {
        Task {
            do {
                let value = try await service.request(
                    service: .download,
                    action: .downloadCommand,
                    payload: try JSONValue.encode(DownloadCommandPayload(
                        command: command,
                        jobID: jobID,
                        trackID: trackID,
                        quality: quality)))
                downloads = try value.decode(DownloadSnapshot.self)
            } catch {
                handle(error, domain: .download)
            }
        }
    }

    public func refreshDownloads() {
        Task { await refreshDownloadsNow() }
    }

    public func openLegacyLocalImport() {
        perform(
            service: .navigation,
            action: .openReactNativeRoute,
            payload: ReactNativeRouteRequest(route: "home", focusReturnID: "local-import"))
    }

    public func byteCount(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    public func downloadStateLabel(_ state: DownloadState) -> String {
        switch state {
        case .queued: return strings[.downloadStateQueued]
        case .downloading: return strings[.downloadAction]
        case .paused: return strings[.pauseAction]
        case .completed: return strings[.downloadStateCompleted]
        case .failed: return strings[.stateFailed]
        case .cancelled: return strings[.downloadStateCancelled]
        }
    }

    public func refreshSyncAndSettings() {
        Task { await refreshSyncAndSettingsNow() }
    }

    public func connectSync(host: String, authCode: String) {
        syncCommand(SyncCommandPayload(
            command: .connect,
            host: host,
            authCode: authCode.isEmpty ? nil : authCode))
    }

    public func disconnectSync() {
        syncCommand(SyncCommandPayload(command: .disconnect))
    }

    public func updateSyncHost(_ host: String) {
        syncCommand(SyncCommandPayload(command: .updateHost, host: host))
    }

    public func setSyncEnabled(_ enabled: Bool) {
        syncCommand(SyncCommandPayload(command: .setEnabled, boolValue: enabled))
    }

    public func openLegacyBackupRestore() {
        perform(
            service: .navigation,
            action: .openReactNativeRoute,
            payload: ReactNativeRouteRequest(route: "home", focusReturnID: "backup-restore"))
    }

    public func syncStateLabel(_ state: SyncState) -> String {
        switch state {
        case .disabled: return strings[.syncDisabled]
        case .disconnected: return strings[.syncDisconnected]
        case .connecting, .syncing: return strings[.syncConnecting]
        case .connected: return strings[.syncConnected]
        case .conflict: return strings[.syncConflict]
        case .failed: return strings[.syncFailed]
        }
    }

    public func setLanguage(_ value: NativeLanguage) {
        language = value
        settingsCommand(.setLanguage, value: value.rawValue)
    }

    public func setQuality(_ value: String) {
        settingsCommand(.setQuality, value: value)
    }

    public func setCacheSize(_ value: String) {
        settingsCommand(.setCacheSize, value: value)
    }

    public func setDownloadFilename(_ value: String) {
        settingsCommand(.setDownloadFileName, value: value)
    }

    public func filenameLabel(_ value: String) -> String {
        switch (language, value) {
        case (.english, "歌名 - 歌手"): return "Title - Artist"
        case (.english, "歌手 - 歌名"): return "Artist - Title"
        case (.english, "歌名"): return "Title"
        default: return value
        }
    }

    public func repeatModeLabel(_ mode: RepeatMode) -> String {
        switch mode {
        case .off: return strings[.sequential]
        case .one: return strings[.repeatOne]
        case .all: return strings[.repeatAll]
        case .shuffle: return strings[.shuffle]
        }
    }

    private func refreshPlayback() async {
        do {
            let playbackValue = try await service.request(service: .playback, action: .snapshot, payload: .null)
            snapshot = try playbackValue.decode(PlaybackSnapshot.self)
            playbackRate = snapshot.rate
            let queueValue = try await service.request(service: .queue, action: .snapshot, payload: .null)
            queue = try queueValue.decode(QueueSnapshot.self)
        } catch {
            handle(error, domain: .playback)
        }
    }

    private func refreshSourcesNow() async {
        do {
            let value = try await service.request(service: .source, action: .snapshot, payload: .null)
            let snapshot = try value.decode(SourceSnapshot.self)
            sources = snapshot.sources
            activeSourceID = snapshot.activeSourceID
        } catch {
            handle(error, domain: .source)
        }
    }

    private func refreshLibraryNow() async {
        do {
            let value = try await service.request(service: .library, action: .snapshot, payload: .null)
            library = try value.decode(LibrarySnapshot.self)
        } catch {
            handle(error, domain: .library)
        }
    }

    private func libraryCommand(_ payload: LibraryCommandPayload, expectsDetail: Bool = false) {
        Task {
            do {
                let value = try await service.request(
                    service: .library,
                    action: .libraryCommand,
                    payload: try JSONValue.encode(payload))
                if expectsDetail {
                    playlistDetail = try value.decode(PlaylistDetail.self)
                } else {
                    library = try value.decode(LibrarySnapshot.self)
                    if let playlistID = payload.playlistID,
                       library.playlists.contains(where: { $0.id == playlistID }) {
                        loadPlaylist(playlistID)
                    }
                }
            } catch {
                handle(error, domain: .library)
            }
        }
    }

    private func refreshLyricsNow() async {
        do {
            let value = try await service.request(service: .lyric, action: .snapshot, payload: .null)
            lyric = try value.decode(LyricSnapshot.self)
            showLyricTranslation = lyric.showsTranslation
            showLyricRomanization = lyric.showsRomanization
        } catch {
            handle(error, domain: .lyric)
        }
    }

    private func refreshDownloadsNow() async {
        do {
            let value = try await service.request(service: .download, action: .snapshot, payload: .null)
            downloads = try value.decode(DownloadSnapshot.self)
        } catch {
            handle(error, domain: .download)
        }
    }

    private func refreshSyncAndSettingsNow() async {
        await refreshSyncNow()
        await refreshSettingsNow()
    }

    private func refreshSyncNow() async {
        do {
            let syncValue = try await service.request(service: .sync, action: .snapshot, payload: .null)
            sync = try syncValue.decode(SyncSnapshot.self)
        } catch {
            handle(error, domain: .sync)
        }
    }

    private func refreshSettingsNow() async {
        do {
            let settingsValue = try await service.request(service: .settings, action: .snapshot, payload: .null)
            settings = try settingsValue.decode(NativeSettingsSnapshot.self)
            language = settings.language
        } catch {
            handle(error, domain: .settings)
        }
    }

    private func syncCommand(_ payload: SyncCommandPayload) {
        Task {
            do {
                let value = try await service.request(
                    service: .sync,
                    action: .syncCommand,
                    payload: try JSONValue.encode(payload))
                sync = try value.decode(SyncSnapshot.self)
                await refreshSyncAndSettingsNow()
            } catch {
                handle(error, domain: .sync)
            }
        }
    }

    private func settingsCommand(_ command: SettingsCommandPayload.Command, value: String) {
        Task {
            do {
                let response = try await service.request(
                    service: .settings,
                    action: .settingsCommand,
                    payload: try JSONValue.encode(SettingsCommandPayload(command: command, stringValue: value)))
                settings = try response.decode(NativeSettingsSnapshot.self)
                language = settings.language
            } catch {
                handle(error, domain: .settings)
            }
        }
    }

    private func lyricCommand(_ payload: LyricCommandPayload) {
        Task {
            do {
                let value = try await service.request(
                    service: .lyric,
                    action: .lyricCommand,
                    payload: try JSONValue.encode(payload))
                lyric = try value.decode(LyricSnapshot.self)
                showLyricTranslation = lyric.showsTranslation
                showLyricRomanization = lyric.showsRomanization
            } catch {
                handle(error, domain: .lyric)
            }
        }
    }

    private func sourceCommand(_ payload: SourceCommandPayload) {
        Task {
            do {
                let value = try await service.request(
                    service: .source,
                    action: .sourceCommand,
                    payload: try JSONValue.encode(payload))
                let snapshot = try value.decode(SourceSnapshot.self)
                sources = snapshot.sources
                activeSourceID = snapshot.activeSourceID
            } catch {
                handle(error, domain: .source)
            }
        }
    }

    private func receive(_ event: BridgeEvent) {
        switch event.name {
        case .playbackChanged:
            if let value = try? event.payload.decode(PlaybackSnapshot.self) {
                snapshot = value
                playbackRate = value.rate
            }
        case .queueChanged:
            if let value = try? event.payload.decode(QueueSnapshot.self) { queue = value }
        case .sourcesChanged:
            if let value = try? event.payload.decode(SourceSnapshot.self) {
                sources = value.sources
                activeSourceID = value.activeSourceID
            }
        case .libraryChanged:
            if let value = try? event.payload.decode(LibrarySnapshot.self) { library = value }
        case .lyricChanged:
            if let value = try? event.payload.decode(LyricSnapshot.self) {
                lyric = value
                showLyricTranslation = value.showsTranslation
                showLyricRomanization = value.showsRomanization
            }
        case .downloadsChanged:
            if let value = try? event.payload.decode(DownloadSnapshot.self) { downloads = value }
        case .syncChanged:
            if let value = try? event.payload.decode(SyncSnapshot.self) { sync = value }
        case .settingsChanged:
            if let value = try? event.payload.decode(NativeSettingsSnapshot.self) {
                settings = value
                language = value.language
            }
            if case let .object(object) = event.payload,
               case let .number(rate)? = object["playbackRate"] {
                playbackRate = rate
            }
        case .reactNativeRouteClosed:
            if case let .object(object) = event.payload,
               case let .string(focusReturnID)? = object["focusReturnID"] {
                announcer.moveFocus(to: focusReturnID)
            } else {
                announcer.moveFocus(to: nil)
            }
        }
    }

    private func handle(_ error: Error, domain: BridgeService) {
        let message: String
        if let failure = error as? BridgeFailure {
            let key: NativeStringKey
            switch failure.code {
            case .bridgeUnavailable: key = .errorUnavailable
            case .incompatibleVersion: key = .errorVersion
            case .invalidRequest: key = .errorInvalid
            case .cancelled: key = .errorCancelled
            case .timedOut: key = .errorTimeout
            case .offline: key = .errorOffline
            case .permissionDenied: key = .errorPermission
            case .serviceFailure: key = .errorService
            case .unavailableOnIOS: key = .errorUnsupported
            }
            let separator = language == .english ? ": " : "："
            message = failure.message.isEmpty ? strings[key] : "\(strings[key])\(separator)\(failure.message)"
        } else {
            message = error.localizedDescription
        }
        errors[domain] = message
        if message == lastAnnouncedError {
            repeatAnnouncementCount += 1
            announcer.announce("\(message) (\(repeatAnnouncementCount + 1))")
        } else {
            lastAnnouncedError = message
            repeatAnnouncementCount = 0
            announcer.announce(message)
        }
    }

    private func perform<T: Encodable>(service: BridgeService, action: BridgeAction, payload: T) {
        Task {
            do {
                _ = try await self.service.request(
                    service: service,
                    action: action,
                    payload: try JSONValue.encode(payload))
            } catch {
                handle(error, domain: service)
            }
        }
    }
}

public enum AccessibilityPlaybackIntent: Equatable, Sendable {
    case playbackToggle
    case previous
    case next
    case seek(Double)
    case setVolume(Double)
    case setRate(Double)
    case setRepeatMode(RepeatMode)
}
#else
public struct AccessibleMusicRootView {
    public init() {}
}
#endif
