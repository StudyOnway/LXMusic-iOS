import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LXMusicIOSNative

// T9：专辑出版年份宽松解析、专辑最高音质推导与四站专辑详情年份接口
// （纯逻辑 + 真实响应样例 fixture，Foundation-only，Linux 可测）。
final class AlbumInfoTests: XCTestCase {
    // MARK: MusicAlbumYear.parse（宽松容错：日期串/时间戳秒或毫秒/纯年份/垃圾→nil）

    func testYearParsesFullDateStrings() {
        XCTAssertEqual(MusicAlbumYear.parse("2003-07-31"), "2003")          // QQ aDate / 酷我 pub 实样
        XCTAssertEqual(MusicAlbumYear.parse("2003-07-31 00:00:00"), "2003") // 酷狗 publishtime 实样
        XCTAssertEqual(MusicAlbumYear.parse("2003年7月31日"), "2003")
        XCTAssertEqual(MusicAlbumYear.parse(" 2019-06-18 "), "2019")        // 前后空白容忍
    }

    func testYearParsesUnixTimestampsInSecondAndMillisecond() {
        XCTAssertEqual(MusicAlbumYear.parse("1059580800"), "2003")     // 秒（QQ 曲目 pubtime 实样）
        XCTAssertEqual(MusicAlbumYear.parse("1119369600000"), "2005")  // 毫秒（网易 publishTime 实样）
        XCTAssertEqual(MusicAlbumYear.parse("2208988800"), "2040")
    }

    func testYearParsesPureYearAndRejectsOutOfRange() {
        XCTAssertEqual(MusicAlbumYear.parse("2003"), "2003")
        XCTAssertEqual(MusicAlbumYear.parse("2099"), "2099")
        XCTAssertNil(MusicAlbumYear.parse("9999"))
        XCTAssertNil(MusicAlbumYear.parse("1899"))
    }

    func testYearRejectsGarbageAndEmptyInput() {
        XCTAssertNil(MusicAlbumYear.parse(""))
        XCTAssertNil(MusicAlbumYear.parse("   "))
        XCTAssertNil(MusicAlbumYear.parse("N/A"))
        XCTAssertNil(MusicAlbumYear.parse("未知"))
        XCTAssertNil(MusicAlbumYear.parse("12345"))
        XCTAssertNil(MusicAlbumYear.parse("50"))
        XCTAssertNil(MusicAlbumYear.parse("4102444800"))  // 2100-01-01：越界时间戳
        XCTAssertNil(MusicAlbumYear.parse("-2208988800")) // 负时间戳（1900 前）
    }

    // MARK: MusicAlbumQuality（LX 协议 types → 最高档）

    private func song(_ types: String?) -> CatalogItem {
        var item = CatalogItem(site: .tx, kind: .song, key: "t", title: "歌")
        item.fields = types.map { ["types": $0] } ?? [:]
        return item
    }

