import Foundation
#if canImport(Combine)
import Combine
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct MusicLibraryPlaylist: Identifiable, Codable {
    let id: UUID
    let name: String
    var songs: [CatalogItem]
}

/// UI snapshots contain paths only; checking files belongs outside view evaluation.
struct MusicLibraryFileLocations: Hashable, Sendable {
    let audio: URL
    let artwork: URL?

    static func availableAudio(in locations: [String: Self]) -> Set<String> {
        var available = Set<String>()
        for (id, files) in locations {
            guard !Task.isCancelled else { break }
            if (try? files.audio.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { available.insert(id) }
        }
        return available
    }
}

enum MusicLibraryError: LocalizedError {
    case notSong, invalidURL, invalidAudio, incompleteDownload, http(Int), unreadableIndex, changedIndex
    case emptyName, duplicateName, missingPlaylist, missingAlbum

    var errorDescription: String? {
        switch self {
        case .notSong: "请选择一首歌曲。"
        case .invalidURL: "音频地址无效。"
        case .invalidAudio: "文件为空、已损坏或不是支持的音频。"
        case .incompleteDownload: "音频添加不完整，请重试。"
        case .http(let code): "音频添加失败（HTTP \(code)）。"
        case .unreadableIndex: "无法读取资料库。为保护已有歌曲，本次未做更改。"
        case .changedIndex: "资料库已在其他位置更改。请重新读取资料库后再试。"
        case .emptyName: "请输入歌单名称。"
        case .duplicateName: "已有同名歌单。"
        case .missingPlaylist: "找不到这个歌单。"
        case .missingAlbum: "找不到这张专辑。"
        }
    }
}

@available(iOS 15, *)
@MainActor
final class MusicLibraryStore {
    private struct Entry: Codable {
        enum Origin: String, Codable { case download, imported }
        let origin: Origin
        let item: CatalogItem
        let file: MusicLibraryAudio.File
        // 下载附加媒体（T7）：Covers/Lyrics 目录下的相对文件名。旧清单缺这两个字段，
        // 可选解码为 nil（无文件）；编码时 nil 字段整体省略，清单保持紧凑。
        var artworkFile: String?
        var lyricFile: String?
        var quality: String?
    }

    private struct Index: Codable {
        var entries: [Entry] = []
        var playlists: [MusicLibraryPlaylist] = []
        // 专辑记录（T10）。旧清单没有 albums 字段，解码时按空处理，向后兼容。
        var albums: [MusicAlbumRecord] = []

        init() {}  // 自定义 init(from:) 会抑制 memberwise init，这里显式保留。
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            entries = try container.decodeIfPresent([Entry].self, forKey: .entries) ?? []
            playlists = try container.decodeIfPresent([MusicLibraryPlaylist].self, forKey: .playlists) ?? []
            albums = try container.decodeIfPresent([MusicAlbumRecord].self, forKey: .albums) ?? []
        }
    }

    #if canImport(Combine)
    @Published
    #endif
    private var index = Index()
    #if canImport(Combine)
    @Published
    #endif
    private(set) var loadError: String?

    var downloaded: [CatalogItem] { index.entries.filter { $0.origin == .download }.map(\.item) }
    var imported: [CatalogItem] { index.entries.filter { $0.origin == .imported }.map(\.item) }
    var playlists: [MusicLibraryPlaylist] { index.playlists }
    func contains(_ item: CatalogItem) -> Bool { index.entries.contains { $0.item.id == item.id } }
    var fileLocations: [String: MusicLibraryFileLocations] {
        Dictionary(index.entries.map { entry in
            (entry.item.id, MusicLibraryFileLocations(
                audio: media.appendingPathComponent(entry.file.name),
                artwork: entry.artworkFile.map { covers.appendingPathComponent($0) }))
        }, uniquingKeysWith: { first, _ in first })
    }

    typealias Fetch = @Sendable (URL) async throws -> (URL, URLResponse)
    private let directory: URL
    private let fetch: Fetch?
    private let importMove: MusicAudioImport.Move
    private var importsInProgress = [URL: Task<MusicAudioImportResult, Error>]()
    private var lastRead: Data?
    private var media: URL { directory.appendingPathComponent("Audio", isDirectory: true) }
    private var manifest: URL { directory.appendingPathComponent("library-v1.json") }

    convenience init() {
        // UIFileSharingEnabled + LSSupportsOpeningDocumentsInPlace only expose Documents,
        // so the media root lives there (…/Documents/LXMusicMedia) and shows up in the Files App.
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let root = documents.appendingPathComponent("LXMusicMedia", isDirectory: true)
        let legacy = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MusicLibrary", isDirectory: true)
        Self.migrateLegacyDirectory(from: legacy, to: root)
        self.init(directory: root)
    }

