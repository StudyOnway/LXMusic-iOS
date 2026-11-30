import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// ObjC 桥接的 throwing API（URLSession、AVAudioFile 等）失败但未填 NSError 时会抛出
/// `Foundation._GenericObjCError` 占位错误，直接展示给用户不可读；这里统一把各环节
/// 失败转成「阶段 + 原因」的中文描述（文案风格与 MusicLibraryError 一致）。
struct MusicPlaybackFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    static func atSite(_ message: String, site: MusicSite) -> String {
        "\(site.title)：\(message)"
    }

    /// 把 error 包成「阶段：原因」；取消类错误原样透传，不改变调用方的取消语义。
    static func stage(_ stage: String, _ error: Error, placeholder: String = "连接中断或服务器响应异常") -> Error {
        if error is CancellationError { return error }
        if let urlError = error as? URLError, urlError.code == .cancelled { return error }
        let reason = cause(error, placeholder: placeholder)
        let text = "\(stage)：\(reason)"
        return MusicPlaybackFailure(message: reason.hasSuffix("。") || reason.hasSuffix(".") ? text : "\(text)。")
    }

    /// 脚本音源网络请求失败时回传给 JS 的错误串。
    static func scriptNetwork(_ error: Error) -> String {
        "音源网络请求失败：\(cause(error, placeholder: "连接中断或服务器响应异常"))"
    }

    /// 判定 ObjC 桥接抛出的无信息占位错误（Foundation._GenericObjCError）。
    static func isPlaceholder(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == "Foundation._GenericObjCError"
            || (nsError.domain.isEmpty && nsError.code == 0)
            || nsError.localizedDescription.contains("_GenericObjCError")
    }

    /// FR-012/AC-012：ATS 明文拦截的固定用户可读解释。
    private static let atsExplanation = "该源使用 http 接口，被 iOS 安全策略拦截"

    /// 判定 ATS 拦截特征：URLError -1022（NSURLErrorAppTransportSecurityRequiresSecureConnection，
    /// 域名 NSURLErrorDomain）或错误文案携带 "App Transport Security"（底层直出的字符串归因）。
    private static func isATSBlocked(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == "NSURLErrorDomain", nsError.code == -1022 { return true }
        return nsError.localizedDescription.contains("App Transport Security")
    }

    /// 播放引擎直出的失败文案中的 ATS 特征映射（FR-012）；其余原样透传。
    static func explain(_ message: String) -> String {
        message.contains("App Transport Security") ? atsExplanation : message
    }

    static func cause(_ error: Error, placeholder: String) -> String {
        if isPlaceholder(error) { return placeholder }
        if isATSBlocked(error) { return atsExplanation }
        guard let urlError = error as? URLError else { return error.localizedDescription }
        switch urlError.code {
        case .cancelled: return "请求已取消"
        case .timedOut: return "连接超时"
        case .cannotFindHost, .dnsLookupFailed: return "找不到服务器"
        case .cannotConnectToHost: return "无法连接服务器"
        case .notConnectedToInternet: return "无网络连接"
        case .networkConnectionLost: return "网络连接中断"
        case .badServerResponse: return "服务器响应异常"
        case .badURL: return "地址无效"
        case .secureConnectionFailed: return "安全连接失败"
        default: return urlError.localizedDescription
        }
    }
}
