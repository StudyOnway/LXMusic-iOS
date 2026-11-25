import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LXMusicIOSNative

// T2 取链结果校验层（FR-006/007/008/009，BR-003，AC-006/007/008/009）：
// 病态 URL / 加密格式 / 魔数嗅探 / HTTPS→HTTP 候选序列。纯 Foundation 逻辑，Linux 可跑。
final class MusicLinkValidatorTests: XCTestCase {
    // MARK: 探针 fixture（2026-11-21 实测样本）

    private func probeFixture() throws -> [String: Any] {
        let url = Bundle.module.bundleURL.appendingPathComponent("Fixtures/linkprobe/probe-samples.json")
        return try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    }

    func testProbeFixtureCapturedBareDomainClassifiesMalformed() throws {
        let fixture = try probeFixture()
        let bare = fixture["bareDomain"] as! [String: Any]
        let url = try XCTUnwrap(URL(string: bare["url"] as! String))
        XCTAssertEqual(url.absoluteString, "https://aqqmusic.tc.qq.com/") // 探针样本原样入库
        XCTAssertEqual((bare["probe"] as! [String: Any])["httpStatus"] as! Int, 403)
        XCTAssertEqual(MusicLinkValidator.classify(url), .malformed(url: url, rule: .bareDomain))
    }

    func testProbeFixtureCapturedKwFailureEnvelope() throws {
        let fixture = try probeFixture()
        let envelope = (fixture["kwFailureEnvelope"] as! [String: Any])["envelope"] as! [String: Any]
        XCTAssertEqual(envelope["code"] as! Int, 500)
        XCTAssertEqual(envelope["message"] as! String, "local responded with status 500 or no URL")
    }

    func testProbeFixtureValidFlacClassifiesValidAndSniffsByMagicNotContentType() throws {
        let fixture = try probeFixture()
        let sample = fixture["validFlac"] as! [String: Any]
        let url = try XCTUnwrap(URL(string: sample["url"] as! String))
        XCTAssertEqual(sample["contentType"] as! String, "audio/x-ogg") // Content-Type 与实际不符的常态记录
        XCTAssertEqual(MusicLinkValidator.classify(url), .valid(url))
        XCTAssertEqual(MusicLinkValidator.sniff(Data("fLaC".utf8)), .flac)
    }

    // MARK: 分类表：病态（AC-006）

    func testMalformedClassificationTable() throws {
        let cases: [(String, MusicLinkMalformation)] = [
            ("https://aqqmusic.tc.qq.com/", .bareDomain),           // 探针形态：裸域名 + 根路径
            ("https://cdn.example.com", .bareDomain),               // 无尾斜杠裸域名
            ("https://cdn.example.com?vkey=1", .bareDomain),        // 仅查询参数，无路径资源
            ("https://cdn.example.com/a/b/", .noResource),          // 目录式路径
            ("ftp://cdn.example.com/a.flac", .illegalScheme("ftp")),// 非法 scheme
            ("file:///Users/x/a.flac", .illegalScheme("file")),
        ]
        for (text, rule) in cases {
            let url = try XCTUnwrap(URL(string: text))
            XCTAssertEqual(MusicLinkValidator.classify(url), .malformed(url: url, rule: rule), text)
        }
        XCTAssertEqual(MusicLinkValidator.classify(""), .malformed(url: nil, rule: .unparsable))
        let noHost = try XCTUnwrap(URL(string: "https:///missing-host/a.flac"))
        XCTAssertEqual(MusicLinkValidator.classify(noHost), .malformed(url: noHost, rule: .noHost))
    }

    // MARK: 分类表：加密格式（AC-007）

    func testEncryptedExtensionClassificationTable() throws {
        let cases: [(String, MusicEncryptedFormat)] = [
            ("https://dl.example/AIM00abc.mflac?guid=1", .mflac),   // QQ master AIM00 前缀 QMC 加密
            ("https://dl.example/song.MFLAC", .mflac),              // 扩展名大小写不敏感
            ("https://dl.example/a.mgg", .mgg),
            ("https://dl.example/a.mgg0", .mgg),
            ("https://dl.example/a.qmcflac", .qmc),
            ("https://dl.example/a.qmc0", .qmc),
            ("https://dl.example/a.qmc3", .qmc),
            ("https://dl.example/a.tkm", .tkm),
            ("https://dl.example/a.kgma", .kgma),
            ("https://dl.example/a.ofl", .ofl),
        ]
        for (text, format) in cases {
            let url = try XCTUnwrap(URL(string: text))
            XCTAssertEqual(MusicLinkValidator.classify(url), .encrypted(url: url, format: format), text)
        }
    }

