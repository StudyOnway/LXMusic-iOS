import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// T2 取链结果校验层（FR-006/007/008/009，BR-003）：脚本取链 URL 与链接缓存/AVPlayer 之间的闸门。
/// 病态与加密结果一律不落 MusicURLCache、不落地播放；分类归因供 T3 降档兜底链消费
/// （本层不产出用户可见文案终稿，也不实现降档链）。
enum MusicLinkVerdict: Equatable {
    case valid(URL)
    /// 形态病态：携带原始 URL（字符串无法解析时为 nil）与命中的规则。
    case malformed(url: URL?, rule: MusicLinkMalformation)
    /// 加密容器地址：携带 URL 与命中的加密格式。
    case encrypted(url: URL, format: MusicEncryptedFormat)

    var isPlayable: Bool { if case .valid = self { return true }; return false }
}

/// 病态形态规则（裸域名/空路径/无资源 URL 与非法 scheme 判病态，AC-006）。
enum MusicLinkMalformation: Equatable {
    case unparsable             // 字符串无法构成 URL
    case illegalScheme(String?) // 非 http/https（携带实际 scheme）
    case noHost                 // 有 scheme 无 host
    case bareDomain             // scheme://host[/]?——无路径无资源（探针样本形态）
    case noResource             // 路径以 / 结尾的目录式地址，无可播放资源
}

/// 加密音频容器格式（扩展名家族命中即判加密，AC-007）。
enum MusicEncryptedFormat: String, Equatable {
    case mflac, mgg, qmc, tkm, kgma, ofl
}

/// 头部字节魔数归因（AC-008）：不信任 Content-Type（QQ CDN 的 flac 标 audio/x-ogg 是常态），
/// 仅用于失败归因，不改变正常播放路径（正常路径仍是 AVPlayer 直接流播，不预下载全曲）。
enum MusicAudioSignature: Equatable {
    case flac, mp3, ogg, wav, m4a, ape
    case encryptedContainer(MusicEncryptedFormat)
    case unrecognized
}

enum MusicLinkValidator {
    /// 分类入口（缓存读守卫/单测用）：URL 已解析好的形态判定。
    static func classify(_ url: URL) -> MusicLinkVerdict {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            return .malformed(url: url, rule: .illegalScheme(url.scheme))
        }
        guard let host = url.host, !host.isEmpty else { return .malformed(url: url, rule: .noHost) }
        // URLComponents.path 保留尾斜杠（Linux Foundation 的 URL.path 会丢弃，跨平台取组件路径）。
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? url.path
        if path.isEmpty || path == "/" { return .malformed(url: url, rule: .bareDomain) }
        if path.hasSuffix("/") { return .malformed(url: url, rule: .noResource) }
        if let format = encryptedFormat(of: url) { return .encrypted(url: url, format: format) }
        return .valid(url)
    }

    /// 分类入口（取链回包字符串）：解析失败本身即病态。
    static func classify(_ string: String) -> MusicLinkVerdict {
        guard let url = URL(string: string) else { return .malformed(url: nil, rule: .unparsable) }
        return classify(url)
    }

    /// 加密扩展名命中（大小写不敏感；mgg/qmc 为家族前缀：mgg0/qmc0/qmc3/qmcflac 等同族加密容器）。
    static func encryptedFormat(of url: URL) -> MusicEncryptedFormat? {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "mflac": return .mflac
        case "tkm": return .tkm
        case "kgma": return .kgma
        case "ofl": return .ofl
        default:
            if ext.hasPrefix("mgg") { return .mgg }
            if ext.hasPrefix("qmc") { return .qmc }
            return nil
        }
    }

    /// 闸门（BR-003）：非 valid 抛 MusicLinkValidationError，由源池轮换消费（病态/加密源被跳过）。
    static func gate(_ raw: String) throws {
        let verdict = classify(raw)
        guard verdict.isPlayable else { throw MusicLinkValidationError(verdict: verdict) }
    }

    /// 头部字节魔数嗅探：fLaC/ID3/裸 MP3 帧/OggS/RIFF-WAVE/ftyp/MAC 与已证实的加密容器头（KGMA）。
    static func sniff(_ header: Data) -> MusicAudioSignature {
        let bytes = [UInt8](header.prefix(16))
        func has(_ marker: String, at offset: Int) -> Bool {
            let target = Array(marker.utf8)
            guard bytes.count >= offset + target.count else { return false }
            return Array(bytes[offset..<(offset + target.count)]) == target
        }
        if has("fLaC", at: 0) { return .flac }
        if has("ID3", at: 0) { return .mp3 }
        if has("OggS", at: 0) { return .ogg }
        if has("RIFF", at: 0), has("WAVE", at: 8) { return .wav }
        if has("ftyp", at: 4) { return .m4a }
        if has("MAC ", at: 0) { return .ape }
        if has("KGMA", at: 0) { return .encryptedContainer(.kgma) }
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] & 0xE0 == 0xE0 { return .mp3 }
        return .unrecognized
    }
}

/// 闸门拒绝载荷：携带完整归因 verdict 与源池内归因源名（T3）；
/// 加密分类采用 FR-007 终稿文案，病态维持「无法播放的地址」描述。
struct MusicLinkValidationError: LocalizedError {
    let verdict: MusicLinkVerdict
    /// 抛出该错误的音源名（源池闸门注入；源外场景为空串）。
    var sourceName = ""
    var errorDescription: String? {
        if case .encrypted = verdict { return "音源返回加密格式，无法播放。" }
        return "音源返回了无法播放的地址。"
    }
}

/// 远程音频地址恢复 HTTPS 优先、连接层失败回退原 HTTP 的候选序列（FR-009，AC-009）。
/// 语义与基线提交 c225c90 的 MusicPlaybackAsset.candidateURLs 一致；由 T3 兜底链接线消费。
enum MusicLinkCandidates {
    /// HTTPS 同路径优先 → 原 HTTP 垫底；非远程 http 地址不生成候选，原样单元素。
    static func sequence(for url: URL) -> [URL] {
        guard !url.isFileURL, url.scheme?.lowercased() == "http",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [url] }
        components.scheme = "https"
        guard let upgraded = components.url else { return [url] }
        return [upgraded, url]
    }

    /// 仅连接层失败（证书/连接错误）允许回退 HTTP；HTTP 状态错误（404/403 等）不触发回退，
    /// 不放宽 ATS 全局配置。
    static func allowsHTTPFallback(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
             .clientCertificateRejected, .clientCertificateRequired, .cannotConnectToHost:
            return true
        default: return false
        }
    }
}
