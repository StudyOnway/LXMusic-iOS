import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LXMusicIOSNative

/// 更新判定桩传输（写法同 MusicScriptStoreTests 的 ScriptURLProtocol/AMStubURLProtocol）：
/// 响应由用例闭包编程，记录请求路径供「非法地址不下载」断言。
private final class UpdateStubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: ((URLRequest) -> (Int, Data))?
    nonisolated(unsafe) private static var requests = [String]()

    static func install(_ respond: @escaping (URLRequest) -> (Int, Data)) {
        lock.lock(); handler = respond; lock.unlock()
    }
    static func reset() { lock.lock(); handler = nil; requests = []; lock.unlock() }
    static var recordedPaths: [String] { lock.lock(); defer { lock.unlock() }; return requests }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        Self.requests.append(request.url?.lastPathComponent ?? "")
        let respond = Self.handler
        Self.lock.unlock()
        let (status, body) = respond?(request) ?? (404, Data())
        let http = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// 音源自动更新判定（home-tabs-source-refresh T8：FR-010/FR-011、BR-001/BR-002、AC-015/016/017）。
/// 判定不创建引擎会话、不落盘：makeHost 一旦被调用即失败。
@MainActor final class MusicScriptUpdateDecisionTests: XCTestCase {
    private static let oldCode = "/* @name 旧音源\n * @author 甲\n * @version 1.0\n * @homepage https://old.example\n * @description 旧简介\n */\nlx.on()"
    private static let newCode = "/* @name 新音源\n * @author 乙\n * @version 2.0\n * @homepage https://new.example\n * @description 新简介\n */\nlx.on()"

