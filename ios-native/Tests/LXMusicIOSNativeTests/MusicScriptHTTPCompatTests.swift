import XCTest
@testable import LXMusicIOSNative

/// T1 脚本运行时兼容补齐：默认 UA（上游桌面 Chrome 69）、非 Latin1 头值 UTF-8 编码、follow_max 选项解析。
final class MusicScriptHTTPCompatTests: XCTestCase {
    typealias Object = MusicScriptWire.Object

    // 默认 UA 与上游 RN 同款桌面 Chrome 69（src/core/init/userApi/request.js:6-8，桌面版事实标准）。
    func testDefaultUserAgentMatchesUpstreamDesktopChrome69() {
        XCTAssertEqual(MusicScriptHTTP.defaultUserAgent,
                       "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/69.0.3497.100 Safari/537.36")
    }

    // 默认 UA 仅兜底：脚本自带 UA 头时原样转发（优先级更高），未自带时才补默认值。
    func testScriptUserAgentWinsAndFallbackAppliesDefault() throws {
        let own = try MusicScriptHTTP.request("https://fixture.example/a", options: ["headers": ["User-Agent": "script/9.9"] as Object])
        XCTAssertEqual(own.value(forHTTPHeaderField: "User-Agent"), "script/9.9")
        let fallback = try MusicScriptHTTP.request("https://fixture.example/b", options: Object())
        XCTAssertEqual(fallback.value(forHTTPHeaderField: "User-Agent"), MusicScriptHTTP.defaultUserAgent)
    }

    // 非 Latin1 头值（如中文卡密）按 UTF-8 字节逐字节映射为 Latin1 字符串传输，不抛错；
    // 服务端按 UTF-8 解码即还原原文。期望值 = 「中文卡密」UTF-8 字节（硬编码，避免与实现同源）。
    func testNonLatin1HeaderValueEncodesUTF8BytesWithoutThrowing() throws {
        let request = try MusicScriptHTTP.request("https://fixture.example/c",
                                                  options: ["headers": ["X-Card-Key": "中文卡密01"] as Object])
        let expected = "\u{e4}\u{b8}\u{ad}\u{e6}\u{96}\u{87}\u{e5}\u{8d}\u{a1}\u{e5}\u{af}\u{86}01"
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Card-Key"), expected)
    }

    // 纯 Latin1 高位字符（0x80…0xFF）保持原样：UTF-8 重编码会改变其字节语义。
    func testLatin1HeaderValueStaysUntouched() throws {
        let request = try MusicScriptHTTP.request("https://fixture.example/d",
                                                  options: ["headers": ["X-Token": "café"] as Object])
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Token"), "café")
    }

    // follow_max 生态事实标准解析：0=不跟随、N=上限；非整数/负数/缺省 = 系统默认（nil）。
    func testFollowMaxOptionParsing() {
        typealias Object = MusicScriptWire.Object
        XCTAssertEqual(MusicScriptHTTP.followMax(in: ["follow_max": 0.0] as Object), 0)
        XCTAssertEqual(MusicScriptHTTP.followMax(in: ["follow_max": 3.0] as Object), 3)
        XCTAssertNil(MusicScriptHTTP.followMax(in: ["follow_max": 1.5] as Object))
        XCTAssertNil(MusicScriptHTTP.followMax(in: ["follow_max": -1.0] as Object))
        XCTAssertNil(MusicScriptHTTP.followMax(in: Object()))
    }
}
