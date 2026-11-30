import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LXMusicIOSNative

// ObjC 桥接占位错误（Foundation._GenericObjCError）与各阶段失败必须映射为可读中文，
// UA 常量必须存在且可被脚本自定义头覆盖。均为纯 Foundation 逻辑，Linux 可跑。
final class MusicPlaybackFailureTests: XCTestCase, @unchecked Sendable {
    func testPlaybackFailureNamesEverySiteAndPreservesReason() {
        for site in MusicSite.allCases {
            for reason in ["音源响应超时。", "网络长时间无数据进展", "已尝试自动换源"] {
                XCTAssertEqual(MusicPlaybackFailure.atSite(reason, site: site), "\(site.title)：\(reason)")
            }
        }
    }
    func testPlaceholderObjCBridgeErrorIsDetected() {
        XCTAssertTrue(MusicPlaybackFailure.isPlaceholder(NSError(domain: "Foundation._GenericObjCError", code: 0)))
        XCTAssertTrue(MusicPlaybackFailure.isPlaceholder(NSError(domain: "", code: 0)))
        XCTAssertFalse(MusicPlaybackFailure.isPlaceholder(URLError(.timedOut)))
        XCTAssertFalse(MusicPlaybackFailure.isPlaceholder(MusicLibraryError.http(500)))
    }

    func testPlaceholderMapsToStageSpecificReadableCause() {
        let opaque = NSError(domain: "Foundation._GenericObjCError", code: 0)
        let empty = NSError(domain: "", code: 0)
        XCTAssertEqual(MusicPlaybackFailure.cause(opaque, placeholder: "连接中断或服务器响应异常"), "连接中断或服务器响应异常")
        XCTAssertEqual(MusicPlaybackFailure.cause(empty, placeholder: "音频格式不受支持或文件损坏"), "音频格式不受支持或文件损坏")
        XCTAssertEqual(MusicPlaybackFailure.scriptNetwork(opaque), "音源网络请求失败：连接中断或服务器响应异常")
    }

    func testURLErrorCodesMapToShortChinese() {
        let cases: [(URLError.Code, String)] = [(.cancelled, "请求已取消"), (.timedOut, "连接超时"),
                                                (.cannotFindHost, "找不到服务器"), (.notConnectedToInternet, "无网络连接"),
                                                (.networkConnectionLost, "网络连接中断"), (.badServerResponse, "服务器响应异常"),
                                                (.badURL, "地址无效"), (.secureConnectionFailed, "安全连接失败")]
        for (code, expected) in cases {
            XCTAssertEqual(MusicPlaybackFailure.cause(URLError(code), placeholder: "占位"), expected, "URLError \(code)")
        }
        let wrapped = MusicPlaybackFailure.stage("音频下载失败", URLError(.timedOut)) as? MusicPlaybackFailure
        XCTAssertEqual(wrapped?.errorDescription, "音频下载失败：连接超时。")
    }

    func testReadableErrorsPassThroughWithoutDoublePunctuation() {
        let readable = MusicLibraryError.http(500)
        XCTAssertEqual(MusicPlaybackFailure.cause(readable, placeholder: "占位"), readable.localizedDescription)
        let staged = MusicPlaybackFailure.stage("下载脚本失败", readable) as? MusicPlaybackFailure
        XCTAssertEqual(staged?.errorDescription, "下载脚本失败：音频添加失败（HTTP 500）。")
    }

    func testCancellationPassesThroughUnwrapped() {
        XCTAssertTrue(MusicPlaybackFailure.stage("音频下载失败", CancellationError()) is CancellationError)
        XCTAssertTrue(MusicPlaybackFailure.stage("音频下载失败", URLError(.cancelled)) is URLError)
    }

    // MARK: ATS 拦截映射（FR-012/AC-012，T3）

