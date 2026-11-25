import XCTest
@testable import LXMusicIOSNative

/// 口令编解码与文本提取（FR-010/011/013，T15 瘦身版）：固定格式逐字断言、五平台歌曲/
/// 专辑 round-trip（URL 只携带不可推导的平台参数）、显示名纯文本回填与旧格式兼容、
/// songmid=key 推导、残缺输入返回 nil（AC-018）。
final class MusicShareTokenTests: XCTestCase {
    // MARK: fixtures

    private func song(_ site: MusicSite, key: String, title: String = "晴天",
                      singer: String = "周杰伦", fields: [String: String] = [:]) -> CatalogItem {
        CatalogItem(site: site, kind: .song, key: key, title: title, subtitle: singer, fields: fields)
    }

    private func album(_ site: MusicSite, key: String, title: String = "叶惠美",
                       artist: String = "周杰伦") -> CatalogItem {
        CatalogItem(site: site, kind: .album, key: key, title: title, subtitle: artist)
    }

    /// 每个站点的 fields fixture、口令 URL 应编码的平台参数期望、以及逐字链接期望
    /// （瘦身版：songmid==key 可推导不入链——kw/wy 最短形；fixture 故意混入各站点
    /// 不需要的字段，断言只编码不可推导项）。
    private let songFixtures: [(site: MusicSite, fields: [String: String], encoded: [String: String], link: String)] = [
        (.kw, ["songmid": "6005", "hash": "kw不该编码", "duration": "269"], [:],
              "lxmusic://song?site=kw&key=KEY-kw"),
        (.kg, ["hash": "KGhashAbC123", "songmid": "audio9", "albumAudioId": "374384"], ["hash": "KGhashAbC123"],
              "lxmusic://song?site=kg&key=KEY-kg&hash=KGhashAbC123"),
        (.tx, ["songmid": "0039MnYb0qx6hV", "strMediaMid": "M5005001N002", "songId": "4830312"],
              ["strMediaMid": "M5005001N002"],
              "lxmusic://song?site=tx&key=KEY-tx&strMediaMid=M5005001N002"),
        (.wy, ["songmid": "186016", "albumId": "18885"], [:],
              "lxmusic://song?site=wy&key=KEY-wy"),
        (.mg, ["songmid": "1136650", "copyrightId": "699054prod", "contentId": "699054", "lrcUrl": "http://x"],
              ["copyrightId": "699054prod", "contentId": "699054"],
              "lxmusic://song?site=mg&key=KEY-mg&copyrightId=699054prod&contentId=699054"),
    ]

    // MARK: 歌曲 round-trip（FR-010 瘦身版）

    func testSongTokenRoundTripKeepsIdentityAndEncodablePlatformParams() throws {
        for fixture in songFixtures {
            let item = song(fixture.site, key: "KEY-\(fixture.site.rawValue)", fields: fixture.fields)
            let link = try XCTUnwrap(SongTokenLink(item: item), "\(fixture.site.rawValue) 生成失败")
            let url = try XCTUnwrap(link.url, "\(fixture.site.rawValue) 拼链接失败")
            XCTAssertEqual(url.absoluteString, fixture.link, "\(fixture.site.rawValue) 链接应逐字匹配瘦身格式")
            let decoded = try XCTUnwrap(SongTokenLink(url: url), "\(fixture.site.rawValue) 解析失败")
            // 瘦身 URL 不携带 name/singer：URL round-trip 只覆盖路由标识与平台参数；
            // 显示名经口令纯文本回填（extract）后应完整还原。
            XCTAssertEqual(decoded.site, link.site)
            XCTAssertEqual(decoded.key, link.key)
            XCTAssertEqual(decoded.fields, fixture.encoded, "\(fixture.site.rawValue) 平台参数不符")
            XCTAssertEqual(decoded.fingerprint, item.id)
            guard case .song(let fromText)? = ShareToken.extract(from: link.text) else {
                return XCTFail("\(fixture.site.rawValue) 口令应可从文本解析")
            }
            XCTAssertEqual(fromText, link, "\(fixture.site.rawValue) 经文本解析后应完整还原")
        }
    }

    func testSongShareTextMatchesFixedFormatVerbatim() throws {
        let link = try XCTUnwrap(SongTokenLink(item: song(.kw, key: "6005")))
        XCTAssertEqual(link.text,
                       "【落雪音乐】复制打开落雪音乐播放：《晴天》- 周杰伦 lxmusic://song?site=kw&key=6005")
    }