    func testValidClassificationTableDoesNotOverblock() throws {
        let cases = [
            "https://aqqmusic.tc.qq.com/F000003Qui1q2u1Zho.flac?guid=1&vkey=2",
            "HTTPS://cdn.example.com/stream/abc123",       // scheme 大写容忍；无扩展名流式地址不误伤
            "http://cdn.example.com/song.mp3",
            "https://cdn.example.com/song.FLAC?x=1",
            "https://cdn.example.com/a/b.flac?q=1#frag",
        ]
        for text in cases {
            let url = try XCTUnwrap(URL(string: text))
            XCTAssertEqual(MusicLinkValidator.classify(url), .valid(url), text)
        }
    }

    // MARK: 魔数嗅探（AC-008，归因用，不信任 Content-Type）

    func testSniffTable() {
        XCTAssertEqual(MusicLinkValidator.sniff(Data("fLaC".utf8) + Data(repeating: 0, count: 8)), .flac)
        XCTAssertEqual(MusicLinkValidator.sniff(Data("ID3".utf8) + Data([3, 0, 0])), .mp3)
        XCTAssertEqual(MusicLinkValidator.sniff(Data([0xFF, 0xFB, 0x90, 0x00])), .mp3) // 裸帧同步
        XCTAssertEqual(MusicLinkValidator.sniff(Data("OggS".utf8) + Data(repeating: 0, count: 4)), .ogg)
        XCTAssertEqual(MusicLinkValidator.sniff(Data("RIFF\u{10}\0\0\0WAVE".utf8)), .wav)
        XCTAssertEqual(MusicLinkValidator.sniff(Data([0, 0, 0, 24]) + Data("ftypisom".utf8)), .m4a)
        XCTAssertEqual(MusicLinkValidator.sniff(Data("MAC ".utf8) + Data(repeating: 0, count: 4)), .ape)
        XCTAssertEqual(MusicLinkValidator.sniff(Data("KGMA".utf8) + Data(repeating: 0, count: 4)), .encryptedContainer(.kgma))
        XCTAssertEqual(MusicLinkValidator.sniff(Data()), .unrecognized)
        XCTAssertEqual(MusicLinkValidator.sniff(Data("fL".utf8)), .unrecognized)       // 头部不完整
        XCTAssertEqual(MusicLinkValidator.sniff(Data([0xFF, 0x00, 0x01])), .unrecognized) // 非帧同步
        XCTAssertEqual(MusicLinkValidator.sniff(Data("music/x-ogg-content-type-lie".utf8)), .unrecognized)
    }

    // MARK: HTTPS→HTTP 候选序列与回退政策（AC-009，FR-009）

    func testCandidateSequencePrefersHTTPSForRemoteHTTPOnly() throws {
        let http = try XCTUnwrap(URL(string: "http://dl.example/path/song.flac?k=1"))
        let https = try XCTUnwrap(URL(string: "https://dl.example/path/song.flac?k=1"))
        XCTAssertEqual(MusicLinkCandidates.sequence(for: http), [https, http]) // HTTPS 优先、原 HTTP 垫底
        XCTAssertEqual(MusicLinkCandidates.sequence(for: https), [https])      // 已是 HTTPS 不复制
        let file = try XCTUnwrap(URL(string: "file:///tmp/a.flac"))
        XCTAssertEqual(MusicLinkCandidates.sequence(for: file), [file])        // 本地地址不回退
    }

    func testHTTPFallbackOnlyForConnectionLayerFailures() {
        let connectionCases: [URLError.Code] = [.secureConnectionFailed, .serverCertificateHasBadDate,
                                                .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                                                .serverCertificateNotYetValid, .clientCertificateRejected,
                                                .clientCertificateRequired, .cannotConnectToHost]
        for code in connectionCases {
            XCTAssertTrue(MusicLinkCandidates.allowsHTTPFallback(URLError(code)), "\(code) 属证书/连接错误，允许回退")
        }
        let blockedCases: [Error] = [MusicLibraryError.http(403), MusicLibraryError.http(404), // HTTP 状态错误不回退
                                     URLError(.badServerResponse), URLError(.timedOut),
                                     URLError(.cannotFindHost), CancellationError()]
        for error in blockedCases {
            XCTAssertFalse(MusicLinkCandidates.allowsHTTPFallback(error), "\(error) 不允许回退")
        }
    }