    // One-time move of the pre-Files-App library (manifest and Audio/ together, so the
    // relative layout stays identical). Idempotent: a missing legacy root is a no-op; when
    // the destination already exists (half-finished earlier run) existing names win and
    // stragglers merge in, and the legacy root is only deleted once fully drained. Any
    // failure keeps the legacy root untouched; manifest entries whose files did not make
    // it remain manageable through the existing missing-file tolerance (re-downloadable).
    static func migrateLegacyDirectory(from legacy: URL, to root: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: legacy.path) else { return }
        if !fm.fileExists(atPath: root.path) {
            try? fm.moveItem(at: legacy, to: root)
            return
        }
        let children = (try? fm.contentsOfDirectory(at: legacy, includingPropertiesForKeys: nil)) ?? []
        for child in children {
            let target = root.appendingPathComponent(child.lastPathComponent)
            if !fm.fileExists(atPath: target.path) { try? fm.moveItem(at: child, to: target) }
        }
        if (try? fm.contentsOfDirectory(at: legacy, includingPropertiesForKeys: nil))?.isEmpty == true {
            try? fm.removeItem(at: legacy)
        }
    }

    init(directory: URL, fetch: Fetch? = nil,
         importMove: @escaping MusicAudioImport.Move = MusicAudioImport.moveFile) {
        self.directory = directory
        self.fetch = fetch
        self.importMove = importMove
        reload()
    }

    func reload() {
        do {
            let data = try readManifest()
            index = try data.map { try JSONDecoder().decode(Index.self, from: $0) } ?? Index()
            lastRead = data
            loadError = nil
        } catch {
            loadError = MusicLibraryError.unreadableIndex.localizedDescription
        }
    }

    private func readManifest() throws -> Data? {
        do { return try Data(contentsOf: manifest) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    func localURL(for item: CatalogItem, quality: String? = nil) -> URL? {
        guard let entry = index.entries.first(where: { $0.item.id == item.id }) else { return nil }
        if let quality, entry.origin == .download, entry.quality != quality { return nil }
        let url = media.appendingPathComponent(entry.file.name)
        return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true ? url : nil
    }

    func downloadedQuality(for item: CatalogItem) -> String? {
        index.entries.first { $0.item.id == item.id }?.quality
    }

    func audioLocation(for item: CatalogItem) -> URL? {
        index.entries.first { $0.item.id == item.id }.map { media.appendingPathComponent($0.file.name) }
    }

    func downloadTitle(for item: CatalogItem, quality: String, fileAvailable: Bool? = nil) -> String? {
        guard item.kind == .song, !item.key.hasPrefix("local:") else { return nil }
        guard contains(item) else { return "添加到资料库" }
        guard fileAvailable ?? (localURL(for: item) != nil) else { return "重新添加" }
        guard let stored = downloadedQuality(for: item),
              let old = MusicQuality.values.firstIndex(of: stored),
              let requested = MusicQuality.values.firstIndex(of: quality), requested > old else { return nil }
        return "升级音质"
    }

    func download(_ item: CatalogItem, from url: URL, quality: String? = nil,
                  progress: MusicDownloadManager.Progress? = nil) async throws {
        try requireWritable()
        guard item.kind == .song, !item.key.hasPrefix("local:") else { throw MusicLibraryError.notSong }
        if url.isFileURL {
            guard AppleMusicPlayback.contains(url) else { throw MusicLibraryError.invalidURL }
            let preferredName = MusicLibraryAudio.templateFileName(
                template: MusicPreferences.downloadFileNameTemplate(), title: item.title, artist: item.subtitle)
            let file = try await MusicLibraryAudio.stage(url, in: media, response: nil, preferredName: preferredName)
            try install(Entry(origin: .download, item: item, file: file,
                              quality: quality.flatMap { MusicQuality.values.contains($0) ? $0 : nil }))
            return
        }
        guard ["https", "http"].contains(url.scheme?.lowercased()), url.host != nil else {
            throw MusicLibraryError.invalidURL
        }
        let fetched: (URL, URLResponse)
        do {
            if let fetch { fetched = try await fetch(url) }
            else { fetched = try await MusicAudioDownload.fetch(url, progress: progress) }
        }
        catch { throw MusicPlaybackFailure.stage("音频\(DownloadCopyMap.pairs["下载失败"] ?? "添加失败")", error) }
        let (temporary, response) = fetched
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse else { throw MusicLibraryError.invalidURL }
        guard http.statusCode == 200 else { throw MusicLibraryError.http(http.statusCode) }
        let preferredName = MusicLibraryAudio.templateFileName(
            template: MusicPreferences.downloadFileNameTemplate(),
            title: item.title, artist: item.subtitle)
        let file = try await MusicLibraryAudio.stage(temporary, in: media, response: http, preferredName: preferredName)
        try install(Entry(origin: .download, item: item, file: file,
                          quality: quality.flatMap { MusicQuality.values.contains($0) ? $0 : nil }))
    }

    @discardableResult
    func importFile(_ url: URL) async throws -> CatalogItem {
        try await importAudio(url).item
    }

    func importAudio(_ url: URL) async throws -> MusicAudioImportResult {
        try requireWritable()
        guard url.isFileURL else { throw MusicLibraryError.invalidURL }
        let key = url.standardizedFileURL.resolvingSymlinksInPath()
        if let existing = importsInProgress[key] { return try await existing.value }
        // The library owns this transaction; closing its result sheet must not abandon moved audio.
        let operation = Task { try await performImport(url) }
        importsInProgress[key] = operation
        defer { importsInProgress[key] = nil }
        return try await operation.value
    }

    private func performImport(_ url: URL) async throws -> MusicAudioImportResult {
        #if canImport(Darwin)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        #endif
        let source = url.standardizedFileURL.resolvingSymlinksInPath()
        if let existing = index.entries.first(where: {
            media.appendingPathComponent($0.file.name).standardizedFileURL.resolvingSymlinksInPath() == source
        }) {
            guard (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                throw MusicLibraryError.invalidAudio
            }
            return MusicAudioImportResult(item: existing.item, disposition: .existing)
        }
        let directory = media, move = importMove
        let staged = try await Task.detached(priority: .userInitiated) {
            try MusicAudioImport.stage(url, in: directory, move: move)
        }.value
        let item = CatalogItem(site: .kw, kind: .song, key: "local:\(staged.file.id.uuidString)",
                               title: url.deletingPathExtension().lastPathComponent)
        do {
            try Task.checkCancellation()
            try commit { $0.entries.insert(Entry(origin: .imported, item: item, file: staged.file), at: 0) }
        } catch {
            try await Task.detached(priority: .userInitiated) {
                try MusicAudioImport.rollback(staged, move: move)
            }.value
            throw error
        }
        return MusicAudioImportResult(item: item, disposition: staged.moved ? .moved : .copied)
    }

    private func install(_ entry: Entry) throws {
        var entry = entry
        let destination = media.appendingPathComponent(entry.file.name)
        let old = index.entries.first { $0.item.id == entry.item.id }
        entry.artworkFile = old?.artworkFile
        entry.lyricFile = old?.lyricFile
        do {
            try Task.checkCancellation()
            try commit { next in
                next.entries.removeAll { $0.item.id == entry.item.id }
                next.entries.insert(entry, at: 0)
                for i in next.albums.indices {
                    for j in next.albums[i].tracks.indices where next.albums[i].tracks[j].id == entry.item.id {
                        next.albums[i].tracks[j].state = .downloaded
                    }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        // The old audio must stay playable until its replacement's index is durable.
        if let old, old.file.name != entry.file.name, !index.entries.contains(where: { $0.file.name == old.file.name }) {
            try? FileManager.default.removeItem(at: media.appendingPathComponent(old.file.name))
        }
    }

    @discardableResult
    func createPlaylist(named name: String, adding item: CatalogItem? = nil) throws -> UUID {
        try createPlaylist(named: name, adding: item.map { [$0] } ?? [])
    }

    /// Commit a complete imported playlist once, so a failed write cannot leave a partial playlist.
    /// 在线歌单导入副本（T7/FR-028）传 allowDuplicateName: true：重复导入生成新副本，不合并；
    /// 手工新建仍保持重名拒绝语义。
    @discardableResult
    func createPlaylist(named name: String, adding items: [CatalogItem], allowDuplicateName: Bool = false) throws -> UUID {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw MusicLibraryError.emptyName }
        guard allowDuplicateName || !playlists.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw MusicLibraryError.duplicateName
        }
        guard items.allSatisfy({ $0.kind == .song }) else { throw MusicLibraryError.notSong }
        var seen = Set<String>()
        let songs = items.filter { seen.insert($0.id).inserted }
        let playlist = MusicLibraryPlaylist(id: UUID(), name: name, songs: songs)
        try commit { $0.playlists.append(playlist) }
        return playlist.id
    }

    func add(_ item: CatalogItem, to playlist: UUID) throws {
        guard item.kind == .song else { throw MusicLibraryError.notSong }
        let i = try playlistIndex(playlist)
        guard !playlists[i].songs.contains(where: { $0.id == item.id }) else { return }
        try commit { $0.playlists[i].songs.append(item) }
    }

    func remove(_ item: CatalogItem, from playlist: UUID) throws {
        let i = try playlistIndex(playlist)
        try commit { $0.playlists[i].songs.removeAll { $0.id == item.id } }
    }

    func deletePlaylist(_ id: UUID) throws {
        let i = try playlistIndex(id)
        try commit { $0.playlists.remove(at: i) }
    }

    private func playlistIndex(_ id: UUID) throws -> Int {
        guard let i = playlists.firstIndex(where: { $0.id == id }) else { throw MusicLibraryError.missingPlaylist }
        return i
    }

    // MARK: 专辑记录

    // Album tracks and single downloads share the manifest and completion state.

    var albumRecords: [MusicAlbumRecord] { index.albums }

    func albumRecord(id: String) -> MusicAlbumRecord? {
        index.albums.first { $0.id == id }
    }

    func upsertAlbum(_ record: MusicAlbumRecord) throws {
        try commit { next in
            next.albums.removeAll { $0.id == record.id }
            next.albums.append(record)
        }
    }

    func setAlbumTrackState(albumID: String, itemID: String, state: MusicAlbumTrackState) throws {
        guard let album = albumRecord(id: albumID), album.tracks.contains(where: { $0.item.id == itemID }) else {
            throw MusicLibraryError.missingAlbum
        }
        try commit { next in
            guard let i = next.albums.firstIndex(where: { $0.id == albumID }),
                  let j = next.albums[i].tracks.firstIndex(where: { $0.item.id == itemID }) else { return }
            next.albums[i].tracks[j].state = state
        }
    }

    func setAlbumTrackStates(itemID: String, state: MusicAlbumTrackState) throws {
        guard index.albums.contains(where: { $0.tracks.contains { $0.id == itemID && $0.state != state } }) else { return }
        try commit { next in
            for i in next.albums.indices {
                for j in next.albums[i].tracks.indices where next.albums[i].tracks[j].id == itemID {
                    next.albums[i].tracks[j].state = state
                }
            }
        }
    }

    func reconcileAlbumFiles() async throws {
        let revision = lastRead
        let locations = fileLocations
        let scan = Task.detached(priority: .utility) {
            MusicLibraryFileLocations.availableAudio(in: locations)
        }
        let available = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
        try Task.checkCancellation()
        guard revision == lastRead else { return }
        var albums = index.albums
        for i in albums.indices {
            for j in albums[i].tracks.indices {
                if available.contains(albums[i].tracks[j].id) { albums[i].tracks[j].state = .downloaded }
                else if albums[i].tracks[j].state == .downloaded { albums[i].tracks[j].state = .pending }
            }
        }
        guard albums != index.albums else { return }
        try commit { $0.albums = albums }
    }

    func setAlbumCover(albumID: String, file: String?) throws {
        guard albumRecord(id: albumID) != nil else { throw MusicLibraryError.missingAlbum }
        try commit { next in
            if let i = next.albums.firstIndex(where: { $0.id == albumID }) { next.albums[i].coverFile = file }
        }
    }

    /// 整张移除：级联删除专辑曲目的资料库条目与音频文件（「已下载」列表随之同步）、
    /// 曲目随下载持久化的封面/歌词文件（T7），并移除专辑记录。与 install 一样，提交
    /// 成功后才删文件；条目已丢失的曲目直接跳过。
    func removeSong(_ item: CatalogItem) throws {
        try removeMedia(itemIDs: [item.id])
    }

    func removeAlbum(id: String) throws {
        guard let record = albumRecord(id: id) else { throw MusicLibraryError.missingAlbum }
        try removeMedia(itemIDs: Set(record.tracks.map(\.id)), albumID: id)
        if let cover = record.coverFile {
            try? FileManager.default.removeItem(at: covers.appendingPathComponent(cover))
        }
    }

    private func removeMedia(itemIDs: Set<String>, albumID: String? = nil) throws {
        let removed = index.entries.filter { itemIDs.contains($0.item.id) }
        let removedMedia = removed.flatMap { [artworkLocation(for: $0.item), lyricLocation(for: $0.item)] }
        try commit { next in
            next.entries.removeAll { itemIDs.contains($0.item.id) }
            next.albums.removeAll { $0.id == albumID }
            for i in next.albums.indices {
                for j in next.albums[i].tracks.indices where itemIDs.contains(next.albums[i].tracks[j].id) {
                    next.albums[i].tracks[j].state = .pending
                }
            }
            // 本地文件移除后没有在线回退；同步清理失效歌单引用。
            for i in next.playlists.indices {
                next.playlists[i].songs.removeAll { itemIDs.contains($0.id) && $0.key.hasPrefix("local:") }
            }
        }
        let kept = Set(index.entries.map(\.file.id))
        for entry in removed where !kept.contains(entry.file.id) {
            try? FileManager.default.removeItem(at: media.appendingPathComponent(entry.file.name))
        }
        for url in removedMedia.compactMap({ $0 }) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: 下载附加媒体（T7：封面/歌词随下载持久化）

    // 与音频同住 LXMusicMedia 根目录：Covers/、Lyrics/ 子目录，文件名由 MusicLibraryMedia
    // 从 item.id 推导（完整文件名含扩展名记入条目字段），读取端无需查库即可对齐。
    private var covers: URL { directory.appendingPathComponent(MusicLibraryMedia.coversDirectory, isDirectory: true) }
    private var lyrics: URL { directory.appendingPathComponent(MusicLibraryMedia.lyricsDirectory, isDirectory: true) }

    /// 封面数据落盘（Covers/）并记入条目 artworkFile；入参不合法或写盘失败静默返回，
    /// 条目提交失败也只丢记录不回滚文件（尽力而为，绝不影响已完成的音频下载）。
    func persistArtwork(for item: CatalogItem, data: Data, fileExtension: String) {
        guard !item.key.hasPrefix("local:"), !data.isEmpty,
              !fileExtension.isEmpty, !fileExtension.contains("."), !fileExtension.contains("/") else { return }
        let name = MusicLibraryMedia.artworkName(for: item, fileExtension: fileExtension)
        do {
            try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
            try data.write(to: covers.appendingPathComponent(name), options: .atomic)
        } catch { return }
        try? commit { next in
            if let i = next.entries.firstIndex(where: { $0.item.id == item.id }) { next.entries[i].artworkFile = name }
        }
    }

    /// 自动下载附属歌词仍采用尽力保存；用户主动下载走抛错版本。
    func persistLyrics(for item: CatalogItem, text: String) {
        guard !item.key.hasPrefix("local:") else { return }
        _ = try? saveLyrics(for: item, text: text)
    }

    /// 原始 LRC 原样落盘；仅关联已有条目，失败恢复此前文件。
    @discardableResult
    func saveLyrics(for item: CatalogItem, text: String) throws -> URL {
        guard item.kind == .song else { throw MusicLibraryError.notSong }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BuiltinLyricsError.noLyrics
        }
        try requireWritable()
        let name = MusicLibraryMedia.lyricName(for: item)
        let url = lyrics.appendingPathComponent(name)
        let previous = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
        try FileManager.default.createDirectory(at: lyrics, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .atomic)
        do {
            if contains(item) {
                try commit { next in
                    if let i = next.entries.firstIndex(where: { $0.item.id == item.id }) { next.entries[i].lyricFile = name }
                }
            }
        } catch {
            if let previous { try previous.write(to: url, options: .atomic) }
            else { try FileManager.default.removeItem(at: url) }
            throw error
        }
        return url
    }

    /// 条目记录的本地封面位置；条目无记录或文件已丢失（被手动删除等）返回 nil，显示端
    /// 退回在线 URL，再退占位图。
    func artworkLocation(for item: CatalogItem) -> URL? {
        mediaLocation(\.artworkFile, in: covers, for: item)
    }

    /// 条目记录的本地歌词位置（T5 歌词优先级消费）；容错语义同 artworkLocation。
    func lyricLocation(for item: CatalogItem) -> URL? {
        mediaLocation(\.lyricFile, in: lyrics, for: item)
    }

    private func mediaLocation(_ field: (Entry) -> String?, in directory: URL, for item: CatalogItem) -> URL? {
        guard let entry = index.entries.first(where: { $0.item.id == item.id }),
              let file = field(entry) else { return nil }
        let url = directory.appendingPathComponent(file)
        return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true ? url : nil
    }

    private func requireWritable() throws {
        if loadError != nil { throw MusicLibraryError.unreadableIndex }
    }

    private func commit(_ change: (inout Index) -> Void) throws {
        try requireWritable()
        // Separate windows may have opened the same library before either made a change.
        guard try readManifest() == lastRead else {
            loadError = MusicLibraryError.changedIndex.localizedDescription
            throw MusicLibraryError.changedIndex
        }
        var next = index
        change(&next)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(next)
        try data.write(to: manifest, options: .atomic)
        lastRead = data
        index = next
    }
}

#if canImport(Combine)
@available(iOS 15, *)
extension MusicLibraryStore: ObservableObject {}
#endif
