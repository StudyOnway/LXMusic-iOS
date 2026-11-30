import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum MusicScriptHTTP {
    typealias Object = MusicScriptWire.Object
    @TaskLocal static var receivedBytes: (@Sendable (Int) -> Void)?

    // 默认 UA 与上游 RN 同款桌面 Chrome 69（src/core/init/userApi/request.js:6-8，桌面版事实标准）；
    // 部分音源接口会拒绝无 UA 的请求，仅当脚本未自带 UA 头时兜底。
    static let defaultUserAgent = "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/69.0.3497.100 Safari/537.36"

    /// 下载音频、脚本等资源的 GET 请求（带默认 UA）。
    static func defaultRequest(_ url: URL, timeout: TimeInterval = 60) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue(defaultUserAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config)
    }

    /// HTTP/1.1 头值仅接受 Latin-1：非 Latin1（如中文卡密）按 UTF-8 字节逐字节映射为 Latin1 字符串
    /// 传输，服务端按 UTF-8 解码即还原（生态通行做法；直接传给会话层会在请求时抛错）。
    /// 纯 Latin1 值（含 0x80…0xFF）保持原样——UTF-8 重编码会改变其字节语义。
    static func headerValue(_ value: String) -> String {
        guard value.unicodeScalars.contains(where: { $0.value > 0xFF }) else { return value }
        return String(data: Data(value.utf8), encoding: .isoLatin1) ?? value
    }

    /// 生态事实标准 follow_max：0=不跟随（30x 原样返回），N=最多 N 次重定向；
    /// 缺省/非法值（非整数、负数）= 系统默认行为。
    static func followMax(in options: Object) -> Int? {
        guard let value = options["follow_max"] as? Double, value.isFinite,
              let maximum = Int(exactly: value), maximum >= 0 else { return nil }
        return maximum
    }

    static func fetch(_ request: URLRequest, session: URLSession, limit: Int, followMax: Int? = nil, prefixOnly: Bool = false) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let receiver = BoundedHTTPReceiver(limit: max(0, limit), followMax: followMax, prefixOnly: prefixOnly,
                                           receivedBytes: receivedBytes)
        #if canImport(FoundationNetworking)
        // swift-corelibs 的 dataTask 不分发 task.delegate 回调，主机测试使用会话级代理。
        let transport = URLSession(configuration: session.configuration, delegate: receiver, delegateQueue: nil)
        defer { transport.invalidateAndCancel() }
        let task = transport.dataTask(with: request)
        #else
        let task = session.dataTask(with: request)
        task.delegate = receiver
        #endif
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                receiver.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        try Task.checkCancellation()
        return result
    }

    static func request(_ url: String, options: Object) throws -> URLRequest {
        var req = URLRequest(url: try MusicScript.webURL(url))
        req.httpMethod = (options["method"] as? String ?? "get").uppercased()
        req.timeoutInterval = min(60, max(1, (options["timeout"] as? Double ?? 13_000) / 1000))
        req.httpShouldHandleCookies = false
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        for (k, v) in options["headers"] as? [String: String] ?? [:] { req.setValue(headerValue(v), forHTTPHeaderField: headerValue(k)) }
        // 脚本自定义头（含 User-Agent）已在上一步转发、优先级更高，这里只补默认值。
        if req.value(forHTTPHeaderField: "User-Agent") == nil { req.setValue(defaultUserAgent, forHTTPHeaderField: "User-Agent") }
        if let form = options["form"] as? Object {
            let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
            func escape(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: safe) ?? "" }
            req.httpBody = Data(form.sorted(by: { $0.key < $1.key }).map { "\(escape($0.key))=\(escape(String(describing: $0.value)))" }.joined(separator: "&").utf8)
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        } else if let form = options["formData"] as? Object {
            let boundary = UUID().uuidString
            var body = ""
            for (key, value) in form {
                guard !key.contains(where: { $0 == "\"" || $0.isNewline || $0 == "\\" }) else {
                    throw MusicScriptError("无效的表单字段。")
                }
                body += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n"
            }
            req.httpBody = Data((body + "--\(boundary)--\r\n").utf8)
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        } else if let body = options["body"], !(body is NSNull) {
            if let text = body as? String { req.httpBody = Data(text.utf8) }
            else {
                req.httpBody = try JSONSerialization.data(withJSONObject: body, options: .fragmentsAllowed)
                if req.value(forHTTPHeaderField: "Content-Type") == nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            }
        }
        return req
    }

    static func response(_ http: HTTPURLResponse, bytes: Data, binary: Bool) -> Object {
        var headers = [String: String]()
        for (key, value) in http.allHeaderFields { headers[String(describing: key).lowercased()] = String(describing: value) }
        let body: Any = binary ? ["type": "Buffer", "data": Array(bytes)] as Object :
            (try? JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed)) ?? String(decoding: bytes, as: UTF8.self)
        return ["statusCode": http.statusCode, "statusMessage": HTTPURLResponse.localizedString(forStatusCode: http.statusCode),
                "headers": headers, "body": body, "url": http.url?.absoluteString ?? "", "ok": (200..<300).contains(http.statusCode)]
    }

    static func encodedResponse(key: String, http: HTTPURLResponse, bytes: Data, binary: Bool) async throws -> String {
        // Binary envelopes can contain millions of numbers; build and encode them away from UI work.
        try await Task.detached(priority: .utility) {
            try MusicScriptWire.encode(["requestKey": key, "response": response(http, bytes: bytes, binary: binary),
                                        "error": NSNull()])
        }.value
    }
}

/// 按网络数据块累计，避免逐字节 append；未知长度也在传输中限额并取消底层任务。
/// 每个任务独享接收器，状态在 resume 前初始化，此后仅由会话 delegateQueue 访问。
private final class BoundedHTTPReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private let limit: Int
    private let followMax: Int?
    private let prefixOnly: Bool
    private let receivedBytes: (@Sendable (Int) -> Void)?
    private var followed = 0
    private var data = Data()
    private var response: HTTPURLResponse?
    private var failure: Error?

    init(limit: Int, followMax: Int?, prefixOnly: Bool, receivedBytes: (@Sendable (Int) -> Void)?) {
        self.limit = limit
        self.followMax = followMax
        self.prefixOnly = prefixOnly
        self.receivedBytes = receivedBytes
        super.init()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            failure = MusicScriptError("不是 HTTP 响应。")
            completionHandler(.cancel)
            dataTask.cancel()
            return
        }
        guard prefixOnly || response.expectedContentLength <= Int64(limit) else {
            failure = MusicScriptError("响应超过大小限制。")
            completionHandler(.cancel)
            dataTask.cancel()
            return
        }
        self.response = http
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard failure == nil else { return }
        receivedBytes?(chunk.count)
        if prefixOnly {
            data.append(chunk.prefix(max(0, limit - data.count)))
            if data.count >= limit, let response {
                continuation?.resume(returning: (data, response))
                continuation = nil
                dataTask.cancel()
            }
            return
        }
        guard chunk.count <= limit - data.count else {
            failure = MusicScriptError("响应超过大小限制。")
            data.removeAll()
            dataTask.cancel()
            return
        }
        data.append(chunk)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { continuation = nil }
        if let error = failure ?? error { continuation?.resume(throwing: error) }
        else if let response { continuation?.resume(returning: (data, response)) }
        else { continuation?.resume(throwing: MusicScriptError("不是 HTTP 响应。")) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if let followMax, followed >= followMax {
            completionHandler(nil)
            return
        }
        followed += 1
        completionHandler(request)
    }
}
