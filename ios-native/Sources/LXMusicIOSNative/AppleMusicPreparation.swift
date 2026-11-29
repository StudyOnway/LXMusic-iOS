import Foundation

enum AppleMusicPreparation {
    typealias Load = @Sendable (URL, Range<Int>?, Int) async throws -> Data
    typealias Decrypt = @Sendable (Data) throws -> Data

    static func prepare(url: URL, quality: String, destination: URL,
                        load: @escaping Load,
                        template: @escaping @Sendable (String) async throws -> Data) async throws {
        try await prepare(url: url, quality: quality, destination: destination, load: load) { uri in
            let decoder = try TemariTemplate(json: await template(uri))
            return { try decoder.decrypt($0) }
        }
    }

    static func prepare(url: URL, quality: String, destination: URL, load: @escaping Load,
                        makeDecryptor: @escaping @Sendable (String) async throws -> Decrypt) async throws {
        try Task.checkCancellation()
        try AppleMusicMP4.require(destination.isFileURL)
        var playlistURL = url, playlist: AppleMusicHLS?
        for depth in 0..<5 {
            let bytes = try await load(playlistURL, nil, 1024 * 1024)
            try Task.checkCancellation()
            guard bytes.count <= 1024 * 1024, let text = String(data: bytes, encoding: .utf8) else {
                throw AppleMusicMediaError("Apple Music 清单无效。")
            }
            if let next = try AppleMusicHLS.variant(text, url: playlistURL, quality: quality) {
                try AppleMusicMP4.require(depth < 4 && next != playlistURL, "Apple Music 清单嵌套过深。")
                playlistURL = next
            } else { playlist = try AppleMusicHLS(text: text, url: playlistURL); break }
        }
        guard let playlist else { throw AppleMusicMediaError("Apple Music 清单无效。") }
        let initBytes = try await load(playlist.file, playlist.initialization, 2 * 1024 * 1024)
        try AppleMusicMP4.require(initBytes.count == playlist.initialization.count)
        let initialization = try AppleMusicMP4.initialization(initBytes, quality: quality)
        let payload = destination.appendingPathExtension("samples")
        var payloadCreated = false, destinationCreated = false, completed = false
        defer {
            if payloadCreated { try? FileManager.default.removeItem(at: payload) }
            if destinationCreated && !completed { try? FileManager.default.removeItem(at: destination) }
        }
        try Data().write(to: payload, options: .withoutOverwriting); payloadCreated = true
        let output = try FileHandle(forWritingTo: payload)
        defer { try? output.close() }
        var samples = [AppleMusicMP4.Sample](), total = 0, decryptors = [String: Decrypt]()
        for segment in playlist.segments {
            try Task.checkCancellation()
            let bytes = try await load(playlist.file, segment.range, 31 * 1024 * 1024)
            try AppleMusicMP4.require(bytes.count == segment.range.count)
            let fragment = try AppleMusicMP4.fragment(bytes, base: segment.range.lowerBound, initialization: initialization)
            try AppleMusicMP4.require(fragment.count <= AppleMusicMP4.maximumSamples - samples.count)
            let decrypt: Decrypt
            if let existing = decryptors[segment.keyURI] { decrypt = existing }
            else {
                try AppleMusicMP4.require(decryptors.count < 64, "Apple Music 密钥数量超过限制。")
                decrypt = try await makeDecryptor(segment.keyURI)
                decryptors[segment.keyURI] = decrypt
            }
            for sample in fragment {
                try Task.checkCancellation()
                try AppleMusicMP4.require(sample.size <= AppleMusicMP4.maximumAudioBytes - total, "Apple Music 曲目超过大小限制。")
                try output.write(contentsOf: AppleMusicMP4.decrypt(bytes, sample: sample, using: decrypt))
                total += sample.size
            }
            samples += fragment
        }
        try Task.checkCancellation()
        try output.synchronize()
        let header = try AppleMusicMP4.header(initialization, samples: samples)
        try Data().write(to: destination, options: .withoutOverwriting); destinationCreated = true
        let final = try FileHandle(forWritingTo: destination), input = try FileHandle(forReadingFrom: payload)
        defer { try? final.close(); try? input.close() }
        try final.write(contentsOf: header)
        var copied = 0
        while let chunk = try input.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            try AppleMusicMP4.require(chunk.count <= total - copied)
            try final.write(contentsOf: chunk); copied += chunk.count
        }
        try AppleMusicMP4.require(copied == total)
        try final.synchronize()
        try Task.checkCancellation()
        completed = true
    }
}
