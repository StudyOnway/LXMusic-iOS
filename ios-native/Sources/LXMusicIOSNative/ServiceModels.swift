import Foundation

public struct PlaybackCommandPayload: Codable, Equatable, Sendable {
    public enum Command: String, Codable, Sendable {
        case play, pause, stop, previous, next, seek, volume, rate, repeatMode
    }
    public let command: Command
    public let numberValue: Double?
    public let textValue: String?

    public init(command: Command, numberValue: Double? = nil, textValue: String? = nil) {
        self.command = command
        self.numberValue = numberValue
        self.textValue = textValue
    }
}

public struct QueueSnapshot: Codable, Equatable, Sendable {
    public let tracks: [TrackPresentation]
    public let currentIndex: Int?
    public let repeatMode: RepeatMode

    public init(tracks: [TrackPresentation] = [], currentIndex: Int? = nil, repeatMode: RepeatMode = .off) {
        self.tracks = tracks
        self.currentIndex = currentIndex
        self.repeatMode = repeatMode
    }
}

public struct QueueCommandPayload: Codable, Equatable, Sendable {
    public enum Command: String, Codable, Sendable {
        case playTrack, removeTracks, moveTracks, clear
    }
    public let command: Command
    public let trackIDs: [String]
    public let position: Int?

    public init(command: Command, trackIDs: [String] = [], position: Int? = nil) {
        self.command = command
        self.trackIDs = trackIDs
        self.position = position
    }
}

public struct SearchRequestPayload: Codable, Equatable, Sendable {
    public let query: String
    public let sourceID: String?
    public let page: Int
    public let quality: String?

    public init(query: String, sourceID: String? = nil, page: Int = 1, quality: String? = nil) {
        self.query = query
        self.sourceID = sourceID
        self.page = max(1, page)
        self.quality = quality
    }
}

public struct SearchPage: Codable, Equatable, Sendable {
    public let query: String
    public let items: [TrackPresentation]
    public let page: Int
    public let hasMore: Bool
}

public struct HotSearchRequestPayload: Codable, Equatable, Sendable {
    public let sourceID: String?
    public init(sourceID: String? = nil) { self.sourceID = sourceID }
}

public struct HotSearchPage: Codable, Equatable, Sendable {
    public let sourceID: String
    public let keywords: [String]
    public init(sourceID: String, keywords: [String]) {
        self.sourceID = sourceID
        self.keywords = keywords
    }
}

public struct SearchResultCommandPayload: Codable, Equatable, Sendable {
    public enum Command: String, Codable, Sendable { case play }
    public let command: Command
    public let trackID: String

    public init(command: Command, trackID: String) {
        self.command = command
        self.trackID = trackID
    }
}

public struct MusicSourceSummary: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let isEnabled: Bool
    public let isCustom: Bool
    public let domains: [String]
    public let permissions: [String]
    public let statusMessage: String?

    public init(
        id: String,
        name: String,
        isEnabled: Bool,
        isCustom: Bool,
        domains: [String] = [],
        permissions: [String] = [],
        statusMessage: String? = nil
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.isCustom = isCustom
        self.domains = domains
        self.permissions = permissions
        self.statusMessage = statusMessage
    }
}

public struct SourceSnapshot: Codable, Equatable, Sendable {
    public let sources: [MusicSourceSummary]
    public let activeSourceID: String?
    public let statusMessage: String?

    public init(
        sources: [MusicSourceSummary],
        activeSourceID: String? = nil,
        statusMessage: String? = nil
    ) {
        self.sources = sources
        self.activeSourceID = activeSourceID
        self.statusMessage = statusMessage
    }
}

public struct SourceCommandPayload: Codable, Equatable, Sendable {
    public enum Command: String, Codable, Sendable {
        case select, disable, importScript, updateScript, remove, setUpdateAlerts
    }
    public let command: Command
    public let sourceID: String?
    public let script: String?
    public let boolValue: Bool?

    public init(
        command: Command,
        sourceID: String? = nil,
        script: String? = nil,
        boolValue: Bool? = nil
    ) {
        self.command = command
        self.sourceID = sourceID
        self.script = script
        self.boolValue = boolValue
    }
}

public struct PlaylistSummary: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let trackCount: Int
    public let updatedAt: String?

    public init(id: String, name: String, trackCount: Int, updatedAt: String? = nil) {
        self.id = id
        self.name = name
        self.trackCount = max(0, trackCount)
        self.updatedAt = updatedAt
    }
}

public struct LibrarySnapshot: Codable, Equatable, Sendable {
    public let playlists: [PlaylistSummary]
    public let favorites: [TrackPresentation]
    public let recent: [TrackPresentation]

    public init(
        playlists: [PlaylistSummary] = [],
        favorites: [TrackPresentation] = [],
        recent: [TrackPresentation] = []
    ) {
        self.playlists = playlists
        self.favorites = favorites
        self.recent = recent
    }
}

public struct PlaylistDetail: Codable, Equatable, Sendable {
    public let playlist: PlaylistSummary
    public let tracks: [TrackPresentation]

    public init(playlist: PlaylistSummary, tracks: [TrackPresentation]) {
        self.playlist = playlist
        self.tracks = tracks
    }
}

public struct LibraryCommandPayload: Codable, Equatable, Sendable {
    public enum Command: String, Codable, Sendable {
        case detail, createPlaylist, renamePlaylist, deletePlaylist
        case playTrack, removeTracks, moveTracks, addFavorites, removeFavorites
    }
    public let command: Command
    public let playlistID: String?
    public let trackIDs: [String]
    public let name: String?
    public let position: Int?

    public init(
        command: Command,
        playlistID: String? = nil,
        trackIDs: [String] = [],
        name: String? = nil,
        position: Int? = nil
    ) {
        self.command = command
        self.playlistID = playlistID
        self.trackIDs = trackIDs
        self.name = name
        self.position = position
    }
}

