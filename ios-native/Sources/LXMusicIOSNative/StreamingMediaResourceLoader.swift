#if canImport(AVFoundation)
import AVFoundation
import UniformTypeIdentifiers

/// 流式通道 Darwin 侧：把 AVAssetResourceLoaderDelegate 的 loading request
/// 翻译为 StreamingMediaChannel.serveBytes 的增长文件供给（通道选型与语义
/// 见 StreamingMediaChannel.swift）。请求翻译在本类 queue 上进行；数据供给
/// 在独立任务中按 StreamingMediaChannel.growthPollNanos 轮询增长，经 queue.sync
/// 回写 respond/finishLoading，与 delegate 回调串行化。didCancel 无需记录：
/// 供给任务每次轮询都检查 loading request 的取消状态（queue.sync 内），随播放
/// 器拆除在 50ms 内退出。流式输出总长下载完成前不可知，contentLength 按名义
/// 总长应答，真实读取位置由 fMP4 的 moov/moof 链决定。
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
            info.contentLength = StreamingMediaChannel.nominalContentLength
        }
        guard let data = loadingRequest.dataRequest else {
            // 纯 content-information 请求：应答元数据即可完成。
            loadingRequest.finishLoading()
            return true
        }
        let length: Int
        if data.requestsAllDataToEndOfResource {
            // “到资源末尾”按名义总长换算成具体区间；供给止于当前文件长度，
            // 余下等待随播放器拆除取消（见 serveBytes 语义）。
            let remaining = StreamingMediaChannel.nominalContentLength - data.requestedOffset
            length = remaining > 0 ? Int(min(remaining, Int64(Int.max))) : 0
        } else {
            length = max(0, data.requestedLength)
        }
        let offset = data.requestedOffset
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
                case .completed: box.request.finishLoading()
                case .fileGone: box.request.finishLoading(with: URLError(.fileDoesNotExist))
                case .cancelled: break
                }
            }
        }
        return true
    }
}
#endif