    /// URLError -1022（NSURLErrorAppTransportSecurityRequiresSecureConnection）与文案携带
    /// "App Transport Security" 的底层错误一律映射为固定用户可读解释；非 ATS 错误不受影响。
    func testATSBlockedErrorsMapToHttpPolicyExplanation() {
        let explanation = "该源使用 http 接口，被 iOS 安全策略拦截"
        XCTAssertEqual(MusicPlaybackFailure.cause(NSError(domain: "NSURLErrorDomain", code: -1022), placeholder: "占位"), explanation)
        XCTAssertEqual(MusicPlaybackFailure.cause(NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "App Transport Security has blocked a cleartext HTTP connection"]), placeholder: "占位"), explanation)
        XCTAssertEqual(MusicPlaybackFailure.scriptNetwork(NSError(domain: "NSURLErrorDomain", code: -1022)),
                       "音源网络请求失败：\(explanation)")
        let staged = MusicPlaybackFailure.stage("取链失败", NSError(domain: "NSURLErrorDomain", code: -1022)) as? MusicPlaybackFailure
        XCTAssertEqual(staged?.errorDescription, "取链失败：\(explanation)。")
        XCTAssertEqual(MusicPlaybackFailure.cause(URLError(.timedOut), placeholder: "占位"), "连接超时")
    }

    /// 播放引擎直出的失败文案（AVPlayer item.error 等字符串）中的 ATS 特征同样映射；其余原样透传。
    func testATSFeatureStringExplanationForPlaybackFailurePath() {
        XCTAssertEqual(MusicPlaybackFailure.explain("App Transport Security policy prevented this connection"),
                       "该源使用 http 接口，被 iOS 安全策略拦截")
        XCTAssertEqual(MusicPlaybackFailure.explain("系统无法解码此音频。"), "系统无法解码此音频。")
    }

    func testScriptRequestsCarryDefaultUserAgentUnlessOverridden() throws {
        let defaultRequest = try MusicScriptHTTP.request("https://script.example/api", options: [:])
        XCTAssertEqual(defaultRequest.value(forHTTPHeaderField: "User-Agent"), MusicScriptHTTP.defaultUserAgent)
        let custom = try MusicScriptHTTP.request("https://script.example/api",
                                                 options: ["headers": ["User-Agent": "Custom/1.0"]])
        XCTAssertEqual(custom.value(forHTTPHeaderField: "User-Agent"), "Custom/1.0")
        // 头名大小写不同也算已自定义（URLRequest 头字段查找不区分大小写）。
        let lowercased = try MusicScriptHTTP.request("https://script.example/api",
                                                     options: ["headers": ["user-agent": "Custom/2.0"]])
        XCTAssertEqual(lowercased.value(forHTTPHeaderField: "User-Agent"), "Custom/2.0")
    }

    // T1 迁移：默认 UA 由移动版 Chrome 79 改为上游 RN 同款桌面 Chrome 69
    //（src/core/init/userApi/request.js:6-8）；此断言随任务定义更新，非行为回归。
    func testDefaultRequestMatchesUpstreamDesktopChromeUserAgent() throws {
        let request = MusicScriptHTTP.defaultRequest(URL(string: "https://media.example/a.flac")!, timeout: 180)
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"),
                       "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/69.0.3497.100 Safari/537.36")
        XCTAssertEqual(request.timeoutInterval, 180)
    }
}

@available(iOS 15, *)
@MainActor
final class MusicLibraryDownloadFailureTests: XCTestCase {
    func testDownloadWrapsNetworkFailureWithReadableStage() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = MusicLibraryStore(directory: directory) { _ in throw URLError(.cannotFindHost) }
        let song = CatalogItem(site: .tx, kind: .song, key: "123", title: "Example")
        do {
            try await store.download(song, from: URL(string: "https://library.invalid/audio.flac")!)
            XCTFail("Expected a readable download failure")
        } catch {
            XCTAssertTrue(error is MusicPlaybackFailure, "Got \(error)")
            XCTAssertEqual((error as? MusicPlaybackFailure)?.errorDescription, "音频添加失败：找不到服务器。")
        }
    }
}
