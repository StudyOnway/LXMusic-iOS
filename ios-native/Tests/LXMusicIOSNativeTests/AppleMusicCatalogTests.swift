import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
#if canImport(MusicKit)
import MusicKit
#endif
@testable import LXMusicIOSNative

final class AppleMusicCatalogTests: XCTestCase, @unchecked Sendable {
    func testStorefrontAndTransportKeepCredentialFailuresDistinctFromEmptyResults() async throws {
        for error in [AppleMusicCatalogError.tokenUnavailable, .configurationRequired, .signInRequired, .privacyRequired] {
            for failStorefront in [true, false] {
                let catalog = NativeCatalog(appleMusic: AppleMusicCatalog(transport: { _ in
                    throw error
                }, storefront: {
                    if failStorefront { throw error }
                    return "cn"
                }))
                do {
                    _ = try await catalog.searchPage("test", site: .am, kind: .song)
                    XCTFail("Credential failure must not become empty results")
                } catch let actual { XCTAssertEqual(actual as? AppleMusicCatalogError, error) }
            }
        }
    }

    func testDownloadPageUsesOnlyApplesHTTPSCatalogPage() {
        let page = "https://music.apple.com/cn/album/sample/101?i=102"
        let item = AppleMusicCatalog.item(["id": "102", "attributes": ["url": page]], kind: .song)
        XCTAssertEqual(item.fields["appleMusicPage"], page)
        for invalid in ["javascript:alert(1)", "https://music.apple.com.example/song/1", "https://music.apple.com@example.org/", "https://foo@music.apple.com/", "http://music.apple.com/", "https://music.apple.com:8080/"] {
            XCTAssertNil(AppleMusicCatalog.musicPageURL(invalid))
        }
    }

    func testCatalogErrorPreservesCancellationAndOfflineState() {
        XCTAssertTrue(AppleMusicCatalog.catalogError(URLError(.cancelled)) is CancellationError)
        XCTAssertEqual(AppleMusicCatalog.catalogError(URLError(.notConnectedToInternet)) as? NativeCatalogError, .offline)
        XCTAssertEqual(AppleMusicCatalog.catalogError(URLError(.timedOut)) as? NativeCatalogError, .unavailable)
    }

    #if canImport(MusicKit)
    func testMusicKitTokenErrorsHaveActionableCategories() {
        let cases: [(MusicTokenRequestError, AppleMusicCatalogError)] = [
            (.unknown, .tokenUnavailable), (.developerTokenRequestFailed, .configurationRequired),
            (.userNotSignedIn, .signInRequired), (.privacyAcknowledgementRequired, .privacyRequired),
            (.permissionDenied, .accessDenied), (.userTokenRevoked, .accessDenied),
            (.userTokenRequestFailed, .tokenUnavailable)
        ]
        for (input, expected) in cases {
            XCTAssertEqual(AppleMusicCatalog.catalogError(input) as? AppleMusicCatalogError, expected)
        }
    }
    #endif
    private static let song = #"{"id":"101","type":"songs","attributes":{"name":"Sample (Live)","artistName":"Artist","albumName":"Album","durationInMillis":182990,"releaseDate":"2025-03-04","isrc":"TEST00000001","artwork":{"url":"https://example.com/{w}x{h}.jpg"},"previews":[{"url":"https://example.com/audio.m4a"}],"playParams":{"id":"101"}},"relationships":{"artists":{"data":[{"id":"201","type":"artists"}]},"albums":{"data":[{"id":"301","type":"albums"}]}}}"#

    private func client(_ json: String, status: Int = 200,
                        inspect: @escaping @Sendable (URL) -> Void = { _ in }) -> NativeCatalog {
        NativeCatalog(appleMusic: AppleMusicCatalog(transport: { request in
            let url = try XCTUnwrap(request.url)
            inspect(url)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }, storefront: { "US" }))
    }

    func testSearchMapsMetadataWithoutPlaybackAndCapsPageSize() async throws {
        let catalog = client("{\"results\":{\"songs\":{\"data\":[\(Self.song)]}}}") { url in
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(url.path, "/v1/catalog/us/search")
            XCTAssertEqual(query.first { $0.name == "term" }?.value, "A+B 中文")
            XCTAssertEqual(query.first { $0.name == "limit" }?.value, "25")
        }
        let result = try await catalog.searchPage(" A+B 中文 ", site: .am, kind: .song)
        let song = try XCTUnwrap(result.items.first)
        XCTAssertEqual(song.id, "am:song:101")
        XCTAssertEqual(song.title, "Sample (Live)")
        XCTAssertEqual(song.fields["artistId"], "201")
        XCTAssertEqual(song.fields["albumId"], "301")
        XCTAssertEqual(song.fields["duration"], "182")
        XCTAssertEqual(song.fields["interval"], "03:02")
        XCTAssertEqual(song.fields["storefront"], "us")
        XCTAssertEqual(song.artwork?.absoluteString, "https://example.com/600x600.jpg")
        XCTAssertFalse(song.fields.values.contains { $0.contains("audio.m4a") })
        XCTAssertNil(song.fields["types"])
        XCTAssertFalse(result.hasMore)
    }