    // MARK: 存储闸门：病态/加密不写 MusicURLCache（BR-003）

    private func makeDefaults() throws -> UserDefaults {
        let name = "MusicLinkValidatorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }

    private func song(_ key: String, site: MusicSite = .kg) -> CatalogItem {
        CatalogItem(site: site, kind: .song, key: key, title: "测试歌曲", subtitle: "歌手")
    }

    func testCacheRefusesMalformedAndEncryptedEntries() throws {
        let defaults = try makeDefaults(), cache = MusicURLCache(defaults: defaults)
        let item = song("probe")
        cache.store(url: try XCTUnwrap(URL(string: "https://aqqmusic.tc.qq.com/")), item: item, quality: "128k")
        XCTAssertNil(cache.url(for: item, quality: "128k")) // 探针裸域名不落缓存
        cache.store(url: try XCTUnwrap(URL(string: "https://dl.example/AIM00abc.mflac?guid=1")), item: item, quality: "128k")
        XCTAssertNil(cache.url(for: item, quality: "128k")) // 加密容器不落缓存
        let valid = try XCTUnwrap(URL(string: "https://cdn.example.com/song.flac?t=1"))
        cache.store(url: valid, item: item, quality: "128k")
        XCTAssertEqual(cache.url(for: item, quality: "128k"), valid) // 正常直链照常落缓存
    }
}

// MARK: 存储闸门：病态/加密取链结果在源池内拦截（BR-003，不落地播放）

@MainActor private final class GateTestHost: MusicScriptHosting {
    typealias Object = MusicScriptWire.Object
    var onScriptAction: ((Object) -> Void)?
    var sent: ((String, Object) -> Void)?
    let qualities = ["320k"]

    private let site = "kg"
    private let replyValue: String
    private let replyType: String?

    init(replyValue: String, replyType: String?) {
        self.replyValue = replyValue
        self.replyType = replyType
    }

    func loadScript(scriptInfo: Object) {
        onScriptAction?(["action": "init", "data": try! MusicScriptWire.encode(
            ["status": true, "info": ["sources": [site: ["actions": ["musicUrl", "lyric"], "qualitys": qualities] as Object]]])])
    }

    func sendAction(action: String, info: String) { sent?(action, try! MusicScriptWire.decode(info)) }

    func reply(_ request: Object, value: String, type: String?) {
        let action = (request["data"] as! Object)["action"] as! String
        var data: Object = [action == "lyric" ? "lyric" : "url": value]
        if action == "musicUrl", let type { data["type"] = type }
        onScriptAction?(["action": "response", "data": try! MusicScriptWire.encode(
            ["requestKey": request["requestKey"]!, "status": true,
             "result": ["source": site, "action": action, "data": data] as Object])])
    }

    func replyWithConfig(_ request: Object) { reply(request, value: replyValue, type: replyType) }

    func destroy() {}
}

@MainActor final class MusicLinkStoreGateTests: XCTestCase {
    private let item = CatalogItem(site: .kg, kind: .song, key: "key-1", title: "Title", subtitle: "Artist", album: "Album",
                                   fields: ["songmid": "632", "hash": "HASH", "albumId": "17", "interval": "03:12"])

    private func location() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("store.json")
    }

    /// 按启用顺序 Hand out 独立 host（一个 host 只能服务一个引擎会话）。
    private final class HostQueue {
        private var hosts: [GateTestHost]
        init(_ hosts: [GateTestHost]) { self.hosts = hosts }
        func next() -> GateTestHost? { hosts.isEmpty ? nil : hosts.removeFirst() }
    }

    private func makeStore(file: URL, hosts: [GateTestHost]) async throws -> (MusicScriptStore, [GateTestHost]) {
        let queue = HostQueue(hosts)
        let store = MusicScriptStore(file: file) { queue.next()! }
        for (index, host) in hosts.enumerated() {
            host.sent = { [weak host] _, request in host?.replyWithConfig(request) }
            try await store.enable(try MusicScript.preview(Data("/* @name Host\(index) */\nlx.on()".utf8), origin: "t\(index).js"))
        }
        return (store, hosts)
    }