    func testSingleTrackHighestTierRespectsRankOrder() {
        XCTAssertEqual(MusicAlbumQuality.highest(in: song(#"[{"type":"320k"},{"type":"flac"}]"#).fields), "flac")
        XCTAssertEqual(MusicAlbumQuality.highest(in: song(#"[{"type":"flac"},{"type":"flac24bit"}]"#).fields), "flac24bit")
        XCTAssertEqual(MusicAlbumQuality.highest(in: song(#"[{"type":"128k"}]"#).fields), "128k")
        XCTAssertEqual(MusicAlbumQuality.highest(in: song(#"[{"type":"flac24bit"},{"type":"128k"}]"#).fields), "flac24bit")
    }

    func testSingleTrackWithoutRecognizedTierReturnsNil() {
        XCTAssertNil(MusicAlbumQuality.highest(in: song(nil).fields))
        XCTAssertNil(MusicAlbumQuality.highest(in: song("[]").fields))
        XCTAssertNil(MusicAlbumQuality.highest(in: song(#"[{"type":"dolby"},{"type":"master"}]"#).fields))
        XCTAssertNil(MusicAlbumQuality.highest(in: song("not json").fields))
        XCTAssertNil(MusicAlbumQuality.highest(in: song(#"{"type":"flac"}"#).fields)) // 形状不对（对象而非数组）
    }

    func testAlbumHighestAcrossTracksAndAbsentBadge() {
        let low = song(#"[{"type":"128k"},{"type":"320k"}]"#)
        let mid = song(#"[{"type":"flac"}]"#)
        let high = song(#"[{"type":"flac24bit"}]"#)
        XCTAssertEqual(MusicAlbumQuality.highest(across: [low, mid, high]), "flac24bit")
        XCTAssertEqual(MusicAlbumQuality.highest(across: [low, mid]), "flac")
        XCTAssertNil(MusicAlbumQuality.highest(across: []))
        XCTAssertNil(MusicAlbumQuality.highest(across: [song(nil), song("[]")]))
        // 单曲无档只影响自身：有档曲目仍决定整张徽标。
        XCTAssertEqual(MusicAlbumQuality.highest(across: [song(nil), low]), "320k")
    }

    // MARK: AlbumInfoClient（四站 fixture：真实响应形状与端点）

    private actor Counter {
        private(set) var count = 0
        func next() { count += 1 }
        var value: Int { count }
    }

    private func responder(_ body: String, status: Int = 200, calls: Counter,
                           inspect: @escaping @Sendable (URLRequest) -> Void = { _ in }) -> NativeCatalog.Transport {
        { request in
            await calls.next()
            inspect(request)
            let response = HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
    }

    func testQQAlbumYearFromADateFixture() async throws {
        let calls = Counter()
        let client = AlbumInfoClient(transport: responder(
            #"{"code":0,"data":{"aDate":"2003-07-31","albummid":"cacheKeyQQ"}}"#, calls: calls) { request in
            XCTAssertTrue(request.url!.absoluteString.contains("fcg_v8_album_info_cp.fcg"))
            XCTAssertTrue(request.url!.query!.contains("albummid=cacheKeyQQ"))
        })
        let year = await client.publishYear(site: .tx, key: "cacheKeyQQ")
        XCTAssertEqual(year, "2003")
    }

    func testKugouAlbumYearFromPublishTimeFixture() async throws {
        let calls = Counter()
        let client = AlbumInfoClient(transport: responder(
            #"{"status":1,"error_code":0,"data":{"albumid":966846,"publishtime":"2003-07-31 00:00:00"}}"#, calls: calls) { request in
            XCTAssertTrue(request.url!.absoluteString.hasPrefix("https://mobiles.kugou.com/api/v3/album/info"))
            XCTAssertTrue(request.url!.query!.contains("albumid=966846"))
        })
        let year = await client.publishYear(site: .kg, key: "966846")
        XCTAssertEqual(year, "2003")
    }

    func testKuwoAlbumYearFromPubFixture() async throws {
        let calls = Counter()
        let client = AlbumInfoClient(transport: responder(
            #"{"albumid":"1293","name":"叶惠美","artist":"周杰伦","pub":"2003-07-31","songnum":11}"#, calls: calls) { request in
            XCTAssertTrue(request.url!.absoluteString.hasPrefix("https://search.kuwo.cn/r.s"))
            XCTAssertTrue(request.url!.query!.contains("stype=albuminfo"))
            XCTAssertTrue(request.url!.query!.contains("albumid=1293"))
        })
        let year = await client.publishYear(site: .kw, key: "1293")
        XCTAssertEqual(year, "2003")
    }

    func testNeteaseAlbumYearFromPublishTimeFixture() async throws {
        let calls = Counter()
        let client = AlbumInfoClient(transport: responder(
            #"{"code":200,"album":{"id":18922,"name":"音乐会","publishTime":1119369600000},"songs":[]}"#, calls: calls) { request in
            XCTAssertTrue(request.url!.absoluteString.contains("music.163.com/api/v1/album/18922"))
        })
        let year = await client.publishYear(site: .wy, key: "18922")
        XCTAssertEqual(year, "2005")
    }

    func testMiguAndInvalidKeysNeverRequest() async throws {
        let calls = Counter()
        let client = AlbumInfoClient(transport: responder(#"{}"#, calls: calls))
        let migu = await client.publishYear(site: .mg, key: "123")
        XCTAssertNil(migu)
        let empty = await client.publishYear(site: .tx, key: "")
        XCTAssertNil(empty)
        let local = await client.publishYear(site: .kw, key: "local:abc")
        XCTAssertNil(local)
        let count = await calls.value
        XCTAssertEqual(count, 0)
    }

    func testFailuresAreCachedShortTermAndDoNotRepeatRequests() async throws {
        let calls = Counter()
        let client = AlbumInfoClient(transport: responder("server error", status: 500, calls: calls))
        let first = await client.publishYear(site: .tx, key: "cacheKeyFail")
        XCTAssertNil(first)
        let second = await client.publishYear(site: .tx, key: "cacheKeyFail")
        XCTAssertNil(second)
        let count = await calls.value
        XCTAssertEqual(count, 1) // 失败短期缓存：第二次开合不再请求
    }

    func testSuccessesAreCachedShortTerm() async throws {
        let calls = Counter()
        let client = AlbumInfoClient(transport: responder(
            #"{"code":0,"data":{"aDate":"2003-07-31"}}"#, calls: calls))
        let first = await client.publishYear(site: .tx, key: "cacheKeyHit")
        XCTAssertEqual(first, "2003")
        let second = await client.publishYear(site: .tx, key: "cacheKeyHit")
        XCTAssertEqual(second, "2003")
        let count = await calls.value
        XCTAssertEqual(count, 1)
    }

    func testEmptyYearFieldDegradesToNil() async throws {
        let calls = Counter()
        let client = AlbumInfoClient(transport: responder(
            #"{"status":1,"data":{"albumid":1,"publishtime":""}}"#, calls: calls))
        let year = await client.publishYear(site: .kg, key: "cacheKeyEmpty")
        XCTAssertNil(year)
        let count = await calls.value
        XCTAssertEqual(count, 1)
    }
}
