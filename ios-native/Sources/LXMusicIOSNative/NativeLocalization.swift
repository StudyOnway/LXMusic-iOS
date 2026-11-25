import Foundation

public enum NativeLanguage: String, Codable, CaseIterable, Sendable {
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case english = "en"

    public static func resolve(_ identifier: String) -> NativeLanguage {
        let value = identifier.lowercased()
        if value.hasPrefix("zh-hant") || value.hasPrefix("zh-tw") || value.hasPrefix("zh-hk") {
            return .traditionalChinese
        }
        if value.hasPrefix("zh") { return .simplifiedChinese }
        return .english
    }
}

public enum NativeStringKey: String, CaseIterable, Sendable {
    case appTitle, nowPlaying, features, noTrack, chooseTrack, currentTrack
    case playbackProgress, noDuration, previous, play, pause, next, volume
    case searchMusic, searchPrompt, search, searching, searchResults, noResults, searchInstructions
    case settings, systemAccessibility
    case systemReduceMotion, enabled, disabled, serviceUnavailable, retry
    case queue, playbackSettings, playMode, playbackRate, queueEmpty, chooseSongFirst
    case currentPlaying, sequential, repeatOne, repeatAll, shuffle, clearQueue
    case stateStopped, statePaused, statePlaying, stateBuffering, stateFailed, album
    case searchSource, hotSearch, loadHotSearch, cancelSearch, nextPage, sourceManagement
    case active, customSource, builtInSource, domains, permissions, importSource, updateSource
    case deleteSource, enableSource, disableSource, sourceScript, importAction, updateAction
    case sourceRisk, sourceStatus, noSources, allSources
    case library, playlists, favorites, recent, newPlaylist, playlistName, createAction
    case renameAction, removeTrack, moreLibraryTools, emptyPlaylist, lyrics, noLyrics
    case showTranslation, showRomanization, lyricHint
    case deletePlaylist
    case favoriteAction, unfavoriteAction, saveAction
    case downloads, downloadAction, pauseAction, resumeAction, cancelAction, removeAction
    case downloadStateQueued, downloadStateCompleted, downloadStateCancelled
    case cache, clearCache, freeSpace, localMusic, importLocalMusic, sync, syncHost
    case authCode, connectAction, disconnectAction, backupRestore, quality, cacheSize
    case filenameFormat, syncDisabled, syncDisconnected, syncConnecting, syncConnected
    case syncConflict, syncFailed
    case language
    case errorUnavailable, errorVersion, errorInvalid, errorCancelled, errorTimeout
    case errorOffline, errorPermission, errorService, errorUnsupported
}

public struct NativeStrings: Sendable {
    public let language: NativeLanguage

    public init(language: NativeLanguage) { self.language = language }

    public subscript(_ key: NativeStringKey) -> String {
        Self.tables[language]?[key] ?? Self.tables[.english]?[key] ?? key.rawValue
    }

    public static func missingKeys(for language: NativeLanguage) -> [NativeStringKey] {
        NativeStringKey.allCases.filter { tables[language]?[$0] == nil }
    }

