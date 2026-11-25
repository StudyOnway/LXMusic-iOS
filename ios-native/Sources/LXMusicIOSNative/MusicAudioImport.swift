import Foundation

struct MusicAudioImportRecoveryError: LocalizedError {
    let recoveryURL: URL
    var errorDescription: String? {
        "导入未完成，无法恢复原位置。音频已保留，请通过“文件”应用取回：\(recoveryURL.path)"
    }
}

enum MusicAudioImport {
    typealias Move = @Sendable (URL, URL) throws -> Void

    struct Staged: Sendable {
        let file: MusicLibraryAudio.File
        let source: URL
        let destination: URL
        let moved: Bool
    }

    static func stage(_ source: URL, in directory: URL, move: Move) throws -> Staged {
        let file = try prepareFile(source, in: directory)
        let destination = directory.appendingPathComponent(file.name)
        do {
            try move(source, destination)
            return Staged(file: file, source: source, destination: destination, moved: true)
        } catch {
            // A provider may fail after moving; never discard the only surviving file.
            guard FileManager.default.fileExists(atPath: source.path) else {
                if FileManager.default.fileExists(atPath: destination.path) {
                    throw MusicAudioImportRecoveryError(recoveryURL: destination)
                }
                throw error
            }
            try? FileManager.default.removeItem(at: destination)
            guard permitsCopyFallback(error) else { throw error }
            do { try copyFile(source, destination) }
            catch {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
            return Staged(file: file, source: source, destination: destination, moved: false)
        }
    }

    static func rollback(_ staged: Staged, move: Move) throws {
        do {
            if staged.moved { try move(staged.destination, staged.source) }
            else { try FileManager.default.removeItem(at: staged.destination) }
        } catch {
            if staged.moved,
               !FileManager.default.fileExists(atPath: staged.destination.path),
               FileManager.default.fileExists(atPath: staged.source.path) { return }
            throw MusicAudioImportRecoveryError(recoveryURL: staged.destination)
        }
    }

    private static func permitsCopyFallback(_ error: Error) -> Bool {
        let failure = error as NSError
        if failure.domain == NSCocoaErrorDomain {
            return [CocoaError.fileWriteNoPermission.rawValue, CocoaError.fileWriteVolumeReadOnly.rawValue].contains(failure.code)
        }
        return failure.domain == NSPOSIXErrorDomain && [1, 13, 30].contains(failure.code)
    }

    private static func prepareFile(_ source: URL, in directory: URL) throws -> MusicLibraryAudio.File {
        #if canImport(Darwin)
        var coordinationError: NSError?
        var result: Result<MusicLibraryAudio.File, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { readable in
            result = Result { try MusicLibraryAudio.prepareFile(readable, in: directory) }
        }
        if let result { return try result.get() }
        throw coordinationError ?? CocoaError(.fileReadUnknown) as NSError
        #else
        return try MusicLibraryAudio.prepareFile(source, in: directory)
        #endif
    }

    static func moveFile(_ source: URL, _ destination: URL) throws {
        #if canImport(Darwin)
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var result: Result<Void, Error>?
        coordinator.coordinate(writingItemAt: source, options: .forMoving,
                               writingItemAt: destination, options: [], error: &coordinationError) { from, to in
            result = Result {
                coordinator.item(at: from, willMoveTo: to)
                try FileManager.default.moveItem(at: from, to: to)
                coordinator.item(at: from, didMoveTo: to)
            }
        }
        if let result { try result.get() }
        else { throw coordinationError ?? CocoaError(.fileWriteUnknown) as NSError }
        #else
        try FileManager.default.moveItem(at: source, to: destination)
        #endif
    }

    private static func copyFile(_ source: URL, _ destination: URL) throws {
        #if canImport(Darwin)
        var coordinationError: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { readable in
            result = Result { try FileManager.default.copyItem(at: readable, to: destination) }
        }
        if let result { try result.get() }
        else { throw coordinationError ?? CocoaError(.fileReadUnknown) as NSError }
        #else
        try FileManager.default.copyItem(at: source, to: destination)
        #endif
    }
}
