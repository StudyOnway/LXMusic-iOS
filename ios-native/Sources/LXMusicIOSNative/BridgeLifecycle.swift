import Foundation

public struct BridgePendingRequest: Equatable, Sendable {
    public let token: BridgeRequestToken
    public let deadline: Date
}

public struct BridgeRequestBook: Sendable {
    private var generations: [String: UInt64] = [:]
    private var pending: [String: BridgePendingRequest] = [:]

    public init() {}

    public mutating func begin(channel: String, timeout: TimeInterval, now: Date = Date()) -> BridgePendingRequest {
        let generation = (generations[channel] ?? 0) + 1
        generations[channel] = generation
        let request = BridgePendingRequest(
            token: BridgeRequestToken(channel: channel, generation: generation),
            deadline: now.addingTimeInterval(max(0, timeout)))
        pending[channel] = request
        return request
    }

    public func isCurrent(_ token: BridgeRequestToken, now: Date = Date()) -> Bool {
        guard let request = pending[token.channel] else { return false }
        return request.token == token && request.deadline >= now
    }

    @discardableResult
    public mutating func finish(_ token: BridgeRequestToken, now _: Date = Date()) -> Bool {
        // Deadlines reject late responses, but timeout/cancellation must still release the request.
        guard pending[token.channel]?.token == token else { return false }
        pending[token.channel] = nil
        return true
    }

    public mutating func cancel(channel: String) -> BridgeRequestToken? {
        pending.removeValue(forKey: channel)?.token
    }

    public mutating func expire(now: Date = Date()) -> [BridgeRequestToken] {
        let expired = pending.values.filter { $0.deadline < now }.map(\.token)
        for token in expired { pending[token.channel] = nil }
        return expired.sorted { $0.channel < $1.channel }
    }
}

public struct BridgeSubscription: Codable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let event: BridgeEventName

    public init(id: UUID = UUID(), event: BridgeEventName) {
        self.id = id
        self.event = event
    }
}

public struct BridgeSubscriptionBook: Sendable {
    private var subscriptions: [UUID: BridgeSubscription] = [:]

    public init() {}

    public mutating func open(event: BridgeEventName) -> BridgeSubscription {
        let subscription = BridgeSubscription(event: event)
        subscriptions[subscription.id] = subscription
        return subscription
    }

    @discardableResult
    public mutating func close(_ id: UUID) -> BridgeSubscription? {
        subscriptions.removeValue(forKey: id)
    }

    public mutating func closeAll() -> [BridgeSubscription] {
        let closed = Array(subscriptions.values)
        subscriptions.removeAll()
        return closed
    }

    public func contains(_ id: UUID) -> Bool { subscriptions[id] != nil }
    public var count: Int { subscriptions.count }
}
