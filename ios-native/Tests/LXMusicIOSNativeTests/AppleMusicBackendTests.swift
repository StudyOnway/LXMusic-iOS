import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LXMusicIOSNative

final class AppleMusicBackendTests: XCTestCase, @unchecked Sendable {
    static func script(name: String = "ikun test", address: String = "https://backend.example/path") throws -> MusicScript {
        try MusicScript.preview(Data("/* @name \(name) */\nconst API_URL = '\(address)';\nconst API_KEY = 'synthetic-key';\n".utf8), origin: "fixture.js")
    }

    func testConfigurationRequiresKnownSourceAndHTTPSLiteral() throws {
        XCTAssertNotNil(AppleMusicBackend(script: try Self.script()))
        XCTAssertNil(AppleMusicBackend(script: try Self.script(name: "unrelated")))
        XCTAssertNil(AppleMusicBackend(script: try Self.script(address: "http://backend.example")))
        XCTAssertNil(AppleMusicBackend(script: try Self.script(address: "https://user:pass@backend.example")))
    }

    func testMediaPreservesFullContractAndTemplateStripsUnneededFields() async throws {
        let backend = try XCTUnwrap(AppleMusicBackend(script: Self.script(), transport: { request, _ in
            XCTAssertEqual(request.url?.host, "backend.example")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Api-Key"), "synthetic-key")
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as! [String: String]
            let text: String
            if request.url?.path == "/music/url" {
                XCTAssertEqual(body, ["source": "am", "musicId": "123", "quality": "flac"])
                text = #"{"code":200,"url":"https://cdn.example/music.m3u8?token=private","kind":"apple-hls","adamId":123,"quality":"flac","keyEndpoint":"/music/key","ekey":"opaque"}"#
            } else {
                XCTAssertEqual(body["musicId"], "0")
                text = #"{"code":200,"data":{"ctx":"synthetic","state":"synthetic","rcx":"0x0","contentKey":"must-not-forward","keyUri":"private"}}"#
            }
            return (Data(text.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }))
        let media = try await backend.media(songID: "123", quality: "flac")
        XCTAssertTrue(media.isHLS); XCTAssertEqual(media.adamID, "123")
        let template = try await backend.template(media: media, uri: "skd://itunes.apple.com/P000000000/s1/e1")
        let fields = try JSONSerialization.jsonObject(with: template) as! [String: Any]
        XCTAssertEqual(Set(fields.keys), ["ctx", "state", "rcx"])
    }

    func testCrossOriginKeyEndpointRejectedBeforeAnyKeyRequest() async throws {
        for endpoint in ["https://evil.example/key", "//evil.example/key", "https://backend.example:444/key", "http://backend.example/key"] {
            let backend = try XCTUnwrap(AppleMusicBackend(script: Self.script(), transport: { request, _ in
                XCTAssertEqual(request.url?.path, "/music/url")
                let body: [String: Any] = ["code": 200, "url": "https://cdn.example/a.m3u8", "keyEndpoint": endpoint]
                return (try JSONSerialization.data(withJSONObject: body), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }))
            do { _ = try await backend.media(songID: "123", quality: "flac"); XCTFail("Accepted cross-origin key endpoint") }
            catch { XCTAssertEqual(error as? AppleMusicBackendError, .unsafeEndpoint) }
        }
    }

    func testMediaFetchSendsNoCredentialAndRequiresExactRange() async throws {
        let backend = try XCTUnwrap(AppleMusicBackend(script: Self.script(), transport: { request, limit in
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Api-Key"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=10-13")
            XCTAssertEqual(limit, 4)
            return (Data([1,2,3,4]), HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil,
                headerFields: ["Content-Range": "bytes 10-13/100"])!)
        }))
        let data = try await backend.load(url: URL(string: "https://cdn.example/audio")!, range: 10..<14, limit: 4)
        XCTAssertEqual(data.count, 4)
        for value in ["bytes 9-12/100", "bytes 10-12/100", "bytes 10-13/13", "bytes 10-13/*", "bytes -1-13/100"] {
            XCTAssertFalse(AppleMusicBackend.matchesContentRange(value, requested: 10..<14, count: 4))
        }
        XCTAssertTrue(AppleMusicBackend.matchesContentRange("bytes 10-12/13", requested: 10..<14, count: 3))
    }

    func testDirectValidationFetchesOnlyTheFirst64KiBForFrontLoadedMetadata() async throws {
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "tone-fragmented", withExtension: "m4a", subdirectory: "Fixtures"))
        let bytes = try Data(contentsOf: fixture)
        for prefix in [Data(), try AppleMusicMP4.make("free", [Data(repeating: 0, count: 65536)])] {
            let data = prefix + bytes + Data(repeating: 0, count: 65536)
            let backend = try XCTUnwrap(AppleMusicBackend(script: Self.script(), transport: { request, limit in
                let start = limit == 65536 ? 0 : 65536
                XCTAssertTrue(start == 0 || !prefix.isEmpty, "Small headers should finish in one request")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=\(start)-\(start + limit - 1)")
                let end = min(start + limit, data.count)
                return (Data(data[start..<end]), HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil,
                    headerFields: ["Content-Range": "bytes \(start)-\(end - 1)/\(data.count)"])!)
            }))
            let url = try XCTUnwrap(URL(string: "https://cdn.example/audio"))
            try await backend.validateDirect(.init(url: url, kind: "direct", adamID: "123", quality: "320k", keyEndpoint: nil))
        }
    }

    func testErrorsDoNotEchoServerMessagesOrSignedAddresses() async throws {
        let backend = try XCTUnwrap(AppleMusicBackend(script: Self.script(), transport: { request, _ in
            let data = Data(#"{"code":500,"message":"synthetic-key https://private.example/?token=secret"}"#.utf8)
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }))
        do { _ = try await backend.media(songID: "123", quality: "flac"); XCTFail() }
        catch {
            XCTAssertEqual(error as? AppleMusicBackendError, .service(500))
            XCTAssertFalse(error.localizedDescription.contains("synthetic-key"))
            XCTAssertFalse(error.localizedDescription.contains("private.example"))
        }
    }

    func testRedirectResponseFailsWithoutBeingAcceptedAsMedia() async throws {
        let backend = try XCTUnwrap(AppleMusicBackend(script: Self.script(), transport: { request, _ in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil,
                headerFields: ["Location": "https://other.example/key"])!)
        }))
        do { _ = try await backend.media(songID: "123", quality: "flac"); XCTFail() }
        catch { XCTAssertEqual(error as? AppleMusicBackendError, .http(302)) }
    }
}
