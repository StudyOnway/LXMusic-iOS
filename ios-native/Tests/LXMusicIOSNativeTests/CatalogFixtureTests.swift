import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import LXMusicIOSNative

final class CatalogFixtureTests: XCTestCase, @unchecked Sendable {
    func testRepeatedSearchReusesResultsWithoutMixingKeywords() async throws {
        actor Counter {
            var count = 0
            func next() -> Int { count += 1; return count }
        }
        let requests = Counter()
        let catalog = NativeCatalog { request in
            let n = await requests.next()
            return (Data("{\"abslist\":[{\"MUSICRID\":\"MUSIC_\(n)\",\"SONGNAME\":\"T\"}]}".utf8),
                    HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let first = try await catalog.search("first", site: .kw, kind: .song)
        let different = try await catalog.search("other", site: .kw, kind: .song)
        let again = try await catalog.search(" first ", site: .kw, kind: .song)
        XCTAssertEqual(again, first)
        XCTAssertNotEqual(different, first)
        let count = await requests.count
        XCTAssertEqual(count, 2)
    }

    private actor RequestCount {
        private(set) var count = 0
        func next() -> Int { count += 1; return count }
    }

    func testCatalogRecoversFromTransientDisconnectAndCachesOnlyThisShelf() async throws {
        let requests = RequestCount()
        let catalog = NativeCatalog { request in
            if await requests.next() == 1 { throw URLError(.notConnectedToInternet) }
            let url = try XCTUnwrap(request.url)
            let data = url.path.contains("bang")
                ? #"{"child":[{"source":"1","sourceid":"101","name":"Top"}]}"#
                : #"{"code":200,"data":{"data":[{"id":"102","name":"Mix"}]}}"#
            return (Data(data.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let boards = try await catalog.collections(.kw, kind: .board)
        let lists = try await catalog.collections(.kw, kind: .playlist)
        let again = try await catalog.collections(.kw, kind: .board)
        XCTAssertEqual(boards.map(\.title), ["Top"])
        XCTAssertEqual(lists.map(\.title), ["Mix"])
        XCTAssertEqual(again, boards)
        let count = await requests.count
        XCTAssertEqual(count, 3)
    }

    /// 路径切换（Wi-Fi↔蜂窝、VPN 隧道重建）会让连接期首跳失败：DNS 解析与主机连接
    /// 的瞬时码与断网码同属一族，第二次尝试即恢复；失败仍如实上抛，不吞错。
    func testConnectPhaseTransientErrorsRecoverOnSecondAttempt() async throws {
        for code in [URLError.Code.cannotFindHost, .dnsLookupFailed, .cannotConnectToHost] {
            let requests = RequestCount()
            let catalog = NativeCatalog { request in
                if await requests.next() == 1 { throw URLError(code) }
                return (Data(#"{"child":[{"source":"1","sourceid":"101","name":"Top"}]}"#.utf8),
                        HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            let boards = try await catalog.collections(.kw, kind: .board)
            XCTAssertEqual(boards.map(\.title), ["Top"], "\(code): 一次瞬时连接失败后应恢复")
            let count = await requests.count
            XCTAssertEqual(count, 2, "\(code): 恰好一次恢复尝试")
        }
    }

    /// 超时已消耗整个请求预算（15s），确定性慢或不可达重试只会倍增等待；
    /// TLS/参数类错误非瞬时。这些保持单次尝试、直接以「站点暂时不可用」上抛。
    func testTimeoutAndDeterministicTransportErrorsDoNotRetry() async throws {
        for code in [URLError.Code.timedOut, .secureConnectionFailed, .badURL] {
            let requests = RequestCount()
            let catalog = NativeCatalog { _ in
                _ = await requests.next()
                throw URLError(code)
            }
            do { _ = try await catalog.collections(.kw, kind: .board); XCTFail("Expected transport error") }
            catch { XCTAssertEqual(error as? NativeCatalogError, .unavailable) }
            let count = await requests.count
            XCTAssertEqual(count, 1)
        }
    }

    func testCatalogStopsAfterOneRecoveryAttemptAndDoesNotCacheFailure() async throws {
        let requests = RequestCount()
        let catalog = NativeCatalog { request in
            if await requests.next() < 3 { throw URLError(.networkConnectionLost) }
            return (Data(#"{"child":[]}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        do { _ = try await catalog.collections(.kw, kind: .board); XCTFail("Expected failure") }
        catch { XCTAssertEqual(error as? NativeCatalogError, .unavailable) }
        let count = await requests.count
        XCTAssertEqual(count, 2)
        let recovered = try await catalog.collections(.kw, kind: .board)
        XCTAssertTrue(recovered.isEmpty)
    }

    private func fixture(_ json: String, status: Int = 200, inspect: @escaping @Sendable (URLRequest) -> Void = { _ in }) -> NativeCatalog {
        NativeCatalog { request in
            inspect(request)
            let response = HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), response)
        }
    }

    func testCancellationAndPermanentTransportErrorsDoNotRetry() async throws {
        for code in [URLError.Code.cancelled, .secureConnectionFailed, .badURL] {
            let requests = RequestCount()
            let catalog = NativeCatalog { _ in
                _ = await requests.next()
                throw URLError(code)
            }
            do { _ = try await catalog.collections(.kw, kind: .board); XCTFail("Expected transport error") }
            catch {
                if code == .cancelled { XCTAssertTrue(error is CancellationError) }
                else { XCTAssertEqual(error as? NativeCatalogError, .unavailable) }
            }
            let count = await requests.count
            XCTAssertEqual(count, 1)
        }
    }

    func testCancelledCallerCannotStartARecoveryRequest() async throws {
        let started = expectation(description: "First transport attempt")
        let requests = RequestCount()
        let catalog = NativeCatalog { _ in
            _ = await requests.next()
            started.fulfill()
            throw URLError(.networkConnectionLost)
        }
        let task = Task { try await catalog.collections(.kw, kind: .board) }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        let count = await requests.count
        XCTAssertEqual(count, 1)
    }

    func testSongSearchPreservesResolverMetadataAndEncodesQuery() async throws {
        let cases: [(MusicSite, String, String, [String: String])] = [
            (.kw, #"{"abslist":[{"SONGNAME":"Title","MUSICRID":"MUSIC_17","DURATION":"193","ALBUMID":"12","N_MINFO":"level:p,bitrate:320,format:mp3,size:9Mb"}]}"#, "17", ["songmid":"17", "albumId":"12", "interval":"03:13"]),
            (.kg, #"{"status":1,"data":{"lists":[{"OriSongName":"Title","Audioid":18,"FileHash":"abc","HQFileHash":"def","HQFileSize":2097152,"AlbumID":12}]}}"#, "ABC", ["songmid":"18", "hash":"abc", "albumId":"12"]),
            (.tx, #"{"code":0,"req":{"code":0,"data":{"body":{"song":{"list":[{"title":"Title","id":19,"mid":"t19","file":{"media_mid":"m19","size_320mp3":4096},"album":{"mid":"a19"}}]}}}}}"#, "t19", ["songmid":"t19", "songId":"19", "strMediaMid":"m19", "albumMid":"a19"]),
            (.wy, #"{"code":200,"result":{"songs":[{"name":"Title","id":20,"dt":60000,"al":{"id":12},"h":{"size":2000}}]}}"#, "20", ["songmid":"20", "albumId":"12", "interval":"01:00"]),
            (.mg, #"{"code":"000000","songResultData":{"result":[{"id":"21","name":"Title","copyrightId":"c21","lyricUrl":"https://example.test/lrc","newRateFormats":[{"formatType":"HQ","size":"1048576"}]}]}}"#, "21", ["songmid":"21", "copyrightId":"c21", "lrcUrl":"https://example.test/lrc"])
        ]
        for (site, json, key, fields) in cases {
            let query = "C++ & 海#?"
            let api = fixture(json) { request in
                XCTAssertEqual(request.url?.scheme, "https")
                let args = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
                if let body = request.httpBody {
                    let json = try! JSONSerialization.jsonObject(with: body) as! CatalogRow
                    XCTAssertEqual(json.text("req.param.query"), query)
                } else { XCTAssertTrue(args.contains { $0.value?.contains(query) == true }) }
                XCTAssertFalse(request.url!.absoluteString.contains("C++"))
            }
            let items = try await api.search(query, site: site, kind: .song)
            let item = try XCTUnwrap(items.first)
            XCTAssertEqual(item.title, "Title"); XCTAssertEqual(item.key, key); XCTAssertEqual(item.site, site)
            for (field, value) in fields { XCTAssertEqual(item.fields[field], value, "\(site): \(field)") }
            let raw = Data(try XCTUnwrap(item.fields["_types"]).utf8)
            let qualities = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: [String: String]])
            XCTAssertNotNil(qualities["320k"])
            if site == .kg { XCTAssertEqual(qualities["320k"], ["size":"2.00M", "hash":"def"]) }
        }
    }

    func testHotWordsBySite() async throws {
        let cases: [(MusicSite, String)] = [
            (.kw, #"{"status":"ok","tagvalue":[{"key":"Hot"}]}"#),
            (.kg, #"{"status":1,"data":{"list":[{"keywords":[{"keyword":"Hot"},{"keyword":"Hot"}]}]}}"#),
            (.tx, #"{"code":0,"req":{"code":0,"data":{"vec_hotkey":[{"query":"Hot"}]}}}"#),
            (.wy, #"{"code":200,"data":{"itemList":[{"searchWord":"Hot"}]}}"#),
            (.mg, #"{"code":"000000","data":{"hotwords":[{"hotwordList":[{"resourceType":"video","word":"Skip"},{"resourceType":"song","word":"Hot"}]}]}}"#)
        ]
        for (site, json) in cases {
            let words = try await fixture(json).hot(site)
            XCTAssertEqual(words, ["Hot"], site.rawValue)
        }
    }

    func testBrowseAndOpenReturnedCollectionKeys() async throws {
        let cases: [(MusicSite, CatalogKind, String, String, String)] = [
            (.kw, .board, #"{"child":[{"source":"5","child":[{"source":"2","sourceid":"16","name":"Board"}]}]}"#, "16", #"{"musiclist":[{"id":1,"name":"Song"}]}"#),
            (.kg, .playlist, #"{"status":1,"data":{"params":{"total":1}},"special_db":[{"specialid":23,"specialname":"List"}]}"#, "23", #"{"status":1,"data":{"info":[{"audio_id":1,"filename":"Singer - Song","hash":"abc"}]}}"#),
            (.tx, .album, #"{"code":0,"req":{"code":0,"data":{"body":{"album":{"list":[{"albumMID":"a31","albumName":"Album"}]}}}}}"#, "a31", #"{"code":0,"req":{"code":0,"data":{"songList":[{"songInfo":{"mid":"m1","name":"Song"}}]}}}"#),
            (.wy, .artist, #"{"code":200,"result":{"artists":[{"id":41,"name":"Artist"}]}}"#, "41", #"{"code":200,"hotSongs":[{"id":1,"name":"Song"}]}"#),
            (.mg, .playlist, #"{"code":"000000","data":{"contents":[{"contents":[{"resType":"2021","resId":"51","txt":"List"},{"resType":"2006","resId":"52","txt":"Skip"}]}]}}"#, "51", #"{"code":"000000","data":{"songList":[{"songId":"1","copyrightId":"c1","songName":"Song"}]}}"#)
        ]
        for (site, kind, home, key, detail) in cases {
            let items: [CatalogItem]
            if kind == .album || kind == .artist { items = try await fixture(home).search("q", site: site, kind: kind) }
            else { items = try await fixture(home).collections(site, kind: kind) }
            XCTAssertEqual(items.map(\.key), [key]); XCTAssertEqual(items.first?.kind, kind)
            let tracks = try await fixture(detail) { request in
                XCTAssertTrue(request.url!.absoluteString.contains(key))
            }.tracks(try XCTUnwrap(items.first))
            XCTAssertEqual(tracks.map(\.title), ["Song"]); XCTAssertEqual(tracks.first?.kind, .song)
        }
    }

    func testEmptyIsNotMalformedOrUnavailable() async throws {
        for (site, json) in [(MusicSite.kw, #"{"TOTAL":"0","SHOW":"0"}"#), (.wy, #"{"code":200,"result":{"songCount":0}}"#), (.mg, #"{"code":"000000","songResultData":{"result":[]}}"#)] {
            let results = try await fixture(json).search("q", site: site, kind: .song)
            XCTAssertTrue(results.isEmpty)
        }
        let artist = try await fixture(#"{"status":1,"errcode":0,"data":null}"#).search("q", site: .kg, kind: .artist)
        XCTAssertTrue(artist.isEmpty)
        let failures: [(String, Int, NativeCatalogError)] = [
            ("<html>oops", 200, .malformed), ("{}", 200, .malformed), (#"{"code":200,"result":{"songs":[{}]}}"#, 200, .malformed),
            (#"{"code":200,"result":{"songs":{},"songCount":0}}"#, 200, .malformed), (#"{"code":403}"#, 200, .unavailable), ("{}", 503, .unavailable)
        ]
        for (json, status, expected) in failures {
            do { _ = try await fixture(json, status: status).search("q", site: .wy, kind: .song); XCTFail("Expected \(expected)") }
            catch { XCTAssertEqual(error as? NativeCatalogError, expected) }
        }
        let rejected = fixture(#"{"code":0,"req":{"code":2001,"data":{"body":{"song":{"list":[]}}}}}"#)
        do { _ = try await rejected.search("q", site: .tx, kind: .song); XCTFail("Expected provider rejection") }
        catch { XCTAssertEqual(error as? NativeCatalogError, .unavailable) }
        let offline = NativeCatalog { _ in throw URLError(.notConnectedToInternet) }
        do { _ = try await offline.hot(.mg); XCTFail("Expected offline") } catch { XCTAssertEqual(error as? NativeCatalogError, .offline) }
        let cancelled = NativeCatalog { _ in throw URLError(.cancelled) }
        do { _ = try await cancelled.hot(.wy); XCTFail("Expected cancellation") } catch { XCTAssertTrue(error is CancellationError) }
        let blank = try await offline.search("  \n", site: .kg, kind: .song)
        XCTAssertTrue(blank.isEmpty)
    }
}
