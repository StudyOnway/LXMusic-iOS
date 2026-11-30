import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum AppleMusicBackendError: Error, LocalizedError, Equatable {
    case invalidResponse, unsafeEndpoint, invalidRange, encryptedMedia, qualityMismatch
    case http(Int), service(Int), network

    var errorDescription: String? {
        switch self {
        case .invalidResponse: "Apple Music 返回了无效的媒体数据。"
        case .unsafeEndpoint: "Apple Music 服务地址无效。"
        case .invalidRange: "Apple Music 音频分片不完整。"
        case .encryptedMedia: "Apple Music 返回了不支持的加密媒体。"
        case .qualityMismatch: "Apple Music 返回的音质与请求不符。"
        case .http(let code): "Apple Music 请求失败（HTTP \(code)）。"
        case .service(let code): "Apple Music 服务请求失败（\(code)）。"
        case .network: "Apple Music 网络请求失败，请重试。"
        }
    }
}

struct AppleMusicMedia: Sendable {
    let url: URL
    let kind: String
    let adamID: String
    let quality: String
    let keyEndpoint: URL?
    var isHLS: Bool { kind == "apple-hls" || url.path.lowercased().hasSuffix(".m3u8") }
}

/// IQON's media contract is separate from the imported script's URL-only result.
struct AppleMusicBackend: Sendable {
    typealias Transport = @Sendable (URLRequest, Int) async throws -> (Data, HTTPURLResponse)
    private let origin: URL
    private let key: String
    private let transport: Transport