    private static let tables: [NativeLanguage: [NativeStringKey: String]] = [
        .simplifiedChinese: [
            .appTitle: "洛雪音乐", .nowPlaying: "正在播放", .features: "功能",
            .noTrack: "没有选择歌曲", .chooseTrack: "请从搜索中选择一首歌曲",
            .currentTrack: "当前歌曲", .playbackProgress: "播放进度", .noDuration: "暂无时长",
            .previous: "上一首", .play: "播放", .pause: "暂停", .next: "下一首", .volume: "音量",
            .searchMusic: "搜索音乐", .searchPrompt: "搜索歌曲、歌手或专辑", .search: "搜索",
            .searching: "正在搜索",
            .searchResults: "搜索结果", .noResults: "暂无结果", .searchInstructions: "输入关键词后执行搜索",
            .settings: "设置", .systemAccessibility: "系统辅助功能",
            .systemReduceMotion: "系统减少动态效果", .enabled: "已开启", .disabled: "未开启",
            .serviceUnavailable: "LX Music 服务尚未连接", .retry: "重试",
            .queue: "播放队列", .playbackSettings: "播放设置", .playMode: "播放模式",
            .playbackRate: "播放速度", .queueEmpty: "队列为空", .chooseSongFirst: "请先选择歌曲",
            .currentPlaying: "当前播放", .sequential: "顺序播放", .repeatOne: "单曲循环",
            .repeatAll: "列表循环", .shuffle: "随机播放", .clearQueue: "清空队列",
            .stateStopped: "已停止", .statePaused: "已暂停", .statePlaying: "播放中",
            .stateBuffering: "正在缓冲", .stateFailed: "播放失败", .album: "专辑",
            .searchSource: "搜索来源", .hotSearch: "热搜", .loadHotSearch: "加载热搜",
            .cancelSearch: "取消搜索", .nextPage: "加载下一页", .sourceManagement: "音源管理",
            .active: "当前使用", .customSource: "自定义源", .builtInSource: "内置搜索源",
            .domains: "网络域名", .permissions: "权限", .importSource: "导入自定义源",
            .updateSource: "更新来源", .deleteSource: "删除来源", .enableSource: "启用来源",
            .disableSource: "停用来源", .sourceScript: "来源脚本", .importAction: "导入",
            .updateAction: "更新", .sourceRisk: "仅导入你信任并有权使用的来源脚本",
            .sourceStatus: "来源状态", .noSources: "没有可用来源",
            .allSources: "全部",
            .library: "音乐库", .playlists: "歌单", .favorites: "收藏", .recent: "最近播放",
            .newPlaylist: "新建歌单", .playlistName: "歌单名称", .createAction: "创建",
            .renameAction: "重命名", .removeTrack: "移除歌曲", .moreLibraryTools: "更多导入与导出工具",
            .emptyPlaylist: "歌单为空", .lyrics: "歌词", .noLyrics: "暂无歌词",
            .showTranslation: "显示翻译", .showRomanization: "显示罗马音",
            .lyricHint: "双击歌词行跳转播放位置",
            .deletePlaylist: "删除歌单",
            .favoriteAction: "收藏", .unfavoriteAction: "取消收藏", .saveAction: "保存",
            .downloads: "下载", .downloadAction: "下载", .pauseAction: "暂停", .resumeAction: "继续",
            .cancelAction: "取消", .removeAction: "移除", .cache: "缓存", .clearCache: "清除缓存",
            .downloadStateQueued: "排队中", .downloadStateCompleted: "已完成", .downloadStateCancelled: "已取消",
            .freeSpace: "可用空间", .localMusic: "本地音乐", .importLocalMusic: "导入本地音乐",
            .sync: "同步", .syncHost: "同步地址", .authCode: "连接码", .connectAction: "连接",
            .disconnectAction: "断开连接", .backupRestore: "备份与恢复", .quality: "音质",
            .cacheSize: "缓存大小（MB）", .filenameFormat: "下载文件名", .syncDisabled: "已停用",
            .syncDisconnected: "未连接", .syncConnecting: "正在连接", .syncConnected: "已连接",
            .syncConflict: "需要处理冲突", .syncFailed: "同步失败",
            .language: "语言",
            .errorUnavailable: "服务暂时不可用", .errorVersion: "服务版本不兼容",
            .errorInvalid: "请求无效", .errorCancelled: "操作已取消", .errorTimeout: "操作超时",
            .errorOffline: "当前没有网络连接", .errorPermission: "没有执行此操作的权限",
            .errorService: "服务操作失败", .errorUnsupported: "iOS 暂不支持此操作",
        ],
        .traditionalChinese: [
            .appTitle: "洛雪音樂", .nowPlaying: "正在播放", .features: "功能",
            .noTrack: "尚未選擇歌曲", .chooseTrack: "請從搜尋中選擇一首歌曲",
            .currentTrack: "目前歌曲", .playbackProgress: "播放進度", .noDuration: "暫無時長",
            .previous: "上一首", .play: "播放", .pause: "暫停", .next: "下一首", .volume: "音量",
            .searchMusic: "搜尋音樂", .searchPrompt: "搜尋歌曲、歌手或專輯", .search: "搜尋",
            .searching: "正在搜尋",
            .searchResults: "搜尋結果", .noResults: "暫無結果", .searchInstructions: "輸入關鍵字後執行搜尋",
            .settings: "設定", .systemAccessibility: "系統輔助功能",
            .systemReduceMotion: "系統減少動態效果", .enabled: "已開啟", .disabled: "未開啟",
            .serviceUnavailable: "LX Music 服務尚未連線", .retry: "重試",
            .queue: "播放佇列", .playbackSettings: "播放設定", .playMode: "播放模式",
            .playbackRate: "播放速度", .queueEmpty: "佇列為空", .chooseSongFirst: "請先選擇歌曲",
            .currentPlaying: "目前播放", .sequential: "順序播放", .repeatOne: "單曲循環",
            .repeatAll: "列表循環", .shuffle: "隨機播放", .clearQueue: "清空佇列",
            .stateStopped: "已停止", .statePaused: "已暫停", .statePlaying: "播放中",
            .stateBuffering: "正在緩衝", .stateFailed: "播放失敗", .album: "專輯",
            .searchSource: "搜尋來源", .hotSearch: "熱門搜尋", .loadHotSearch: "載入熱門搜尋",
            .cancelSearch: "取消搜尋", .nextPage: "載入下一頁", .sourceManagement: "音源管理",
            .active: "目前使用", .customSource: "自訂來源", .builtInSource: "內建搜尋來源",
            .domains: "網路網域", .permissions: "權限", .importSource: "匯入自訂來源",
            .updateSource: "更新來源", .deleteSource: "刪除來源", .enableSource: "啟用來源",
            .disableSource: "停用來源", .sourceScript: "來源腳本", .importAction: "匯入",
            .updateAction: "更新", .sourceRisk: "只匯入你信任且有權使用的來源腳本",
            .sourceStatus: "來源狀態", .noSources: "沒有可用來源",
            .allSources: "全部",
            .library: "音樂庫", .playlists: "歌單", .favorites: "收藏", .recent: "最近播放",
            .newPlaylist: "新增歌單", .playlistName: "歌單名稱", .createAction: "建立",
            .renameAction: "重新命名", .removeTrack: "移除歌曲", .moreLibraryTools: "更多匯入與匯出工具",
            .emptyPlaylist: "歌單為空", .lyrics: "歌詞", .noLyrics: "暫無歌詞",
            .showTranslation: "顯示翻譯", .showRomanization: "顯示羅馬音",
            .lyricHint: "點兩下歌詞行跳到播放位置",
            .deletePlaylist: "刪除歌單",
            .favoriteAction: "收藏", .unfavoriteAction: "取消收藏", .saveAction: "儲存",
            .downloads: "下載", .downloadAction: "下載", .pauseAction: "暫停", .resumeAction: "繼續",
            .cancelAction: "取消", .removeAction: "移除", .cache: "快取", .clearCache: "清除快取",
            .downloadStateQueued: "排隊中", .downloadStateCompleted: "已完成", .downloadStateCancelled: "已取消",
            .freeSpace: "可用空間", .localMusic: "本機音樂", .importLocalMusic: "匯入本機音樂",
            .sync: "同步", .syncHost: "同步位址", .authCode: "連線碼", .connectAction: "連線",
            .disconnectAction: "中斷連線", .backupRestore: "備份與還原", .quality: "音質",
            .cacheSize: "快取大小（MB）", .filenameFormat: "下載檔名", .syncDisabled: "已停用",
            .syncDisconnected: "未連線", .syncConnecting: "正在連線", .syncConnected: "已連線",
            .syncConflict: "需要處理衝突", .syncFailed: "同步失敗",
            .language: "語言",
            .errorUnavailable: "服務暫時無法使用", .errorVersion: "服務版本不相容",
            .errorInvalid: "請求無效", .errorCancelled: "操作已取消", .errorTimeout: "操作逾時",
            .errorOffline: "目前沒有網路連線", .errorPermission: "沒有執行此操作的權限",
            .errorService: "服務操作失敗", .errorUnsupported: "iOS 暫不支援此操作",
        ],
        .english: [
            .appTitle: "LX Music", .nowPlaying: "Now Playing", .features: "Features",
            .noTrack: "No song selected", .chooseTrack: "Choose a song from Search",
            .currentTrack: "Current song", .playbackProgress: "Playback progress", .noDuration: "Duration unavailable",
            .previous: "Previous", .play: "Play", .pause: "Pause", .next: "Next", .volume: "Volume",
            .searchMusic: "Search Music", .searchPrompt: "Search songs, artists, or albums", .search: "Search",
            .searching: "Searching…",
            .searchResults: "Search Results", .noResults: "No Results", .searchInstructions: "Enter keywords and start a search",
            .settings: "Settings", .systemAccessibility: "System Accessibility",
            .systemReduceMotion: "Reduce Motion", .enabled: "On", .disabled: "Off",
            .serviceUnavailable: "LX Music services are not connected", .retry: "Retry",
            .queue: "Playback Queue", .playbackSettings: "Playback Settings", .playMode: "Play Mode",
            .playbackRate: "Playback Speed", .queueEmpty: "Queue Is Empty", .chooseSongFirst: "Choose a song first",
            .currentPlaying: "Currently Playing", .sequential: "Play in Order", .repeatOne: "Repeat One",
            .repeatAll: "Repeat All", .shuffle: "Shuffle", .clearQueue: "Clear Queue",
            .stateStopped: "Stopped", .statePaused: "Paused", .statePlaying: "Playing",
            .stateBuffering: "Buffering", .stateFailed: "Playback Failed", .album: "Album",
            .searchSource: "Search Source", .hotSearch: "Trending Searches", .loadHotSearch: "Load Trending Searches",
            .cancelSearch: "Cancel Search", .nextPage: "Load Next Page", .sourceManagement: "Source Management",
            .active: "Active", .customSource: "Custom Source", .builtInSource: "Built-in Search Source",
            .domains: "Network Domains", .permissions: "Permissions", .importSource: "Import Custom Source",
            .updateSource: "Update Source", .deleteSource: "Delete Source", .enableSource: "Enable Source",
            .disableSource: "Disable Source", .sourceScript: "Source Script", .importAction: "Import",
            .updateAction: "Update", .sourceRisk: "Only import source scripts you trust and are authorized to use",
            .sourceStatus: "Source Status", .noSources: "No Sources Available",
            .allSources: "All",
            .library: "Library", .playlists: "Playlists", .favorites: "Favorites", .recent: "Recently Played",
            .newPlaylist: "New Playlist", .playlistName: "Playlist Name", .createAction: "Create",
            .renameAction: "Rename", .removeTrack: "Remove Track", .moreLibraryTools: "More Import and Export Tools",
            .emptyPlaylist: "Playlist Is Empty", .lyrics: "Lyrics", .noLyrics: "No Lyrics Available",
            .showTranslation: "Show Translation", .showRomanization: "Show Romanization",
            .lyricHint: "Double-tap a lyric line to seek",
            .deletePlaylist: "Delete Playlist",
            .favoriteAction: "Add to Favorites", .unfavoriteAction: "Remove from Favorites", .saveAction: "Save",
            .downloads: "Downloads", .downloadAction: "Download", .pauseAction: "Pause", .resumeAction: "Resume",
            .cancelAction: "Cancel", .removeAction: "Remove", .cache: "Cache", .clearCache: "Clear Cache",
            .downloadStateQueued: "Queued", .downloadStateCompleted: "Completed", .downloadStateCancelled: "Cancelled",
            .freeSpace: "Free Space", .localMusic: "Local Music", .importLocalMusic: "Import Local Music",
            .sync: "Sync", .syncHost: "Sync Address", .authCode: "Connection Code", .connectAction: "Connect",
            .disconnectAction: "Disconnect", .backupRestore: "Backup and Restore", .quality: "Quality",
            .cacheSize: "Cache Size (MB)", .filenameFormat: "Download Filename", .syncDisabled: "Disabled",
            .syncDisconnected: "Disconnected", .syncConnecting: "Connecting", .syncConnected: "Connected",
            .syncConflict: "Conflict Requires Action", .syncFailed: "Sync Failed",
            .language: "Language",
            .errorUnavailable: "Service Unavailable", .errorVersion: "Incompatible Service Version",
            .errorInvalid: "Invalid Request", .errorCancelled: "Operation Cancelled", .errorTimeout: "Operation Timed Out",
            .errorOffline: "No Network Connection", .errorPermission: "Permission Denied",
            .errorService: "Service Operation Failed", .errorUnsupported: "This Operation Is Unavailable on iOS",
        ],
    ]
}