public struct LyricLine: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let startTime: Double
    public let text: String
    public let translation: String?
    public let romanization: String?

    public init(
        id: String,
        startTime: Double,
        text: String,
        translation: String? = nil,
        romanization: String? = nil
    ) {
        self.id = id
        self.startTime = max(0, startTime)
        self.text = text
        self.translation = translation
        self.romanization = romanization
    }
}

public struct LyricSnapshot: Codable, Equatable, Sendable {
    public let trackID: String
    public let lines: [LyricLine]
    public let currentLineID: String?

    public let showsTranslation: Bool
    public let showsRomanization: Bool

    public init(
        trackID: String,
        lines: [LyricLine],
        currentLineID: String? = nil,
        showsTranslation: Bool = false,
        showsRomanization: Bool = false
    ) {
        self.trackID = trackID
        self.lines = lines
        self.currentLineID = currentLineID
        self.showsTranslation = showsTranslation
        self.showsRomanization = showsRomanization
    }
}

public struct LyricCommandPayload: Codable, Equatable, Sendable {
    public enum Command: String, Codable, Sendable {
        case seekLine, toggleTranslation, toggleRomanization
    }
    public let command: Command
    public let lineID: String?
    public let boolValue: Bool?

    public init(command: Command, lineID: String? = nil, boolValue: Bool? = nil) {
        self.command = command
        self.lineID = lineID
        self.boolValue = boolValue
    }
}

public enum DownloadState: String, Codable, Sendable {
    case queued, downloading, paused, completed, failed, cancelled
}

public struct DownloadJob: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let track: TrackPresentation
    public let state: DownloadState
    public let completedBytes: Int64
    public let totalBytes: Int64?
    public let errorMessage: String?

    public init(
        id: String,
        track: TrackPresentation,
        state: DownloadState,
        completedBytes: Int64 = 0,
        totalBytes: Int64? = nil,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.track = track
        self.state = state
        self.completedBytes = max(0, completedBytes)
        self.totalBytes = totalBytes.map { max(0, $0) }
        self.errorMessage = errorMessage
    }
}

public struct DownloadSnapshot: Codable, Equatable, Sendable {
    public let jobs: [DownloadJob]
    public let cacheBytes: Int64
    public let freeBytes: Int64
    public let localTracks: [TrackPresentation]

    public init(
        jobs: [DownloadJob] = [],
        cacheBytes: Int64 = 0,
        freeBytes: Int64 = 0,
        localTracks: [TrackPresentation] = []
    ) {
        self.jobs = jobs
        self.cacheBytes = max(0, cacheBytes)
        self.freeBytes = max(0, freeBytes)
        self.localTracks = localTracks
    }
}

public struct DownloadCommandPayload: Codable, Equatable, Sendable {
    public enum Command: String, Codable, Sendable {
        case enqueue, pause, resume, cancel, retry, remove, clearCache
    }
    public let command: Command
    public let jobID: String?
    public let trackID: String?
    public let quality: String?

    public init(
        command: Command,
        jobID: String? = nil,
        trackID: String? = nil,
        quality: String? = nil
    ) {
        self.command = command
        self.jobID = jobID
        self.trackID = trackID
        self.quality = quality
    }
}

public enum SyncState: String, Codable, Sendable {
    case disabled, disconnected, connecting, connected, syncing, conflict, failed
}

public struct SyncSnapshot: Codable, Equatable, Sendable {
    public let state: SyncState
    public let endpointDescription: String?
    public let progress: Double?
    public let message: String?

    public init(
        state: SyncState = .disabled,
        endpointDescription: String? = nil,
        progress: Double? = nil,
        message: String? = nil
    ) {
        self.state = state
        self.endpointDescription = endpointDescription
        self.progress = progress.map { min(max($0, 0), 1) }
        self.message = message
    }
}

public struct SyncCommandPayload: Codable, Equatable, Sendable {
    public enum Command: String, Codable, Sendable {
        case connect, disconnect, setEnabled, updateHost
    }
    public let command: Command
    public let host: String?
    public let authCode: String?
    public let boolValue: Bool?

    public init(command: Command, host: String? = nil, authCode: String? = nil, boolValue: Bool? = nil) {
        self.command = command
        self.host = host
        self.authCode = authCode
        self.boolValue = boolValue
    }
}

public struct NativeSettingsSnapshot: Codable, Equatable, Sendable {
    public let language: NativeLanguage
    public let preferredQuality: String?
    public let syncEnabled: Bool
    public let cacheSizeMB: String
    public let downloadFileName: String

    public init(
        language: NativeLanguage = .simplifiedChinese,
        preferredQuality: String? = nil,
        syncEnabled: Bool = false,
        cacheSizeMB: String = "1024",
        downloadFileName: String = ""
    ) {
        self.language = language
        self.preferredQuality = preferredQuality
        self.syncEnabled = syncEnabled
        self.cacheSizeMB = cacheSizeMB
        self.downloadFileName = downloadFileName
    }
}

public struct SettingsCommandPayload: Codable, Equatable, Sendable {
    public enum Command: String, Codable, Sendable {
        case setLanguage, setQuality, setCacheSize, setDownloadFileName
    }
    public let command: Command
    public let stringValue: String

    public init(command: Command, stringValue: String) {
        self.command = command
        self.stringValue = stringValue
    }
}

public struct ReactNativeRouteRequest: Codable, Equatable, Sendable {
    public let route: String
    public let context: JSONValue
    public let focusReturnID: String?

    public init(route: String, context: JSONValue = .null, focusReturnID: String? = nil) {
        self.route = route
        self.context = context
        self.focusReturnID = focusReturnID
    }
}