    func testAllSearchKindsAndMissingResultType() async throws {
        for (kind, resource) in [(CatalogKind.song, "songs"), (.album, "albums"), (.artist, "artists")] {
            let catalog = client("{\"results\":{\"\(resource)\":{\"data\":[{\"id\":\"1\",\"type\":\"\(resource)\",\"attributes\":{\"name\":\"Result\"}}]}}}") { url in
                XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "types" }?.value, resource)
            }
            let result = try await catalog.search("sample", site: .am, kind: kind)
            XCTAssertEqual(result.map(\.kind), [kind])
        }
        let empty = try await client(#"{"results":{}}"#).searchPage("none", site: .am, kind: .song)
        XCTAssertTrue(empty.items.isEmpty)
        XCTAssertFalse(empty.hasMore)
    }

    func testRelationshipPagingFollowsOpaqueCursorPastFilteredVideos() async throws {
        actor Requests {
            var count = 0
            func next() -> Int { count += 1; return count }
        }
        let requests = Requests()
        let catalog = NativeCatalog(appleMusic: AppleMusicCatalog(transport: { request in
            let url = try XCTUnwrap(request.url)
            let n = await requests.next()
            let json: String
            if n == 1 {
                XCTAssertEqual(url.path, "/v1/catalog/us/playlists/pl.test/tracks")
                XCTAssertNil(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "include" })
                json = #"{"data":[{"id":"video","type":"music-videos"}],"next":"/v1/catalog/us/playlists/pl.test/tracks?offset=opaque-token&limit=30"}"#
            } else {
                XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "offset" }?.value, "opaque-token")
                json = "{\"data\":[\(Self.song)]}"
            }
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, storefront: { "us" }))
        let list = CatalogItem(site: .am, kind: .playlist, key: "pl.test", title: "List")
        let first = try await catalog.tracksPage(list)
        XCTAssertTrue(first.items.isEmpty)
        XCTAssertTrue(first.hasMore)
        let second = try await catalog.tracksPage(list, query: .init(page: 2))
        XCTAssertEqual(second.items.map(\.key), ["101"])
        XCTAssertFalse(second.hasMore)
    }

    func testChartsAndPublicPlaylistsAreCatalogCollections() async throws {
        let boards = try await client(#"{"results":{"songs":[{"chart":"most-played","name":"Top Songs","data":[]}]}}"#)
            .collections(.am, kind: .board)
        XCTAssertEqual(boards.map(\.key), ["most-played"])
        let songs = try await client("{\"results\":{\"songs\":[{\"chart\":\"most-played\",\"data\":[\(Self.song)]}]}}")
            .tracks(try XCTUnwrap(boards.first))
        XCTAssertEqual(songs.map(\.key), ["101"])
        let lists = try await client(#"{"results":{"playlists":[{"chart":"most-played","data":[{"id":"pl.test","type":"playlists","attributes":{"name":"List","curatorName":"Curator"}}]}]}}"#)
            .collections(.am, kind: .playlist)
        XCTAssertEqual(lists.map(\.kind), [.playlist])
        XCTAssertEqual(lists.first?.subtitle, "Curator")
    }

    func testArtistAndAlbumTracksUseTheirRelationships() async throws {
        for (kind, path) in [(CatalogKind.artist, "artists/1/view/top-songs"), (.album, "albums/1/tracks")] {
            let catalog = client("{\"data\":[\(Self.song)]}") { url in
                XCTAssertEqual(url.path, "/v1/catalog/us/" + path)
                XCTAssertNil(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "include" })
            }
            let songs = try await catalog.tracks(CatalogItem(site: .am, kind: kind, key: "1", title: "Name"))
            XCTAssertEqual(songs.count, 1)
        }
    }

    func testSongAlbumArtistAndPlaylistDetails() async throws {
        for (kind, resource) in [(CatalogKind.song, "songs"), (.album, "albums"), (.artist, "artists"), (.playlist, "playlists")] {
            let catalog = client("{\"data\":[{\"id\":\"1\",\"type\":\"\(resource)\",\"attributes\":{\"name\":\"Detail\",\"releaseDate\":\"2024-01-01\"}}]}") { url in
                XCTAssertEqual(url.path, "/v1/catalog/us/\(resource)/1")
            }
            let result = try await catalog.detail(CatalogItem(site: .am, kind: kind, key: "1", title: "Old"))
            XCTAssertEqual(result.title, "Detail")
            XCTAssertEqual(result.fields["publishTime"], "2024-01-01")
        }
    }

    func testHTTPFailuresAndMalformedResponsesAreNotEmptyResults() async throws {
        for (json, status, expected) in [("{}", 500, NativeCatalogError.unavailable),
                                         ("{}", 200, .malformed),
                                         (#"{"errors":[]}"#, 200, .unavailable),
                                         (#"{"results":{"songs":{"data":[{"id":"1","type":"songs"}]}}}"#, 200, .malformed)] {
            do { _ = try await client(json, status: status).search("a", site: .am, kind: .song); XCTFail("Expected error") }
            catch { XCTAssertEqual(error as? NativeCatalogError, expected) }
        }
        for code in [401, 403] {
            do { _ = try await client("{}", status: code).search("a", site: .am, kind: .song); XCTFail("Expected error") }
            catch { XCTAssertEqual(error as? AppleMusicCatalogError, .configurationRequired) }
        }
    }

    func testUnauthorisedRequestsAndCancellationNeverBecomeEmptyResults() async throws {
        for cancelled in [false, true] {
            let catalog = NativeCatalog(appleMusic: AppleMusicCatalog(transport: { _ in
                XCTFail("No transport before storefront authorization")
                throw NativeCatalogError.unavailable
            }, storefront: {
                if cancelled { throw CancellationError() }
                throw AppleMusicCatalogError.authorizationRequired
            }))
            do { _ = try await catalog.search("a", site: .am, kind: .song); XCTFail("Expected error") }
            catch {
                if cancelled { XCTAssertTrue(error is CancellationError) }
                else { XCTAssertEqual(error as? AppleMusicCatalogError, .authorizationRequired) }
            }
        }
    }

    func testNextLinkCannotEscapeCatalogOrChangeOperation() throws {
        let initial = URL(string: "https://api.music.apple.com/v1/catalog/us/search?term=test")!
        XCTAssertNoThrow(try AppleMusicCatalog.nextURL("/v1/catalog/us/search?offset=25", initial: initial))
        for next in ["https://example.com/v1/catalog/us/search", "http://api.music.apple.com/v1/catalog/us/search",
                     "/v1/me/library/songs", "/v1/catalog/us/playlists", "https://user@api.music.apple.com/v1/catalog/us/search"] {
            XCTAssertThrowsError(try AppleMusicCatalog.nextURL(next, initial: initial))
        }
    }

    func testSavedStorefrontAndPageRecoveryWithoutExistingCursor() async throws {
        actor Requests {
            var paths: [String] = []
            func add(_ url: URL) -> Int { paths.append(url.absoluteString); return paths.count }
        }
        let requests = Requests()
        let catalog = NativeCatalog(appleMusic: AppleMusicCatalog(transport: { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.path, "/v1/catalog/jp/albums/1/tracks")
            XCTAssertNil(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "include" })
            let number = await requests.add(url)
            let json = number == 1
                ? #"{"data":[],"next":"/v1/catalog/jp/albums/1/tracks?offset=cursor"}"#
                : "{\"data\":[\(Self.song)]}"
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, storefront: { "us" }))
        let album = CatalogItem(site: .am, kind: .album, key: "1", title: "Album", fields: ["storefront": "jp"])
        let second = try await catalog.tracksPage(album, query: .init(page: 2))
        XCTAssertEqual(second.items.first?.fields["storefront"], "jp")
        let paths = await requests.paths
        XCTAssertEqual(paths.count, 2)
        XCTAssertTrue(paths[1].contains("offset=cursor"))
    }

    func testRepeatedNextCursorIsRejected() async throws {
        let catalog = client(#"{"results":{"songs":{"data":[],"next":"/v1/catalog/us/search?term=a&offset=cursor"}}}"#)
        let first = try await catalog.searchPage("a", site: .am, kind: .song)
        XCTAssertTrue(first.hasMore)
        do { _ = try await catalog.searchPage("a", site: .am, kind: .song, query: .init(page: 2)); XCTFail("Expected repeated cursor error") }
        catch { XCTAssertEqual(error as? NativeCatalogError, .malformed) }
    }

    func testInvalidStorefrontAndIDsDoNotReachTransport() async throws {
        let catalog = NativeCatalog(appleMusic: AppleMusicCatalog(transport: { _ in
            XCTFail("Invalid id must not reach transport")
            throw NativeCatalogError.unavailable
        }, storefront: { "us" }))
        do { _ = try await catalog.detail(CatalogItem(site: .am, kind: .song, key: "../me", title: "Bad")); XCTFail("Expected error") }
        catch { XCTAssertEqual(error as? NativeCatalogError, .malformed) }
        let badCountry = NativeCatalog(appleMusic: AppleMusicCatalog(transport: { _ in
            XCTFail("Invalid storefront must not reach transport")
            throw NativeCatalogError.unavailable
        }, storefront: { "us/../../me" }))
        do { _ = try await badCountry.search("a", site: .am, kind: .song); XCTFail("Expected error") }
        catch { XCTAssertEqual(error as? NativeCatalogError, .malformed) }
    }

    private func genreClient(_ json: String, status: Int = 200,
                             inspect: @escaping @Sendable (URL) -> Void = { _ in }) -> AppleMusicCatalog {
        AppleMusicCatalog(transport: { request in
            let url = try XCTUnwrap(request.url)
            inspect(url)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }, storefront: { "US" })
    }

    func testGenresParseLocalizedNamesInResponseOrder() async throws {
        let catalog = genreClient(#"{"data":[{"id":"701","type":"genres","attributes":{"name":"流行"}},{"id":"702","type":"genres","attributes":{"name":"Rock"}},{"id":"703","type":"genres","attributes":{"name":"古典"}}]}"#) { url in
            XCTAssertEqual(url.path, "/v1/catalog/us/genres")
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "limit" }?.value, "30")
        }
        let result = try await catalog.genres()
        XCTAssertEqual(result.items.map(\.id), ["701", "702", "703"])
        XCTAssertEqual(result.items.map(\.name), ["流行", "Rock", "古典"])
        XCTAssertFalse(result.hasMore)
        let empty = try await genreClient(#"{"data":[]}"#).genres()
        XCTAssertTrue(empty.items.isEmpty)
        XCTAssertFalse(empty.hasMore)
    }

    func testGenresPagingFollowsOffsetFromNextLink() async throws {
        actor Requests {
            var count = 0
            func next() -> Int { count += 1; return count }
        }
        let requests = Requests()
        let catalog = AppleMusicCatalog(transport: { request in
            let url = try XCTUnwrap(request.url)
            let n = await requests.next()
            let json: String
            if n == 1 {
                XCTAssertEqual(url.path, "/v1/catalog/us/genres")
                json = #"{"data":[{"id":"701","type":"genres","attributes":{"name":"流行"}}],"next":"/v1/catalog/us/genres?offset=30&limit=30"}"#
            } else {
                XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "offset" }?.value, "30")
                json = #"{"data":[{"id":"702","type":"genres","attributes":{"name":"Rock"}}]}"#
            }
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, storefront: { "us" })
        let first = try await catalog.genres()
        XCTAssertEqual(first.items.map(\.id), ["701"])
        XCTAssertTrue(first.hasMore)
        let second = try await catalog.genres(query: .init(page: 2))
        XCTAssertEqual(second.items.map(\.id), ["702"])
        XCTAssertEqual(second.items.map(\.name), ["Rock"])
        XCTAssertFalse(second.hasMore)
    }

    func testGenresRepeatedCursorIsRejected() async throws {
        let catalog = genreClient(#"{"data":[{"id":"701","type":"genres","attributes":{"name":"流行"}}],"next":"/v1/catalog/us/genres?offset=30&limit=30"}"#)
        let first = try await catalog.genres()
        XCTAssertTrue(first.hasMore)
        do { _ = try await catalog.genres(query: .init(page: 2)); XCTFail("Expected repeated cursor error") }
        catch { XCTAssertEqual(error as? NativeCatalogError, .malformed) }
    }

    func testGenresFailuresKeepExistingErrorClassification() async throws {
        let offline = AppleMusicCatalog(transport: { _ in throw URLError(.notConnectedToInternet) }, storefront: { "us" })
        do { _ = try await offline.genres(); XCTFail("Expected offline error") }
        catch { XCTAssertEqual(error as? NativeCatalogError, .offline) }
        let token = AppleMusicCatalog(transport: { _ in throw AppleMusicCatalogError.tokenUnavailable }, storefront: { "us" })
        do { _ = try await token.genres(); XCTFail("Expected token error") }
        catch { XCTAssertEqual(error as? AppleMusicCatalogError, .tokenUnavailable) }
        for cancelled in [false, true] {
            let catalog = AppleMusicCatalog(transport: { _ in
                XCTFail("No transport when storefront fails")
                throw NativeCatalogError.unavailable
            }, storefront: {
                if cancelled { throw CancellationError() }
                throw AppleMusicCatalogError.authorizationRequired
            })
            do { _ = try await catalog.genres(); XCTFail("Expected error") }
            catch {
                if cancelled { XCTAssertTrue(error is CancellationError) }
                else { XCTAssertEqual(error as? AppleMusicCatalogError, .authorizationRequired) }
            }
        }
        let invalid = AppleMusicCatalog(transport: { _ in
            XCTFail("Invalid query must not reach transport")
            throw NativeCatalogError.unavailable
        }, storefront: { "us" })
        do { _ = try await invalid.genres(query: .init(page: 0)); XCTFail("Expected error") }
        catch { XCTAssertEqual(error as? NativeCatalogError, .malformed) }
        for (json, status, expected) in [("{}", 500, NativeCatalogError.unavailable),
                                         ("{}", 200, .malformed),
                                         (#"{"errors":[]}"#, 200, .unavailable),
                                         (#"{"data":[{"id":"701","type":"genres","attributes":{}}]}"#, 200, .malformed),
                                         (#"{"data":[{"id":"701","type":"songs","attributes":{"name":"Wrong"}}]}"#, 200, .malformed)] {
            do { _ = try await genreClient(json, status: status).genres(); XCTFail("Expected error") }
            catch { XCTAssertEqual(error as? NativeCatalogError, expected) }
        }
        for code in [401, 403] {
            do { _ = try await genreClient("{}", status: code).genres(); XCTFail("Expected error") }
            catch { XCTAssertEqual(error as? AppleMusicCatalogError, .configurationRequired) }
        }
    }

    func testPlaylistCategoriesRouteToGenresInResponseOrder() async throws {
        let catalog = client(#"{"data":[{"id":"702","type":"genres","attributes":{"name":"Rock"}},{"id":"701","type":"genres","attributes":{"name":"流行"}},{"id":"703","type":"genres","attributes":{"name":"古典"}}]}"#) { url in
            XCTAssertEqual(url.path, "/v1/catalog/us/genres")
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "limit" }?.value, "100")
        }
        let categories = try await catalog.categories(.am, kind: .playlist)
        // BR-001：顺序为 Apple 返回顺序（夹具故意非字母序），名称为响应本地化文本。
        XCTAssertEqual(categories.map(\.id), ["702", "701", "703"])
        XCTAssertEqual(categories.map(\.name), ["Rock", "流行", "古典"])
    }

    func testBoardCategoriesLeadWithFixedChartsThenGenreChartsInResponseOrder() async throws {
        let catalog = client(#"{"data":[{"id":"702","type":"genres","attributes":{"name":"Rock"}},{"id":"701","type":"genres","attributes":{"name":"流行"}}]}"#) { url in
            XCTAssertEqual(url.path, "/v1/catalog/us/genres")
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "limit" }?.value, "100")
        }
        let categories = try await catalog.categories(.am, kind: .board)
        // 固定三类 id 供榜单请求参数映射；流派歌曲榜 id 带 genre. 前缀，顺序为 Apple 返回顺序。
        XCTAssertEqual(categories.map(\.id),
                       ["most-played-songs", "most-played-albums", "daily-global-top-charts", "genre.702", "genre.701"])
        XCTAssertEqual(categories.map(\.name), ["热门歌曲", "热门专辑", "每日全球", "Rock", "流行"])
        // 分类 id 稳定：同夹具重复请求结果一致，供后续榜单请求稳定映射。
        let again = try await catalog.categories(.am, kind: .board)
        XCTAssertEqual(again, categories)
    }

    func testBoardCategoriesPropagateGenreFailuresAndKeepFixedChartsOnEmptyGenres() async throws {
        do {
            _ = try await client("{}", status: 500).categories(.am, kind: .board)
            XCTFail("genres failure must not become empty board categories")
        } catch { XCTAssertEqual(error as? NativeCatalogError, .unavailable) }
        do {
            _ = try await client("{}", status: 200).categories(.am, kind: .board)
            XCTFail("malformed genres must not become empty board categories")
        } catch { XCTAssertEqual(error as? NativeCatalogError, .malformed) }
        let fixedOnly = try await client(#"{"data":[]}"#).categories(.am, kind: .board)
        XCTAssertEqual(fixedOnly.map(\.id), ["most-played-songs", "most-played-albums", "daily-global-top-charts"])
        XCTAssertEqual(fixedOnly.map(\.name), ["热门歌曲", "热门专辑", "每日全球"])
    }

    // 流派歌单分类：charts genre×playlists 在部分店面 404，改按流派本地化名搜索 types=playlists；
    // term 原样传递（含"/"等符号），每页 limit 封顶 25，无 genre/chart 参数。
    func testGenrePlaylistCategorySearchesByLocalizedNameVerbatim() async throws {
        for (category, name) in [("701", "流行"), ("1129", "Hip-Hop/Rap")] {
            let catalog = client(#"{"results":{}}"#) { url in
                XCTAssertEqual(url.path, "/v1/catalog/us/search", category)
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
                XCTAssertEqual(query.first { $0.name == "term" }?.value, name, category)
                XCTAssertEqual(query.first { $0.name == "types" }?.value, "playlists", category)
                XCTAssertEqual(query.first { $0.name == "limit" }?.value, "25", category)
                XCTAssertNil(query.first { $0.name == "genre" }, category)
                XCTAssertNil(query.first { $0.name == "chart" }, category)
            }
            // Apple 无结果时省略所请求类型 → 空页（UI 空态＋重试沿用现有呈现）。
            let empty = try await catalog.collectionsPage(.am, kind: .playlist,
                query: CatalogQuery(page: 1, category: category, genreName: name))
            XCTAssertTrue(empty.items.isEmpty, category)
            XCTAssertFalse(empty.hasMore, category)
        }
    }

    func testGenrePlaylistCategorySearchPagesFollowNextToTheEnd() async throws {
        actor Requests {
            var count = 0
            func next() -> Int { count += 1; return count }
        }
        let requests = Requests()
        let pages: [String] = [
            #"{"results":{"playlists":{"data":[{"id":"pl.1","type":"playlists","attributes":{"name":"List One","curatorName":"Curator"}}],"next":"/v1/catalog/us/search?term=Rock&types=playlists&limit=25&offset=opaque-cursor"}}}"#,
            #"{"results":{"playlists":{"data":[{"id":"pl.2","type":"playlists","attributes":{"name":"List Two"}}],"next":"/v1/catalog/us/search?term=Rock&types=playlists&limit=25&offset=opaque-cursor-2"}}}"#,
            #"{"results":{"playlists":{"data":[{"id":"pl.3","type":"playlists","attributes":{"name":"List Three"}}]}}}"#
        ]
        let catalog = NativeCatalog(appleMusic: AppleMusicCatalog(transport: { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            let n = await requests.next()
            XCTAssertEqual(url.path, "/v1/catalog/us/search")
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "term" }?.value, "Rock")
            XCTAssertEqual(query.first { $0.name == "types" }?.value, "playlists")
            if n > 1 {
                XCTAssertEqual(query.first { $0.name == "offset" }?.value, n == 2 ? "opaque-cursor" : "opaque-cursor-2")
            }
            // 超出夹具页数的意外请求得到空体，测试干净失败而非越界崩溃。
            return (Data((n <= pages.count ? pages[n - 1] : "").utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, storefront: { "us" }))
        let first = try await catalog.collectionsPage(.am, kind: .playlist,
            query: CatalogQuery(page: 1, category: "702", genreName: "Rock"))
        XCTAssertEqual(first.items.map(\.key), ["pl.1"])
        XCTAssertEqual(first.items.first?.subtitle, "Curator")
        XCTAssertEqual(first.items.first?.fields["storefront"], "us")
        XCTAssertTrue(first.hasMore)
        let second = try await catalog.collectionsPage(.am, kind: .playlist,
            query: CatalogQuery(page: 2, category: "702", genreName: "Rock"))
        XCTAssertEqual(second.items.map(\.key), ["pl.2"])
        XCTAssertTrue(second.hasMore)
        let last = try await catalog.collectionsPage(.am, kind: .playlist,
            query: CatalogQuery(page: 3, category: "702", genreName: "Rock"))
        XCTAssertEqual(last.items.map(\.key), ["pl.3"])
        XCTAssertFalse(last.hasMore)
        let count = await requests.count
        XCTAssertEqual(count, 3)
    }

    func testPlaylistCategoryWithoutIdKeepsOverallMostPlayedChart() async throws {
        let catalog = client(#"{"results":{"playlists":[{"chart":"most-played","data":[{"id":"pl.9","type":"playlists","attributes":{"name":"Overall"}}]}]}}"#) { url in
            XCTAssertEqual(url.path, "/v1/catalog/us/charts")
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "types" }?.value, "playlists")
            XCTAssertEqual(query.first { $0.name == "chart" }?.value, "most-played")
            XCTAssertNil(query.first { $0.name == "genre" })
            XCTAssertNil(query.first { $0.name == "term" })
        }
        let result = try await catalog.collectionsPage(.am, kind: .playlist, query: CatalogQuery(page: 1))
        XCTAssertEqual(result.items.map(\.key), ["pl.9"])
        // UI 会无条件随分类传入名称；空 category（“全部歌单”）不受其影响，仍走 most-played 总榜。
        let named = try await catalog.collectionsPage(.am, kind: .playlist,
            query: CatalogQuery(page: 1, genreName: "全部歌单"))
        XCTAssertEqual(named.items.map(\.key), ["pl.9"])
    }

    func testGenreCategoryAndChartFailuresAndEmptyResultsArePropagatedNotSilent() async throws {
        do {
            _ = try await client("{}", status: 500).categories(.am, kind: .playlist)
            XCTFail("genres failure must not become empty categories")
        } catch { XCTAssertEqual(error as? NativeCatalogError, .unavailable) }
        do {
            _ = try await client("{}", status: 200).categories(.am, kind: .playlist)
            XCTFail("malformed genres must not become empty categories")
        } catch { XCTAssertEqual(error as? NativeCatalogError, .malformed) }
        let empty = try await client(#"{"data":[]}"#).categories(.am, kind: .playlist)
        XCTAssertTrue(empty.isEmpty)
        let emptyChart = try await client(#"{"results":{"playlists":[{"chart":"most-played","data":[]}]}}"#)
            .collectionsPage(.am, kind: .playlist, query: CatalogQuery(page: 1))
        XCTAssertTrue(emptyChart.items.isEmpty)
        XCTAssertFalse(emptyChart.hasMore)
        do {
            _ = try await client("{}", status: 500).collectionsPage(.am, kind: .playlist,
                query: CatalogQuery(page: 1, category: "701", genreName: "流行"))
            XCTFail("genre search failure must not become empty results")
        } catch { XCTAssertEqual(error as? NativeCatalogError, .unavailable) }
        let guarded = NativeCatalog(appleMusic: AppleMusicCatalog(transport: { _ in
            XCTFail("Missing genre name must not reach transport")
            throw NativeCatalogError.unavailable
        }, storefront: { "us" }))
        for name in ["", "   "] {
            do {
                _ = try await guarded.collectionsPage(.am, kind: .playlist,
                    query: CatalogQuery(page: 1, category: "701", genreName: name))
                XCTFail("Expected missing genre name error")
            } catch { XCTAssertEqual(error as? NativeCatalogError, .malformed, name) }
        }
    }

    func testBoardCategoriesRequestChartsByCategoryAndReturnEntriesDirectly() async throws {
        let album = #"{"id":"901","type":"albums","attributes":{"name":"Chart Album","artistName":"Artist"}}"#
        // T3 id 方案 → charts 请求参数与结果条目：热门歌曲/热门专辑/每日全球/流派歌曲榜。
        let cases: [(category: String, types: String, param: (name: String, value: String)?, envelope: String, row: String, kind: CatalogKind, key: String, title: String)] = [
            ("most-played-songs", "songs", nil, "songs", Self.song, .song, "101", "Sample (Live)"),
            ("most-played-albums", "albums", nil, "albums", album, .album, "901", "Chart Album"),
            ("daily-global-top-charts", "songs", ("with", "dailyGlobalTopCharts"), "songs", Self.song, .song, "101", "Sample (Live)"),
            ("genre.701", "songs", ("genre", "701"), "songs", Self.song, .song, "101", "Sample (Live)")
        ]
        for (category, types, param, envelope, row, kind, key, title) in cases {
            let json = "{\"results\":{\"\(envelope)\":[{\"chart\":\"most-played\",\"name\":\"Chart\",\"data\":[\(row)]}]}}"
            let catalog = client(json) { url in
                XCTAssertEqual(url.path, "/v1/catalog/us/charts", category)
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
                XCTAssertEqual(query.first { $0.name == "types" }?.value, types, category)
                XCTAssertEqual(query.first { $0.name == "limit" }?.value, "30", category)
                XCTAssertNil(query.first { $0.name == "chart" }, category)
                if let param {
                    XCTAssertEqual(query.first { $0.name == param.name }?.value, param.value, category)
                } else {
                    XCTAssertNil(query.first { $0.name == "genre" }, category)
                    XCTAssertNil(query.first { $0.name == "with" }, category)
                }
            }
            let page = try await catalog.collectionsPage(.am, kind: .board, query: CatalogQuery(page: 1, category: category))
            // 直接返回该榜条目（歌曲/专辑），无中间榜单条目跳板。
            XCTAssertEqual(page.items.map(\.kind), [kind], category)
            XCTAssertEqual(page.items.map(\.key), [key], category)
            XCTAssertEqual(page.items.map(\.title), [title], category)
            XCTAssertEqual(page.items.first?.fields["storefront"], "us", category)
            XCTAssertFalse(page.hasMore, category)
        }
        // 官方上限：limit 封顶 200，即使调用方传更大页面大小。
        let capped = genreClient(#"{"results":{"songs":[{"chart":"most-played","data":[]}]}}"#) { url in
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "limit" }?.value, "200")
        }
        _ = try await capped.page(.collections(.board), kind: .board,
                                  query: CatalogQuery(page: 1, pageSize: 300, category: "most-played-songs"))
    }

    func testBoardCategoryPaginationFollowsChartsNextAndStopsAtEnd() async throws {
        actor Requests {
            var count = 0
            func next() -> Int { count += 1; return count }
        }
        let requests = Requests()
        let catalog = NativeCatalog(appleMusic: AppleMusicCatalog(transport: { request in
            let url = try XCTUnwrap(request.url)
            let n = await requests.next()
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            let json: String
            if n == 1 {
                XCTAssertEqual(url.path, "/v1/catalog/us/charts")
                XCTAssertEqual(query.first { $0.name == "types" }?.value, "songs")
                XCTAssertEqual(query.first { $0.name == "genre" }?.value, "701")
                json = "{\"results\":{\"songs\":[{\"chart\":\"most-played\",\"name\":\"流行\",\"data\":[" + Self.song + "],\"next\":\"/v1/catalog/us/charts?types=songs&genre=701&limit=30&offset=opaque-cursor\"}]}}"
            } else {
                XCTAssertEqual(url.path, "/v1/catalog/us/charts")
                XCTAssertEqual(query.first { $0.name == "offset" }?.value, "opaque-cursor")
                XCTAssertEqual(query.first { $0.name == "genre" }?.value, "701")
                json = #"{"results":{"songs":[{"chart":"most-played","data":[{"id":"102","type":"songs","attributes":{"name":"Second"}}]}]}}"#
            }
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, storefront: { "us" }))
        let first = try await catalog.collectionsPage(.am, kind: .board, query: CatalogQuery(page: 1, category: "genre.701"))
        XCTAssertEqual(first.items.map(\.key), ["101"])
        XCTAssertTrue(first.hasMore)
        let second = try await catalog.collectionsPage(.am, kind: .board, query: CatalogQuery(page: 2, category: "genre.701"))
        XCTAssertEqual(second.items.map(\.key), ["102"])
        XCTAssertFalse(second.hasMore)
        let count = await requests.count
        XCTAssertEqual(count, 2)
    }

    func testBoardCategoryTakesChartEnvelopeWithoutExactNameMatch() async throws {
        let renamedJSON = "{\"results\":{\"songs\":[{\"chart\":\"cn-songs-daily\",\"name\":\"热门歌曲\",\"data\":[" + Self.song + "]}]}}"
        let renamed = try await client(renamedJSON)
            .collectionsPage(.am, kind: .board, query: CatalogQuery(page: 1, category: "most-played-songs"))
        XCTAssertEqual(renamed.items.map(\.key), ["101"])
        let unnamedJSON = "{\"results\":{\"songs\":[{\"name\":\"热门歌曲\",\"data\":[" + Self.song + "]}]}}"
        let unnamed = try await client(unnamedJSON)
            .collectionsPage(.am, kind: .board, query: CatalogQuery(page: 1, category: "genre.701"))
        XCTAssertEqual(unnamed.items.map(\.key), ["101"])
    }

    func testBoardCategoryEmptyChartsAndFailuresPropagateNotSilent() async throws {
        for json in [#"{"results":{"songs":[]}}"#, #"{"results":{"songs":[{"chart":"most-played","data":[]}]}}"#] {
            let empty = try await client(json)
                .collectionsPage(.am, kind: .board, query: CatalogQuery(page: 1, category: "most-played-songs"))
            XCTAssertTrue(empty.items.isEmpty)
            XCTAssertFalse(empty.hasMore)
        }
        do {
            _ = try await client("{}", status: 500)
                .collectionsPage(.am, kind: .board, query: CatalogQuery(page: 1, category: "most-played-songs"))
            XCTFail("Expected error")
        } catch { XCTAssertEqual(error as? NativeCatalogError, .unavailable) }
        do {
            _ = try await client("{}", status: 200)
                .collectionsPage(.am, kind: .board, query: CatalogQuery(page: 1, category: "daily-global-top-charts"))
            XCTFail("Expected error")
        } catch { XCTAssertEqual(error as? NativeCatalogError, .malformed) }
        let guarded = NativeCatalog(appleMusic: AppleMusicCatalog(transport: { _ in
            XCTFail("Invalid category must not reach transport")
            throw NativeCatalogError.unavailable
        }, storefront: { "us" }))
        for category in ["bogus", "genre.", "genre.../me", "../me"] {
            do {
                _ = try await guarded.collectionsPage(.am, kind: .board, query: CatalogQuery(page: 1, category: category))
                XCTFail("Expected invalid category error")
            } catch { XCTAssertEqual(error as? NativeCatalogError, .malformed, category) }
        }
    }

    // FR-007/AC-007：四类榜与流派歌单新路径沿用既有传输错误分类；取消/离线/令牌错误绝不变成空结果。
    func testChartAndGenrePlaylistTransportErrorsKeepExistingClassification() async throws {
        let paths: [(category: String, kind: CatalogKind, genreName: String)] = [
            ("most-played-songs", .board, ""), ("most-played-albums", .board, ""),
            ("daily-global-top-charts", .board, ""), ("genre.701", .board, ""), ("701", .playlist, "流行")
        ]
        for path in paths {
            let offline = NativeCatalog(appleMusic: AppleMusicCatalog(transport: { _ in throw URLError(.notConnectedToInternet) }, storefront: { "us" }))
            do {
                _ = try await offline.collectionsPage(.am, kind: path.kind,
                    query: CatalogQuery(page: 1, category: path.category, genreName: path.genreName))
                XCTFail("Offline must not become empty results: \(path.category)")
            } catch { XCTAssertEqual(error as? NativeCatalogError, .offline, path.category) }
            let cancelled = NativeCatalog(appleMusic: AppleMusicCatalog(transport: { _ in throw URLError(.cancelled) }, storefront: { "us" }))
            do {
                _ = try await cancelled.collectionsPage(.am, kind: path.kind,
                    query: CatalogQuery(page: 1, category: path.category, genreName: path.genreName))
                XCTFail("Cancellation must not become empty results: \(path.category)")
            } catch { XCTAssertTrue(error is CancellationError, path.category) }
            let token = NativeCatalog(appleMusic: AppleMusicCatalog(transport: { _ in throw AppleMusicCatalogError.tokenUnavailable }, storefront: { "us" }))
            do {
                _ = try await token.collectionsPage(.am, kind: path.kind,
                    query: CatalogQuery(page: 1, category: path.category, genreName: path.genreName))
                XCTFail("Token failure must not become empty results: \(path.category)")
            } catch { XCTAssertEqual(error as? AppleMusicCatalogError, .tokenUnavailable, path.category) }
        }
    }

    // FR-007/AC-007：storefront 解析失败（未授权/取消）先行拦截，四类榜与流派歌单新路径不触网。
    func testChartAndGenrePlaylistPathsFailOnStorefrontBeforeTransport() async throws {
        let paths: [(category: String, kind: CatalogKind, genreName: String)] = [
            ("most-played-songs", .board, ""), ("most-played-albums", .board, ""),
            ("daily-global-top-charts", .board, ""), ("genre.701", .board, ""), ("701", .playlist, "流行")
        ]
        for path in paths {
            for cancelled in [false, true] {
                let catalog = NativeCatalog(appleMusic: AppleMusicCatalog(transport: { _ in
                    XCTFail("No transport before storefront authorization: \(path.category)")
                    throw NativeCatalogError.unavailable
                }, storefront: {
                    if cancelled { throw CancellationError() }
                    throw AppleMusicCatalogError.authorizationRequired
                }))
                do {
                    _ = try await catalog.collectionsPage(.am, kind: path.kind,
                        query: CatalogQuery(page: 1, category: path.category, genreName: path.genreName))
                    XCTFail("Expected storefront error: \(path.category)")
                } catch {
                    if cancelled { XCTAssertTrue(error is CancellationError, path.category) }
                    else { XCTAssertEqual(error as? AppleMusicCatalogError, .authorizationRequired, path.category) }
                }
            }
        }
    }

    // FR-007/AC-007：am 新路径直接透传、永不复用 CatalogResultsCache（分类整表与其他五站一致不缓存）。
    func testNewAppleMusicPathsBypassCatalogResultsCache() async throws {
        actor Requests {
            var count = 0
            func next() -> Int { count += 1; return count }
        }
        let requests = Requests()
        let catalog = NativeCatalog(appleMusic: AppleMusicCatalog(transport: { request in
            let url = try XCTUnwrap(request.url)
            _ = await requests.next()
            let type = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "types" }?.value
            let json: String
            if url.path.hasSuffix("/genres") {
                json = #"{"data":[{"id":"701","type":"genres","attributes":{"name":"流行"}}]}"#
            } else if url.path.hasSuffix("/search") {
                json = #"{"results":{"playlists":{"data":[{"id":"pl.1","type":"playlists","attributes":{"name":"List"}}]}}}"#
            } else {
                switch type {
                case "playlists":
                    json = #"{"results":{"playlists":[{"chart":"most-played","data":[{"id":"pl.1","type":"playlists","attributes":{"name":"List"}}]}]}}"#
                case "albums":
                    json = #"{"results":{"albums":[{"chart":"most-played","data":[{"id":"901","type":"albums","attributes":{"name":"Chart Album"}}]}]}}"#
                default:
                    json = #"{"results":{"songs":[{"chart":"most-played","data":[{"id":"102","type":"songs","attributes":{"name":"Charted"}}]}]}}"#
                }
            }
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, storefront: { "us" }))
        let boardCategories = ["most-played-songs", "most-played-albums", "daily-global-top-charts", "genre.701"]
        for category in boardCategories {
            let first = try await catalog.collectionsPage(.am, kind: .board, query: CatalogQuery(page: 1, category: category))
            let second = try await catalog.collectionsPage(.am, kind: .board, query: CatalogQuery(page: 1, category: category))
            XCTAssertEqual(first.items.map(\.key), second.items.map(\.key), category)
        }
        for _ in 0..<2 {
            _ = try await catalog.collectionsPage(.am, kind: .playlist,
                query: CatalogQuery(page: 1, category: "701", genreName: "流行"))
            _ = try await catalog.categories(.am, kind: .playlist)
        }
        let count = await requests.count
        // 重复请求全部触达 transport：am 不走 CatalogResultsCache，storefront 隔离由透传保证。
        XCTAssertEqual(count, 2 * boardCategories.count + 4)
    }

    // FR-007/AC-007：storefront 每次请求重新解析，榜单条目随店面标记，绝不复用另一店面的国家码。
    func testChartRequestsReResolveStorefrontOnEveryCall() async throws {
        actor Storefronts {
            private var codes = ["us", "gb"]
            func next() -> String { codes.isEmpty ? "gb" : codes.removeFirst() }
        }
        actor Requests {
            var paths: [String] = []
            func add(_ url: URL) { paths.append(url.path) }
        }
        let storefronts = Storefronts()
        let requests = Requests()
        let catalog = NativeCatalog(appleMusic: AppleMusicCatalog(transport: { request in
            let url = try XCTUnwrap(request.url)
            await requests.add(url)
            let json = #"{"results":{"songs":[{"chart":"most-played","data":[{"id":"102","type":"songs","attributes":{"name":"Charted"}}]}]}}"#
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, storefront: { await storefronts.next() }))
        let first = try await catalog.collectionsPage(.am, kind: .board, query: CatalogQuery(page: 1, category: "most-played-songs"))
        XCTAssertEqual(first.items.first?.fields["storefront"], "us")
        let second = try await catalog.collectionsPage(.am, kind: .board, query: CatalogQuery(page: 1, category: "most-played-songs"))
        XCTAssertEqual(second.items.first?.fields["storefront"], "gb")
        let paths = await requests.paths
        XCTAssertEqual(paths, ["/v1/catalog/us/charts", "/v1/catalog/gb/charts"])
    }
}
