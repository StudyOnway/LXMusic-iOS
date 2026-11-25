import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum MusicLibraryAudio {
    enum Format: String, Codable { case mp3, aac, m4a, flac, wav, aiff, caf, ogg, amr }

    struct File: Codable, Sendable {
        let id: UUID
        let format: Format
        // Present only for template-named downloads; older manifests decode as nil and
        // keep the UUID name, so no migration is needed.
        var customName: String?
        var name: String { customName ?? "\(id.uuidString).\(format.rawValue)" }
    }

    // Builds a download file name from the user's template. Mirrors upstream
    // lx-music-mobile `formatMusicName` (src/utils/tools.ts): the first "歌手" occurrence
    // becomes the artist, then the first "歌名" occurrence in the result becomes the title.
    // Illegal filename characters become "_"; leading/trailing whitespace and dots are
    // trimmed; the base is capped at 120 characters. Returns nil when nothing usable
    // remains, so callers can fall back to the UUID name. The stored suffix always comes
    // from sniffing (stageFile), so no extension parameter here.
    static func templateFileName(template: String, title: String, artist: String) -> String? {
        func replaceFirst(_ text: String, _ target: String, _ replacement: String) -> String {
            guard let range = text.range(of: target) else { return text }
            return text.replacingCharacters(in: range, with: replacement)
        }
        var name = replaceFirst(template, "歌手", artist)
        name = replaceFirst(name, "歌名", title)
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        name = String(name.unicodeScalars.map { forbidden.contains($0) ? "_" : Character($0) })
        if name.count > 120 { name = String(name.prefix(120)) }
        name = name.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
        guard !name.isEmpty else { return nil }
        return name
    }

    // Copy provider-owned documents under coordinated, scoped access. Downloads
    // already belong to URLSession and can move directly from its temporary file.
    static func stage(_ source: URL, in directory: URL, response: HTTPURLResponse?, preferredName: String? = nil) async throws -> File {
        try Task.checkCancellation()
        #if canImport(Darwin)
        if response == nil {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            var error: NSError?
            var result: Result<File, Error>?
            NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &error) { readable in
                result = Result { try stageFile(readable, in: directory, response: nil, preferredName: preferredName) }
            }
            if let result { return try result.get() }
            throw error ?? CocoaError(.fileReadUnknown) as NSError
        }
        #endif
        return try stageFile(source, in: directory, response: response, preferredName: preferredName)
    }

    private static func stageFile(_ source: URL, in directory: URL, response: HTTPURLResponse?, preferredName: String?) throws -> File {
        let file = try prepareFile(source, in: directory, response: response, preferredName: preferredName)
        let destination = directory.appendingPathComponent(file.name)
        let fm = FileManager.default
        do {
            if response == nil {
                try fm.copyItem(at: source, to: destination)
            } else {
                try fm.moveItem(at: source, to: destination)
            }
            return file
        } catch {
            try? fm.removeItem(at: destination)
            throw error
        }
    }

    static func prepareFile(_ source: URL, in directory: URL, response: HTTPURLResponse? = nil, preferredName: String? = nil) throws -> File {
        let metadata = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard metadata.isRegularFile == true, let size = metadata.fileSize, size > 0 else {
            throw MusicLibraryError.invalidAudio
        }
        if let response, response.expectedContentLength >= 0,
           response.value(forHTTPHeaderField: "Content-Encoding") == nil,
           Int64(size) != response.expectedContentLength { throw MusicLibraryError.incompleteDownload }

        let detected = try readFormat(source)
        // Magic-byte sniffing plus the size checks above are the audio validation.
        // AVPlayer plays mp3/aac/m4a/flac/wav/aiff/caf natively, so the original
        // container is stored as-is; AVAudioFile deliberately is not used here — it
        // cannot open FLAC on device, which rejected every flac download/import.
        guard [.mp3, .aac, .m4a, .flac, .wav, .aiff, .caf].contains(detected) else {
            throw MusicLibraryError.invalidAudio
        }
        // The stored suffix always comes from the sniffed format, never from the template.
        let customName = preferredName.map {
            $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
        }.flatMap { $0.isEmpty ? nil : "\($0).\(detected.rawValue)" }
        var file = File(id: UUID(), format: detected, customName: customName)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(file.name)
        if fm.fileExists(atPath: destination.path) {
            // The old file of a replaced song (or a twin-template song) still occupies the
            // name; keep both copies alive by falling back to the unique UUID name.
            file.customName = nil
        }
        return file
    }

    private static func readFormat(_ source: URL) throws -> Format {
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        return try format(of: handle.read(upToCount: 16) ?? Data())
    }

    // A resolver may return an extensionless URL or an HTML error with HTTP 200.
    // Derive the stored suffix from the audio itself, never from a remote path.
    private static func format(of header: Data) throws -> Format {
        guard header.count >= 12 else { throw MusicLibraryError.invalidAudio }
        if header.starts(with: "RIFF".utf8), header.dropFirst(8).starts(with: "WAVE".utf8) { return .wav }
        if header.starts(with: "fLaC".utf8) { return .flac }
        if header.dropFirst(4).starts(with: "ftyp".utf8) { return .m4a }
        if header.starts(with: "ID3".utf8) { return .mp3 }
        if header[0] == 0xff, header[1] & 0xf6 == 0xf0 { return .aac }
        if header[0] == 0xff, header[1] & 0xe0 == 0xe0 { return .mp3 }
        if header.starts(with: "FORM".utf8), header.dropFirst(8).starts(with: "AIF".utf8) { return .aiff }
        if header.starts(with: "caff".utf8) { return .caf }
        if header.starts(with: "OggS".utf8) { return .ogg }
        if header.starts(with: "#!AMR".utf8) { return .amr }
        throw MusicLibraryError.invalidAudio
    }
}