    func testBareDomainProbeReplyIsRejectedWithMalformedVerdict() async throws {
        let file = try location()
        let bare = try XCTUnwrap(URL(string: "https://aqqmusic.tc.qq.com/"))
        let (store, _) = try await makeStore(file: file, hosts: [GateTestHost(replyValue: bare.absoluteString, replyType: "flac24bit")])
        defer { try? store.disable() }
        do {
            _ = try await store.musicURLInfo(for: item, quality: "320k", allowRotation: false)
            XCTFail("裸域名探针必须被拦截")
        } catch let error as MusicLinkValidationError {
            XCTAssertEqual(error.verdict, .malformed(url: bare, rule: .bareDomain))
        }
    }

    func testEncryptedContainerReplyIsRejectedWithFormatVerdict() async throws {
        let file = try location()
        let (store, _) = try await makeStore(file: file, hosts: [GateTestHost(replyValue: "https://dl.example/AIM00abc.mflac?guid=1", replyType: "master")])
        defer { try? store.disable() }
        do {
            _ = try await store.musicURL(for: item, quality: "320k") // 下载路径同样过闸
            XCTFail("加密容器地址必须被拦截")
        } catch let error as MusicLinkValidationError {
            guard case let .encrypted(url, format) = error.verdict else { return XCTFail("归因错误：\(error.verdict)") }
            XCTAssertEqual(url.absoluteString, "https://dl.example/AIM00abc.mflac?guid=1")
            XCTAssertEqual(format, .mflac)
        }
    }

    func testMalformedFirstSourceRotatesToNextEnabledSource() async throws {
        let file = try location()
        let first = GateTestHost(replyValue: "https://aqqmusic.tc.qq.com/", replyType: "flac24bit")
        let second = GateTestHost(replyValue: "https://cdn.example.com/second.flac?t=2", replyType: "320k")
        let (store, _) = try await makeStore(file: file, hosts: [first, second])
        defer { try? store.disable() }
        let resolved = try await store.musicURLInfo(for: item, quality: "320k", allowRotation: true)
        XCTAssertEqual(resolved.url.absoluteString, "https://cdn.example.com/second.flac?t=2") // 病态源被跳过，池内轮换落地次源
        XCTAssertEqual(resolved.source.name, "Host1")
    }

    func testLyricPathIsNotGatedByURLShape() async throws {
        let file = try location()
        let host = GateTestHost(replyValue: "https://aqqmusic.tc.qq.com/", replyType: nil) // 歌词回包是文本，同串不得误拦
        let queue = HostQueue([host])
        let store = MusicScriptStore(file: file) { queue.next()! }
        host.sent = { [weak host] _, request in host?.replyWithConfig(request) }
        try await store.enable(try MusicScript.preview(Data("/* @name HostL */\nlx.on()".utf8), origin: "l.js"))
        defer { try? store.disable() }
        let lyric = try await store.lyric(for: item)
        XCTAssertEqual(lyric, "https://aqqmusic.tc.qq.com/")
    }

    // MARK: 闸门错误终稿文案与源名归因（FR-007/FR-011，T3）

    /// verdict 契约不变（T2）；errorDescription 采用 T3 终稿（加密分类独立文案），
    /// 源池内抛出时注入源名，`MusicFallbackNotice.attributed` 组装「源名：原因」。
    func testGateErrorCarriesFinalCopyAndSourceAttribution() async throws {
        let file = try location()
        let encrypted = GateTestHost(replyValue: "https://dl.example/AIM00abc.mflac?guid=1", replyType: "master")
        let (store, _) = try await makeStore(file: file, hosts: [encrypted])
        defer { try? store.disable() }
        do {
            _ = try await store.musicURL(for: item, quality: "320k")
            XCTFail("加密容器地址必须被拦截")
        } catch let error as MusicLinkValidationError {
            XCTAssertEqual(error.errorDescription, "音源返回加密格式，无法播放。")
            XCTAssertEqual(error.sourceName, "Host0")
            XCTAssertEqual(MusicFallbackNotice.attributed(error), "Host0：音源返回加密格式，无法播放。")
        }
    }
}
