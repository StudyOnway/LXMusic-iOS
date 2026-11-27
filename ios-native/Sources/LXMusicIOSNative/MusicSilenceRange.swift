import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum MusicSilenceRange {
    static let requestLimit = 256 * 1024
    static let totalLimit = 2 * 1024 * 1024

    static func total(response: HTTPURLResponse, bytes: Int, start: Int64, length: Int) -> Int64? {
        guard response.statusCode == 206, start >= 0, (1...requestLimit).contains(length),
              bytes > 0, bytes <= length,
              response.value(forHTTPHeaderField: "Content-Encoding").map({ $0.lowercased() == "identity" }) ?? true,
              let range = response.value(forHTTPHeaderField: "Content-Range"), range.count <= 128,
              range.hasPrefix("bytes ") else { return nil }
        let parts = range.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let total = Int64(parts[1]), total > start else { return nil }
        let positions = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard positions.count == 2, let lower = Int64(positions[0]), let upper = Int64(positions[1]),
              lower == start, upper >= lower, upper < total, upper - lower == Int64(bytes - 1),
              Int64(bytes) == min(Int64(length), total - start) else { return nil }
        if let value = response.value(forHTTPHeaderField: "Content-Length"), Int64(value) != Int64(bytes) { return nil }
        return total
    }
}

#if canImport(AVFoundation)
import AVFoundation
import UniformTypeIdentifiers

/// A private range-only asset loader prevents AVAssetReader from downloading an entire remote song.
final class MusicSilenceRangeLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "LXMusic.silence-range", qos: .utility)
    private let url: URL
    private let session = MusicScriptHTTP.makeSession()
    // All mutable fields and AVFoundation requests are accessed on queue.
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var requests: [ObjectIdentifier: AVAssetResourceLoadingRequest] = [:]
    private var tokens: [ObjectIdentifier: UUID] = [:]
    private var reserved = 0
    private var total: Int64?
    private var validator: String?
    private var stopped = false

    init(url: URL) { self.url = url }

    static func assetURL(_ url: URL) -> URL? {
        guard (try? MusicScript.webURL(url.absoluteString)) != nil,
              !["m3u8", "m3u"].contains(url.pathExtension.lowercased()),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = "lx-silence"
        return parts.url
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard !stopped, tasks.count < 2 else { return false }
        let start: Int64
        let length: Int
        if let data = loadingRequest.dataRequest {
            guard !data.requestsAllDataToEndOfResource else { return false }
            start = max(data.requestedOffset, data.currentOffset)
            let consumed = start - data.requestedOffset
            guard consumed >= 0, consumed < Int64(data.requestedLength) else { return false }
            length = data.requestedLength - Int(consumed)
        } else {
            start = 0
            length = 4096
        }
        guard start >= 0, (1...MusicSilenceRange.requestLimit).contains(length),
              start <= Int64.max - Int64(length), reserved <= MusicSilenceRange.totalLimit - length else { return false }
        reserved += length
        let key = ObjectIdentifier(loadingRequest)
        let token = UUID()
        requests[key] = loadingRequest
        tokens[key] = token
        var request = MusicScriptHTTP.defaultRequest(url, timeout: MusicSilenceScan.timeoutSeconds)
        request.httpShouldHandleCookies = false
        request.setValue("bytes=\(start)-\(start + Int64(length) - 1)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        tasks[key] = Task { [self, request] in
            do {
                let (data, response) = try await MusicScriptHTTP.fetch(request, session: session, limit: length, followMax: 2)
                try Task.checkCancellation()
                queue.async { self.complete(key, token: token, data: data, response: response, start: start, length: length) }
            } catch {
                queue.async { if self.tokens[key] == token { self.fail(key) } }
            }
        }
        return true
    }

    private func complete(_ key: ObjectIdentifier, token: UUID, data: Data, response: HTTPURLResponse, start: Int64, length: Int) {
        guard !stopped, tokens[key] == token, let request = requests[key] else { return }
        let mime = response.mimeType?.lowercased() ?? ""
        guard !mime.contains("mpegurl"), !data.starts(with: Data("#EXTM3U".utf8)),
              let total = MusicSilenceRange.total(response: response, bytes: data.count, start: start, length: length),
              self.total == nil || self.total == total else { fail(key); return }
        let validator = response.value(forHTTPHeaderField: "ETag") ?? response.value(forHTTPHeaderField: "Last-Modified")
        if let prior = self.validator, validator != prior { fail(key); return }
        self.total = total
        self.validator = validator
        let declared = UTType(mimeType: mime)
        let type = declared?.conforms(to: .audiovisualContent) == true ? declared : UTType(filenameExtension: url.pathExtension)
        guard let type, type.conforms(to: .audiovisualContent) else { fail(key); return }
        if let info = request.contentInformationRequest {
            info.contentType = type.identifier
            info.contentLength = total
            info.isByteRangeAccessSupported = true
        }
        request.dataRequest?.respond(with: data)
        request.finishLoading()
        requests[key] = nil
        tasks[key] = nil
        tokens[key] = nil
    }

    private func fail(_ key: ObjectIdentifier) {
        requests.removeValue(forKey: key)?.finishLoading(with: URLError(.cannotDecodeContentData))
        tasks.removeValue(forKey: key)?.cancel()
        tokens[key] = nil
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        let key = ObjectIdentifier(loadingRequest)
        requests[key] = nil
        tasks.removeValue(forKey: key)?.cancel()
        tokens[key] = nil
    }

    func cancel() {
        queue.async {
            guard !self.stopped else { return }
            self.stopped = true
            for key in Array(self.requests.keys) { self.fail(key) }
            self.session.invalidateAndCancel()
        }
    }
}
#endif