    private func script(_ code: String, origin: String = "旧音源.js") throws -> MusicScript {
        try MusicScript.preview(Data(code.utf8), origin: origin)
    }
    private func stubbedSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UpdateStubURLProtocol.self]
        return URLSession(configuration: config)
    }
    private func store(http session: URLSession) throws -> MusicScriptStore {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return MusicScriptStore(file: folder.appendingPathComponent("store.json"), http: session) {
            XCTFail("更新判定不应创建引擎会话")
            throw MusicScriptError("此平台没有原生音源引擎。")
        }
    }
    /// T9 将使用的配对：store 的最小下载入口作为判定入口的通道（链接导入同一通道）。
    private func channel(_ store: MusicScriptStore) -> (String) async throws -> Data {
        { link in try await store.fetchUpdateBody(link) }
    }
    private func installStub() {
        UpdateStubURLProtocol.reset()
        addTeardownBlock { UpdateStubURLProtocol.reset() }
    }

    /// AC-015（FR-010/FR-011）：合法且正文不同→可替换——名称/作者/版本/主页/简介以新脚本头为准，
    /// id 与导入来源沿用当前记录；缺失标签按导入规则取默认值；端到端确经 http 通道请求更新地址。
    func testAC015DifferentBodyReplacesWithNewHeaderButKeepsIDAndOrigin() async throws {
        let current = try script(Self.oldCode, origin: "https://scripts.example/old.js")
        guard case .replace(let replaced) = MusicScriptUpdate.decide(current: current, data: Data(Self.newCode.utf8)) else {
            return XCTFail("正文不同应判可替换")
        }
        XCTAssertEqual(replaced.id, current.id)
        XCTAssertEqual(replaced.origin, "https://scripts.example/old.js")
        XCTAssertEqual(replaced.name, "新音源")
        XCTAssertEqual(replaced.author, "乙")
        XCTAssertEqual(replaced.version, "2.0")
        XCTAssertEqual(replaced.homepage, "https://new.example")
        XCTAssertEqual(replaced.summary, "新简介")
        XCTAssertEqual(replaced.code, Self.newCode)
        // 缺失标签按导入默认：@name 缺省「未命名音源」，其余空串
        guard case .replace(let minimal) = MusicScriptUpdate.decide(current: current, data: Data("/* */\nlx.on()".utf8)) else {
            return XCTFail("无标签脚本也是合法脚本")
        }
        XCTAssertEqual(minimal.name, "未命名音源")
        XCTAssertEqual(minimal.author, ""); XCTAssertEqual(minimal.version, "")
        XCTAssertEqual(minimal.homepage, ""); XCTAssertEqual(minimal.summary, "")

        installStub()
        UpdateStubURLProtocol.install { _ in (200, Data(Self.newCode.utf8)) }
        let store = try self.store(http: stubbedSession())
        let decision = await MusicScriptUpdate.decide(current: current, link: "https://scripts.example/update.js", download: channel(store))
        guard case .replace(let viaChannel) = decision else { return XCTFail("通道下载应判可替换") }
        XCTAssertEqual(viaChannel.id, current.id)
        XCTAssertEqual(viaChannel.origin, current.origin)
        XCTAssertEqual(viaChannel.code, Self.newCode)
        XCTAssertEqual(UpdateStubURLProtocol.recordedPaths, ["update.js"]) // 确经同一 http 通道下载
    }

    /// AC-016（FR-011/BR-001）：下载正文与当前相同→不替换（不弹窗、不重建会话由调用侧据此判定）。
    func testAC016IdenticalBodyDecidesNoReplace() async throws {
        let current = try script(Self.oldCode)
        if case .identical = MusicScriptUpdate.decide(current: current, data: Data(Self.oldCode.utf8)) {} else {
            return XCTFail("正文相同应判不替换")
        }
        installStub()
        UpdateStubURLProtocol.install { _ in (200, Data(Self.oldCode.utf8)) }
        let store = try self.store(http: stubbedSession())
        let decision = await MusicScriptUpdate.decide(current: current, link: "https://scripts.example/update.js", download: channel(store))
        if case .identical = decision {} else { XCTFail("通道下载到相同正文应判不替换") }
        XCTAssertEqual(UpdateStubURLProtocol.recordedPaths, ["update.js"])
    }

    /// AC-017（FR-010/BR-002）：地址缺失或非法（非 http/https、带凭据、空白）→回退弹窗，且不出网
    ///（FR-010：非法地址不下载）。
    func testAC017InvalidOrMissingAddressFallsBackWithoutNetwork() async throws {
        let current = try script(Self.oldCode)
        installStub()
        UpdateStubURLProtocol.install { _ in (200, Data(Self.newCode.utf8)) } // 若误下载必成功，不会回退
        let store = try self.store(http: stubbedSession())
        for link in [nil, "", "   ", "ftp://scripts.example/update.js", "https://user:pass@scripts.example/update.js"] as [String?] {
            let decision = await MusicScriptUpdate.decide(current: current, link: link, download: channel(store))
            if case .fallback = decision {} else { XCTFail("地址「\(link ?? "nil")」应回退弹窗") }
        }
        XCTAssertTrue(UpdateStubURLProtocol.recordedPaths.isEmpty) // 非法地址不下载
    }

    /// AC-017（FR-010/BR-002）：下载失败（超时、传输错误）、非 2xx、超限→回退弹窗；判定不外泄错误文案。
    func testAC017DownloadFailuresFallBackToExistingUpdateAlert() async throws {
        let current = try script(Self.oldCode)
        // 超时：30 秒超时属链接导入同一套请求参数，此处锁定判定对超时错误的映射
        let timeout = await MusicScriptUpdate.decide(current: current, link: "https://scripts.example/update.js") { _ in throw URLError(.timedOut) }
        if case .fallback = timeout {} else { XCTFail("超时应回退弹窗") }
        let unreachable = await MusicScriptUpdate.decide(current: current, link: "https://scripts.example/update.js") { _ in throw URLError(.cannotFindHost) }
        if case .fallback = unreachable {} else { XCTFail("传输错误应回退弹窗") }

        installStub()
        let store = try self.store(http: stubbedSession())
        UpdateStubURLProtocol.install { _ in (404, Data(Self.newCode.utf8)) }
        let notFound = await MusicScriptUpdate.decide(current: current, link: "https://scripts.example/update.js", download: channel(store))
        if case .fallback = notFound {} else { XCTFail("非 2xx 应回退弹窗") }
        UpdateStubURLProtocol.install { _ in (200, Data(repeating: 65, count: MusicScript.byteLimit + 1)) }
        let oversized = await MusicScriptUpdate.decide(current: current, link: "https://scripts.example/update.js", download: channel(store))
        if case .fallback = oversized {} else { XCTFail("超限应回退弹窗") }
        XCTAssertEqual(UpdateStubURLProtocol.recordedPaths, ["update.js", "update.js"]) // 两次均真实出网被拒
    }

    /// AC-017（FR-010/BR-002）：校验沿用导入规则——非 UTF-8、含 NUL、无脚本头（如网页）→回退弹窗；
    /// 通道端到端：200 但正文是网页同样回退（与链接导入既有拒绝一致）。
    func testAC017InvalidBodyFallsBackLikeImportValidation() async throws {
        let current = try script(Self.oldCode)
        let bodies: [(String, Data)] = [
            ("非 UTF-8", Data([0xff])),
            ("含 NUL", Data("/* @name X */\nlx.on()\0".utf8)),
            ("无脚本头", Data("<html>Not a script</html>".utf8)),
        ]
        for (name, body) in bodies {
            if case .fallback = MusicScriptUpdate.decide(current: current, data: body) {} else { XCTFail("\(name) 应回退弹窗") }
        }
        installStub()
        UpdateStubURLProtocol.install { _ in (200, Data("<html>Not a script</html>".utf8)) }
        let store = try self.store(http: stubbedSession())
        let decision = await MusicScriptUpdate.decide(current: current, link: "https://scripts.example/update.js", download: channel(store))
        if case .fallback = decision {} else { XCTFail("网页正文应回退弹窗") }
    }
}