    init?(script: MusicScript, session: URLSession = MusicScriptHTTP.makeSession(), transport: Transport? = nil) {
        let identity = (script.name + " " + script.author).lowercased()
        guard identity.contains("ikun") || identity.contains("iqon"),
              let address = Self.assignment("API_URL", in: script.code),
              let key = Self.assignment("API_KEY", in: script.code),
              !key.isEmpty, key.utf8.count <= 4096,
              key.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value < 127 }),
              let url = try? Self.remoteURL(address),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.path = "/"; parts.query = nil; parts.fragment = nil
        guard let origin = parts.url else { return nil }
        self.origin = origin
        self.key = key
        self.transport = transport ?? { request, limit in
            try await MusicScriptHTTP.fetch(request, session: session, limit: limit, followMax: 0)
        }
    }

    private static func assignment(_ name: String, in code: String) -> String? {
        let pattern = "(?m)^\\s*(?:const|let|var)\\s+" + name + #"\s*=\s*(["'])([^"'\\\r\n]+)\1\s*;?\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)),
              let range = Range(match.range(at: 2), in: code) else { return nil }
        return String(code[range])
    }

    static func remoteURL(_ value: String) throws -> URL {
        guard let url = URL(string: value), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.fragment == nil else { throw AppleMusicBackendError.unsafeEndpoint }
        return url
    }

    private func endpoint(_ value: String) throws -> URL {
        guard let resolved = URL(string: value, relativeTo: origin)?.absoluteURL else {
            throw AppleMusicBackendError.unsafeEndpoint
        }
        let url = try Self.remoteURL(resolved.absoluteString)
        guard url.host?.lowercased() == origin.host?.lowercased(),
              (url.port ?? 443) == (origin.port ?? 443) else { throw AppleMusicBackendError.unsafeEndpoint }
        return url
    }

    func lyric(songID: String, timeout: TimeInterval) async throws -> String {
        guard Self.validSongID(songID) else { throw AppleMusicBackendError.invalidResponse }
        let object = try await post(try endpoint("/music/lyric"), body: ["source": "am", "musicId": songID], timeout: timeout)
        guard let data = object["data"] as? [String: Any], let text = data["lyric"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw BuiltinLyricsError.noLyrics }
        return text
    }

    private static func validSongID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isASCII && $0.isNumber }
    }

    func media(songID: String, quality: String) async throws -> AppleMusicMedia {
        guard Self.validSongID(songID),
              ["128k", "320k", "flac", "hires", "atmos"].contains(quality) else {
            throw AppleMusicBackendError.invalidResponse
        }
        let object = try await post(try endpoint("/music/url"), body: ["source": "am", "musicId": songID, "quality": quality])
        guard let address = object["url"] as? String, !address.isEmpty else { throw AppleMusicBackendError.invalidResponse }
        let url = try Self.remoteURL(address)
        let kind = (object["kind"] as? String ?? "").lowercased()
        let returned = object["quality"] as? String ?? quality
        guard returned == quality else { throw AppleMusicBackendError.qualityMismatch }
        let adamID = object["adamId"] as? String ?? (object["adamId"] as? NSNumber)?.stringValue ?? songID
        guard Self.validSongID(adamID) else {
            throw AppleMusicBackendError.invalidResponse
        }
        let keyEndpoint = try (object["keyEndpoint"] as? String).flatMap { $0.isEmpty ? nil : try endpoint($0) }
        let result = AppleMusicMedia(url: url, kind: kind, adamID: adamID, quality: returned, keyEndpoint: keyEndpoint)
        if !result.isHLS, let ekey = object["ekey"] as? String, !ekey.isEmpty {
            throw AppleMusicBackendError.encryptedMedia
        }
        return result
    }

    func template(media: AppleMusicMedia, uri: String) async throws -> Data {
        guard uri.count <= 4096, let keyURL = URL(string: uri), keyURL.scheme == "skd",
              keyURL.host == "itunes.apple.com", keyURL.user == nil, keyURL.password == nil else {
            throw AppleMusicBackendError.invalidResponse
        }
        let target = try endpoint(media.keyEndpoint?.absoluteString ?? "/music/key")
        let id = uri == "skd://itunes.apple.com/P000000000/s1/e1" ? "0" : media.adamID
        let object = try await post(target, body: ["source": "am", "musicId": id, "uri": uri])
        guard let template = object["data"] as? [String: Any] else { throw AppleMusicBackendError.invalidResponse }
        // Only template inputs reach the native parser; unrelated content keys stay out.
        let names = Set(["ctx", "state", "r9", "rax", "rbp", "rcx", "rdx"])
        return try JSONSerialization.data(withJSONObject: template.filter { names.contains($0.key) })
    }

    func validateDirect(_ media: AppleMusicMedia) async throws {
        let probe = 64 * 1024, limit = 2 * 1024 * 1024
        var data = try await load(url: media.url, range: 0..<probe, limit: probe)
        var offset = 0
        while true {
            while offset <= data.count - 8, let box = try? AppleMusicMP4.box(data, offset) {
                if box.type == "moov" {
                    _ = try AppleMusicMP4.initialization(Data(data.prefix(box.end)), quality: media.quality, encrypted: false)
                    return
                }
                offset = box.end
            }
            guard data.count == probe else { break }
            let tail = try await load(url: media.url, range: probe..<limit, limit: limit - probe)
            data.append(tail)
        }
        throw AppleMusicBackendError.invalidResponse
    }

    private func post(_ url: URL, body: [String: String], timeout: TimeInterval = 45) async throws -> [String: Any] {
        var request = MusicScriptHTTP.defaultRequest(try endpoint(url.absoluteString), timeout: timeout)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "X-Api-Key")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await send(request, limit: 1024 * 1024)
        guard response.statusCode == 200 else { throw AppleMusicBackendError.http(response.statusCode) }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = (object["code"] as? Int) ?? (object["code"] as? String).flatMap(Int.init) else {
            throw AppleMusicBackendError.invalidResponse
        }
        guard code == 200 else { throw AppleMusicBackendError.service(code) }
        return object
    }

    func load(url: URL, range: Range<Int>?, limit: Int) async throws -> Data {
        guard limit > 0, limit <= 32 * 1024 * 1024 else { throw AppleMusicBackendError.invalidRange }
        var request = MusicScriptHTTP.defaultRequest(try Self.remoteURL(url.absoluteString), timeout: 60)
        request.httpShouldHandleCookies = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range {
            guard range.lowerBound >= 0, !range.isEmpty, range.count <= limit else { throw AppleMusicBackendError.invalidRange }
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        }
        let (data, response) = try await send(request, limit: limit)
        if let range {
            guard response.statusCode == 206,
                  let header = response.value(forHTTPHeaderField: "Content-Range"),
                  Self.matchesContentRange(header, requested: range, count: data.count) else {
                throw AppleMusicBackendError.invalidRange
            }
        } else if response.statusCode != 200 { throw AppleMusicBackendError.http(response.statusCode) }
        return data
    }

    static func matchesContentRange(_ value: String, requested: Range<Int>, count: Int) -> Bool {
        let fields = value.split(separator: " ")
        guard fields.count == 2, fields[0].lowercased() == "bytes" else { return false }
        let parts = fields[1].split(separator: "/")
        guard parts.count == 2, let total = Int(parts[1]), total > 0 else { return false }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Int(bounds[0]), let end = Int(bounds[1]),
              start == requested.lowerBound, start >= 0, end >= start, end < total,
              end == min(requested.upperBound, total) - 1, end - start == count - 1 else { return false }
        return true
    }

    private func send(_ request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        do {
            try Task.checkCancellation()
            let result = try await transport(request, limit)
            try Task.checkCancellation()
            guard result.0.count <= limit, result.1.url == request.url else { throw AppleMusicBackendError.invalidResponse }
            return result
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            if let known = error as? AppleMusicBackendError { throw known }
            // URLSession errors may carry signed URLs or request credentials.
            throw AppleMusicBackendError.network
        }
    }
}