    /// 无歌手的条目：口令纯文本不再输出 "- 歌手" 段（解析侧也不会误提取）。
    func testSongShareTextWithoutSingerOmitsDashSegment() throws {
        let link = try XCTUnwrap(SongTokenLink(item: song(.kw, key: "6005", singer: "")))
        XCTAssertEqual(link.text,
                       "【落雪音乐】复制打开落雪音乐播放：《晴天》 lxmusic://song?site=kw&key=6005")
    }

    /// songmid 推导（还原侧）：新格式链接不携带 songmid，还原条目缺省取 key。
    func testSongmidFallsBackToKeyOnRestore() throws {
        for site in [MusicSite.kw, .tx, .wy] {
            let url = try XCTUnwrap(URL(string: "lxmusic://song?site=\(site.rawValue)&key=KEY1"))
            let link = try XCTUnwrap(SongTokenLink(url: url))
            XCTAssertEqual(link.catalogItem.fields["songmid"], "KEY1",
                           "\(site.rawValue) 还原时 songmid 应从 key 推导")
        }
    }

    // MARK: 旧格式兼容解析（URL 带 name/singer 仍可解析，显示名优先 URL）

    func testLegacyTokenWithNamesInURLStillParsesWithURLPriority() throws {
        let oldURL = try XCTUnwrap(URL(string:
            "lxmusic://song?site=kw&key=6005&name=%E6%99%B4%E5%A4%A9&singer=%E5%91%A8%E6%9D%B0%E4%BC%A6"))
        let link = try XCTUnwrap(SongTokenLink(url: oldURL))
        XCTAssertEqual(link.name, "晴天")
        XCTAssertEqual(link.singer, "周杰伦")

        // 纯文本与 URL 并存时以 URL 参数为准
        let text = "【改过的前缀：《备用名》- 备用歌手】\(oldURL.absoluteString)"
        guard case .song(let hit)? = ShareToken.extract(from: text) else { return XCTFail("旧口令应可解析") }
        XCTAssertEqual(hit.name, "晴天")
        XCTAssertEqual(hit.singer, "周杰伦")
    }

    /// 旧格式 URL 有 name 无 singer 时，歌手从口令纯文本回填。
    func testLegacyTokenMissingSingerFallsBackToPlainText() throws {
        let text = "《晴天》- 周杰伦 lxmusic://song?site=kw&key=6005&name=%E6%99%B4%E5%A4%A9"
        guard case .song(let hit)? = ShareToken.extract(from: text) else { return XCTFail("应可解析") }
        XCTAssertEqual(hit.name, "晴天", "URL name 优先")
        XCTAssertEqual(hit.singer, "周杰伦", "缺失歌手从纯文本回填")
    }

    // MARK: 新格式显示名提取（URL 无 name/singer，从口令纯文本回填）

    func testDisplayNamesExtractedFromPlainTextForSlimToken() throws {
        let withSinger = "【落雪音乐】复制打开落雪音乐播放：《晴天》- 周杰伦 lxmusic://song?site=kw&key=6005"
        guard case .song(let hit)? = ShareToken.extract(from: withSinger) else { return XCTFail("新口令应可解析") }
        XCTAssertEqual(hit.name, "晴天")
        XCTAssertEqual(hit.singer, "周杰伦")

        let withoutSinger = "《晴天》lxmusic://song?site=kw&key=6005"
        guard case .song(let noSinger)? = ShareToken.extract(from: withoutSinger) else { return XCTFail("应可解析") }
        XCTAssertEqual(noSinger.name, "晴天")
        XCTAssertEqual(noSinger.singer, "")
    }

    /// 裸链接（无纯文本上下文，onOpenURL 直开场景）也可解析：显示名为空、指纹不变。
    func testBareLinkParsesWithEmptyDisplayNames() throws {
        let url = try XCTUnwrap(URL(string: "lxmusic://song?site=kw&key=6005"))
        let link = try XCTUnwrap(SongTokenLink(url: url))
        XCTAssertEqual(link.name, "")
        XCTAssertEqual(link.singer, "")
        XCTAssertEqual(link.fingerprint, "kw:song:6005")
    }

    func testSongRequiredFieldsSkipEmptyValues() throws {
        let item = song(.tx, key: "k", fields: ["songmid": "", "strMediaMid": "M1"])
        let link = try XCTUnwrap(SongTokenLink(item: item))
        XCTAssertEqual(link.fields, ["strMediaMid": "M1"])
    }

    func testSongTokenRejectsWrongKindOrEmptyKey() {
        XCTAssertNil(SongTokenLink(item: album(.kw, key: "1")))
        XCTAssertNil(SongTokenLink(item: song(.kw, key: "")))
        XCTAssertNil(SongTokenLink(item: song(.kw, key: "1", title: "")))
    }

    // MARK: 专辑 round-trip（FR-011 瘦身版）

