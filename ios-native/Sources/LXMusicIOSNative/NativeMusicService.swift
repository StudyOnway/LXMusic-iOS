import Foundation

@MainActor
public protocol NativeMusicService: AnyObject {
    func request(service: BridgeService, action: BridgeAction, payload: JSONValue) async throws -> JSONValue
}

@MainActor
public protocol NativeMusicEventSource: AnyObject {
    var eventHandler: NativeBridgeClient.EventHandler? { get set }
    var reloadHandler: (() -> Void)? { get set }
}

@MainActor
public final class UnavailableNativeMusicService: NativeMusicService {
    private let language: NativeLanguage

    public init(language: NativeLanguage = .simplifiedChinese) {
        self.language = language
    }

    public func request(service: BridgeService, action: BridgeAction, payload: JSONValue) async throws -> JSONValue {
        throw BridgeFailure(
            code: .bridgeUnavailable,
            message: NativeStrings(language: language)[.serviceUnavailable],
            isRetryable: true)
    }
}

@MainActor
public protocol NativeBridgeTransport: AnyObject {
    func send(_ data: Data) throws
}

@MainActor
public final class NativeBridgeClient: NativeMusicService, NativeMusicEventSource {
    public typealias EventHandler = @MainActor @Sendable (BridgeEvent) -> Void

    private let transport: NativeBridgeTransport
    private let timeout: TimeInterval
    private var requestBook = BridgeRequestBook()
    private var continuations: [UUID: CheckedContinuation<JSONValue, Error>] = [:]
    private var timeoutTasks: [UUID: Task<Void, Never>] = [:]
    private var activeTokens: [String: BridgeRequestToken] = [:]
    private var eventSequences: [BridgeEventName: UInt64] = [:]

    public var eventHandler: EventHandler?
    public var reloadHandler: (() -> Void)?

    public init(transport: NativeBridgeTransport, timeout: TimeInterval = 30) {
        self.transport = transport
        self.timeout = timeout
    }

    public func request(service: BridgeService, action: BridgeAction, payload: JSONValue) async throws -> JSONValue {
        try Task.checkCancellation()
        let channel = "\(service.rawValue).\(action.rawValue)"
        if let active = activeTokens[channel] {
            finish(
                active,
                result: .failure(BridgeFailure(
                    code: .cancelled,
                    message: "Request superseded")))
        }
        let pending = requestBook.begin(channel: channel, timeout: timeout)
        activeTokens[channel] = pending.token
        let request = BridgeRequest(token: pending.token, service: service, action: action, payload: payload)
        let data = try JSONEncoder().encode(request)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                continuations[pending.token.id] = continuation
                do {
                    try transport.send(data)
                    if continuations[pending.token.id] != nil { scheduleTimeout(for: pending.token) }
                } catch {
                    finish(pending.token, result: .failure(error))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finish(
                    pending.token,
                    result: .failure(BridgeFailure(code: .cancelled, message: "Request cancelled")))
            }
        }
    }

    public func receive(responseData: Data) {
        do {
            let response = try JSONDecoder().decode(BridgeResponse.self, from: responseData)
            guard response.protocolVersion == LXMusicBridgeProtocol.currentVersion else {
                finish(
                    response.token,
                    result: .failure(BridgeFailure(
                        code: .incompatibleVersion,
                        message: "Unsupported bridge protocol version \(response.protocolVersion)")))
                return
            }
            guard requestBook.isCurrent(response.token) else { return }
            if let failure = response.failure {
                finish(response.token, result: .failure(failure))
            } else {
                finish(response.token, result: .success(response.payload ?? .null))
            }
        } catch {
            // A malformed response cannot be tied safely to a request. The timeout path closes it.
        }
    }

    public func receive(eventData: Data) {
        guard let event = try? JSONDecoder().decode(BridgeEvent.self, from: eventData),
              event.protocolVersion == LXMusicBridgeProtocol.currentVersion else { return }
        let lastSequence = eventSequences[event.name] ?? 0
        guard event.sequence > lastSequence else { return }
        eventSequences[event.name] = event.sequence
        eventHandler?(event)
    }

    public func bridgeDidReload() {
        let tokens = continuations.keys.compactMap { id in
            timeoutTasks[id]?.cancel()
            return id
        }
        for id in tokens {
            continuations.removeValue(forKey: id)?.resume(
                throwing: BridgeFailure(
                    code: .bridgeUnavailable,
                    message: "Bridge reloaded",
                    isRetryable: true))
            timeoutTasks[id] = nil
        }
        requestBook = BridgeRequestBook()
        activeTokens.removeAll()
        eventSequences.removeAll()
        reloadHandler?()
    }

    private func scheduleTimeout(for token: BridgeRequestToken) {
        let nanoseconds = UInt64(max(0, timeout) * 1_000_000_000)
        timeoutTasks[token.id] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled else { return }
            self?.finish(
                token,
                result: .failure(BridgeFailure(
                    code: .timedOut,
                    message: "Request timed out",
                    isRetryable: true)))
        }
    }

    private func finish(_ token: BridgeRequestToken, result: Result<JSONValue, Error>) {
        guard requestBook.finish(token) else { return }
        if activeTokens[token.channel] == token { activeTokens[token.channel] = nil }
        timeoutTasks.removeValue(forKey: token.id)?.cancel()
        guard let continuation = continuations.removeValue(forKey: token.id) else { return }
        continuation.resume(with: result)
    }
}
