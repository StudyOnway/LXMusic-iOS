#if canImport(AVFoundation)
import AVFoundation
import UniformTypeIdentifiers

/// 流式通道 Darwin 侧：把 AVAssetResourceLoaderDelegate 的 loading request
/// 翻译为 StreamingMediaChannel.serveBytes 的增长文件供给（通道选型与语义
/// 见 StreamingMediaChannel.swift）。请求翻译在本类 queue 上进行；数据供给
/// 在独立任务中按 StreamingMediaChannel.growthPollNanos 轮询增长，经 queue.sync
/// 回写 respond/finishLoading，与 delegate 回调串行化。didCancel 无需记录：
/// 供给任务每次轮询都检查 loading request 的取消状态（queue.sync 内），随播放
/// 器拆除在 50ms 内退出。生产完成前使用名义总长，完成后应答真实长度并终止 EOF 请求。
final class StreamingMediaResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    /// AVAssetResourceLoadingRequest 非 Sendable；供给任务经此包装跨隔离引用，
    /// 其 respond/finishLoading/isCancelled 访问均经 loader queue 串行化。
    private final class RequestBox: @unchecked Sendable {
        let request: AVAssetResourceLoadingRequest
        init(_ request: AVAssetResourceLoadingRequest) { self.request = request }
    }

    static let shared = StreamingMediaResourceLoader()
    let queue = DispatchQueue(label: "LXMusic.stream-channel", qos: .userInitiated)

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = loadingRequest.request.url,
              url.scheme?.lowercased() == StreamingMediaChannel.scheme,
              let file = StreamingMediaChannel.fileURL(for: url) else {
            // 非本通道的请求（不应发生）：以错误完成，避免悬挂。
            loadingRequest.finishLoading(with: URLError(.unsupportedURL))
            return true
        }
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = UTType.mpeg4Audio.identifier
            info.isByteRangeAccessSupported = true
            info.contentLength = StreamingMediaChannel.completedLength(for: file) ?? StreamingMediaChannel.nominalContentLength
        }
        guard let data = loadingRequest.dataRequest else {
            // 纯 content-information 请求：应答元数据即可完成。
            loadingRequest.finishLoading()
            return true
        }
        let offset = max(data.currentOffset, data.requestedOffset)
        guard offset >= 0, data.requestedOffset >= 0, data.requestedLength >= 0 else {
            loadingRequest.finishLoading(with: URLError(.badURL))
            return true
        }
        let length: Int
        if data.requestsAllDataToEndOfResource {
            length = Int.max
        } else {
            let consumed = offset - data.requestedOffset
            length = max(0, data.requestedLength - Int(min(consumed, Int64(max(0, data.requestedLength)))))
        }
        let source = GrowingFileByteSource(url: file)
        let box = RequestBox(loadingRequest)
        let loaderQueue = queue
        Task.detached(priority: .userInitiated) {
            let outcome = await StreamingMediaChannel.serveBytes(
                offset: offset, length: length, source: source,
                deliver: { chunk in loaderQueue.sync { box.request.dataRequest?.respond(with: chunk) } },
                isCancelled: { loaderQueue.sync { box.request.isCancelled } })
            loaderQueue.sync {
                guard !box.request.isCancelled else { return }
                switch outcome {
                case .completed:
                    if let length = StreamingMediaChannel.completedLength(for: file) {
                        box.request.contentInformationRequest?.contentLength = length
                    }
                    box.request.finishLoading()
                case .fileGone: box.request.finishLoading(with: URLError(.fileDoesNotExist))
                case .invalidRange: box.request.finishLoading(with: URLError(.badURL))
                case .cancelled: break
                }
            }
        }
        return true
    }
}
#endif