    func testAlbumTokenRoundTripKeepsIdentity() throws {
        let item = album(.tx, key: "0020eMsU")
        let link = try XCTUnwrap(AlbumTokenLink(item: item))
        let decoded = try XCTUnwrap(AlbumTokenLink(url: try XCTUnwrap(link.url)))
        XCTAssertEqual(decoded.site, .tx)
        XCTAssertEqual(decoded.key, "0020eMsU")
        XCTAssertEqual(decoded.fingerprint, item.id)
        // 瘦身后 URL 不携带专辑名；显示名从口令纯文本回填。
        guard case .album(let fromText)? = ShareToken.extract(from: link.text) else {
            return XCTFail("专辑口令应可从文本解析")
        }
        XCTAssertEqual(fromText.name, "叶惠美")
    }

    func testAlbumShareTextMatchesFixedFormatVerbatim() throws {
        let link = try XCTUnwrap(AlbumTokenLink(item: album(.tx, key: "0020eMsU")))
        XCTAssertEqual(link.url?.absoluteString, "lxmusic://album?site=tx&key=0020eMsU")
        XCTAssertEqual(link.text,
                       "【落雪音乐】复制打开落雪音乐查看专辑：《叶惠美》 lxmusic://album?site=tx&key=0020eMsU")
    }

    func testAlbumTokenRejectsWrongKindOrEmptyKeyOrTitle() {
        XCTAssertNil(AlbumTokenLink(item: song(.kw, key: "1")))
        XCTAssertNil(AlbumTokenLink(item: album(.kw, key: "")))
        XCTAssertNil(AlbumTokenLink(item: album(.kw, key: "1", title: "")))
    }

    // MARK: 任意文本提取（FR-013）

    func testExtractParsesSongTokenFromSurroundingText() throws {
        let link = try XCTUnwrap(SongTokenLink(item: song(.kg, key: "KEY", title: "月亮代表我的心",
                                                          singer: "邓丽君",
                                                          fields: ["hash": "KGhashAbC123"])))
        let text = "朋友分享：\(link.text) 别点这个 https://example.com lxmusic://playlist?site=kw&key=1"
        XCTAssertEqual(ShareToken.extract(from: text), .song(link))
    }

    func testExtractParsesAlbumTokenFromSurroundingText() throws {
        let link = try XCTUnwrap(AlbumTokenLink(item: album(.wy, key: "18885")))
        let text = "有人转发的消息：\(link.text)后缀"
        guard case .album(let parsed)? = ShareToken.extract(from: text) else {
            return XCTFail("应从文本中解析出专辑口令")
        }
        // 瘦身口令不携带专辑名；解析侧从口令纯文本回填专辑名（链接不携带艺人）。
        XCTAssertEqual(parsed.site, link.site)
        XCTAssertEqual(parsed.key, link.key)
        XCTAssertEqual(parsed.name, link.name)
    }

    func testExtractReturnsNilWithoutToken() {
        XCTAssertNil(ShareToken.extract(from: ""))
        XCTAssertNil(ShareToken.extract(from: "普通文本 https://example.com lxmusic://home"))
    }

    // MARK: 残缺输入（AC-018：缺 key 或 kind 未知返回 nil）

    func testMalformedLinksReturnNil() throws {
        XCTAssertNil(SongTokenLink(url: try XCTUnwrap(URL(string: "lxmusic://song?site=kw"))))              // 缺 key
        XCTAssertNil(SongTokenLink(url: try XCTUnwrap(URL(string: "lxmusic://song?site=qq&key=1&name=x")))) // 未知 site
        XCTAssertNil(SongTokenLink(url: try XCTUnwrap(URL(string: "https://song?site=kw&key=1"))))          // scheme 不符
        XCTAssertNil(AlbumTokenLink(url: try XCTUnwrap(URL(string: "lxmusic://song?site=kw&key=1"))))       // kind 不符
        XCTAssertNil(ShareTokenHit(url: try XCTUnwrap(URL(string: "lxmusic://playlist?site=kw&key=1"))))    // kind 未知
    }

    // MARK: 指纹（FR-014：site+kind+key）

    func testFingerprintEqualsCatalogItemId() throws {
        let songLink = try XCTUnwrap(SongTokenLink(item: song(.tx, key: "0039MnYb")))
        XCTAssertEqual(songLink.fingerprint, "tx:song:0039MnYb")
        XCTAssertEqual(songLink.fingerprint, song(.tx, key: "0039MnYb").id)
        let albumLink = try XCTUnwrap(AlbumTokenLink(item: album(.wy, key: "18885")))
        XCTAssertEqual(albumLink.fingerprint, "wy:album:18885")
    }
}
