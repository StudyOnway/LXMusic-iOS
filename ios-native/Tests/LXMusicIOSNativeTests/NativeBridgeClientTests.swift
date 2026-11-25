import XCTest
@testable import LXMusicIOSNative

@MainActor
private final class RecordingTransport: NativeBridgeTransport {
    var sent: [Data] = []
    func send(_ data: Data) throws { sent.append(data) }
}

final class NativeBridgeClientTests: XCTestCase {
    @MainActor
    func testUnansweredRequestActuallyTimesOutAndReleasesItsContinuation() async throws {
        let transport = RecordingTransport()
        let client = NativeBridgeClient(transport: transport, timeout: 0.001)
        let task = Task { try await client.request(service: .system, action: .handshake, payload: .null) }
        try await Task.sleep(nanoseconds: 100_000_000)
        // Rescue a leaked continuation so a regression fails instead of hanging the test runner.
        client.bridgeDidReload()
        do {
            _ = try await task.value
            XCTFail("An unanswered request must fail")
        } catch let failure as BridgeFailure {
            XCTAssertEqual(failure.code, .timedOut)
        }
    }

    @MainActor
    func testResponseCompletesMatchingRequest() async throws {
        let transport = RecordingTransport()
        let client = NativeBridgeClient(transport: transport, timeout: 5)

        let task = Task {
            try await client.request(service: .system, action: .handshake, payload: .null)
        }
        await Task.yield()

        let request = try XCTUnwrap(transport.sent.first)
        let envelope = try JSONDecoder().decode(BridgeRequest.self, from: request)
        client.receive(responseData: try JSONEncoder().encode(
            BridgeResponse(token: envelope.token, payload: .string("ready"))))

        let value = try await task.value
        XCTAssertEqual(value, .string("ready"))
    }

    @MainActor
    func testStaleResponseDoesNotCompleteNewerGeneration() async throws {
        let transport = RecordingTransport()
        let client = NativeBridgeClient(transport: transport, timeout: 0.05)

        let first = Task { try await client.request(service: .search, action: .search, payload: .string("a")) }
        await Task.yield()
        let second = Task { try await client.request(service: .search, action: .search, payload: .string("b")) }
        await Task.yield()

        let firstRequest = try JSONDecoder().decode(BridgeRequest.self, from: transport.sent[0])
        let secondRequest = try JSONDecoder().decode(BridgeRequest.self, from: transport.sent[1])
        client.receive(responseData: try JSONEncoder().encode(
            BridgeResponse(token: firstRequest.token, payload: .string("old"))))
        client.receive(responseData: try JSONEncoder().encode(
            BridgeResponse(token: secondRequest.token, payload: .string("new"))))

        let value = try await second.value
        XCTAssertEqual(value, .string("new"))
        do {
            _ = try await first.value
            XCTFail("Expected superseded request to fail")
        } catch {}
    }

    @MainActor
    func testDuplicateEventSequenceIsIgnored() throws {
        let transport = RecordingTransport()
        let client = NativeBridgeClient(transport: transport)
        var received: [UInt64] = []
        client.eventHandler = { received.append($0.sequence) }

        let event = BridgeEvent(name: .playbackChanged, sequence: 2, payload: .null)
        let data = try JSONEncoder().encode(event)
        client.receive(eventData: data)
        client.receive(eventData: data)

        XCTAssertEqual(received, [2])
    }

    @MainActor
    func testBridgeDidReloadCancelsInFlightAndNotifiesHandler() async throws {
        let transport = RecordingTransport()
        let client = NativeBridgeClient(transport: transport, timeout: 5)
        var reloadCount = 0
        client.reloadHandler = { reloadCount += 1 }

        let task = Task { try await client.request(service: .search, action: .search, payload: .string("a")) }
        await Task.yield()
        client.bridgeDidReload()

        do {
            _ = try await task.value
            XCTFail("Expected in-flight request to fail after bridge reload")
        } catch let failure as BridgeFailure {
            XCTAssertEqual(failure.code, .bridgeUnavailable)
        }
        XCTAssertEqual(reloadCount, 1)

        let followUp = Task { try await client.request(service: .search, action: .search, payload: .string("b")) }
        await Task.yield()
        let request = try XCTUnwrap(transport.sent.last)
        let envelope = try JSONDecoder().decode(BridgeRequest.self, from: request)
        client.receive(responseData: try JSONEncoder().encode(
            BridgeResponse(token: envelope.token, payload: .string("ok"))))

        let value = try await followUp.value
        XCTAssertEqual(value, .string("ok"))
    }
}
