import Foundation

/// 公开歌单分享链接解析结果（T7，FR-026/027）。
enum PlaylistShareLink: Equatable, Sendable {
    case qq(String)       // QQ 音乐公开歌单 disstid（y.qq.com 各形态）
    case netease(String)  // 网易云公开歌单 ID（music.163.com 各形态）
    case short(URL)       // 短链（163cn.tv / c.y.qq.com u 链）：需重定向解析后重新解析
}

/// 分享链接/口令解析（纯函数，离线单测样本表见 Fixtures/playlistimport/link-samples.json）。
/// 支持形态（2026-11-21 实测）：
/// - QQ：y.qq.com/n/ryqq/playlist/<id>（301 链路之外 200 的规范形态）、/n/yqq/playlist/<id>.html（旧版）、
///   i.y.qq.com/n2/m/share/details/taoge.html?id=<id>（App 分享）、c.y.qq.com/base/fcgi-bin/u?__=<码>（短链）。
/// - 网易云：music.163.com/#/playlist?id=<id>（fragment）、/playlist?id=<id>（query）、
///   /playlist/<id>/（路径段）、y.music.163.com/m/playlist?id=<id>（短链落地）、163cn.tv/<码>（短链）。
/// 口令文本里夹带的链接自动提取（取第一处可解析为公开歌单的 URL）。
enum MusicPlaylistLinkParser {
    static func parse(_ text: String) -> PlaylistShareLink? {
        for url in extractedURLs(in: text) {
            if let link = parse(url: url) { return link }
        }
        return nil
    }

    static func parse(url: URL) -> PlaylistShareLink? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased() else { return nil }
        if host == "163cn.tv" { return .short(url) }
        if host == "163.com" || host.hasSuffix(".163.com") { return parseNetease(components, url: url) }
        if host == "y.qq.com" || host.hasSuffix(".y.qq.com") { return parseQQ(components, url: url) }
        return nil
    }

    // MARK: 站点形态

    private static func parseQQ(_ components: URLComponents, url: URL) -> PlaylistShareLink? {
        let path = components.path.lowercased()
        // c.y.qq.com/base/fcgi-bin/u?__=<分享码>：短链，重定向后才能见歌单形态。
        if path.contains("fcgi-bin/u") { return .short(url) }
        guard path.contains("playlist") || path.contains("taoge") else { return nil }
        if let id = digits(components.queryItems?.first { $0.name == "id" }?.value) { return .qq(id) }
        if let id = lastPathDigits(components.path) { return .qq(id) }
        return nil
    }

    private static func parseNetease(_ components: URLComponents, url: URL) -> PlaylistShareLink? {
        let path = components.path.lowercased()
        let fragment = components.fragment?.lowercased() ?? ""
        // fragment 形态（#/playlist?id=…）：id 藏在 fragment 的 query 里。
        if fragment.contains("playlist") {
            if let id = digits(fragmentQueryValue(components.fragment, name: "id")) { return .netease(id) }
            if let id = lastPathDigits(components.fragment) { return .netease(id) }
        }
        guard path.contains("playlist") else { return nil }
        if let id = digits(components.queryItems?.first { $0.name == "id" }?.value) { return .netease(id) }
        if let id = lastPathDigits(components.path) { return .netease(id) }
        return nil
    }

    // MARK: 文本取链

    /// 口令文本里提取候选 URL：匹配后剥掉紧贴的全角/半角标点尾巴。
    private static func extractedURLs(in text: String) -> [URL] {
        let pattern = "https?://[^\\s<>\"'（）【】《》，。！？；、]+"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        let strip = Set("),.;:!?'\"》】»。，！？；、，：")
        var results = [URL]()
        for match in regex.matches(in: text, options: [], range: range) {
            guard let matchRange = Range(match.range, in: text) else { continue }
            var candidate = String(text[matchRange])
            while let last = candidate.last, strip.contains(last) { candidate.removeLast() }
            if let url = URL(string: candidate), url.host != nil { results.append(url) }
        }
        return results
    }

    // MARK: 工具

    private static func digits(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.count <= 18, value.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return value
    }

    private static func lastPathDigits(_ path: String?) -> String? {
        var segment = (path ?? "").split(separator: "/").last.map(String.init) ?? ""
        if segment.lowercased().hasSuffix(".html") { segment = String(segment.dropLast(5)) }
        return digits(segment)
    }

    private static func fragmentQueryValue(_ fragment: String?, name: String) -> String? {
        guard let fragment, let queryStart = fragment.firstIndex(of: "?") else { return nil }
        let query = String(fragment[fragment.index(after: queryStart)...])
        guard let components = URLComponents(string: "https://localhost?" + query) else { return nil }
        return components.queryItems?.first { $0.name == name }?.value
    }
}
