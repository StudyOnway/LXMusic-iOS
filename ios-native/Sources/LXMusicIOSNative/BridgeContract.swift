import Foundation

public enum LXMusicBridgeProtocol {
    public static let currentVersion = 1
}

public enum BridgeService: String, Codable, CaseIterable, Sendable {
    case system, playback, queue, search, source, library, lyric, download, sync, settings, navigation
}

public enum BridgeAction: String, Codable, CaseIterable, Sendable {
    case handshake, snapshot
    case playbackCommand, queueCommand, systemMediaCommand
    case search, searchNextPage, hotSearch, cancelSearch, searchResultCommand, sourceCommand
    case libraryCommand, lyricCommand, downloadCommand, syncCommand, settingsCommand
    case openReactNativeRoute
}

public enum BridgeEventName: String, Codable, CaseIterable, Sendable {
    case playbackChanged, queueChanged, sourcesChanged, libraryChanged, lyricChanged
    case downloadsChanged, syncChanged, settingsChanged, reactNativeRouteClosed
}

public enum JSONValue: Codable, Equatable, Sendable {
    case object([String: JSONValue])
    case array([JSONValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .object(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .bool(value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    public static func encode<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }

    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(self))
    }
}

public struct BridgeRequestToken: Codable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let channel: String
    public let generation: UInt64

    public init(id: UUID = UUID(), channel: String, generation: UInt64) {
        self.id = id
        self.channel = channel
        self.generation = generation
    }
}

public struct BridgeRequest: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let token: BridgeRequestToken
    public let service: BridgeService
    public let action: BridgeAction
    public let payload: JSONValue

    public init(
        protocolVersion: Int = LXMusicBridgeProtocol.currentVersion,
        token: BridgeRequestToken,
        service: BridgeService,
        action: BridgeAction,
        payload: JSONValue = .null
    ) {
        self.protocolVersion = protocolVersion
        self.token = token
        self.service = service
        self.action = action
        self.payload = payload
    }

    public static func make<T: Encodable>(
        token: BridgeRequestToken,
        service: BridgeService,
        action: BridgeAction,
        payload: T
    ) throws -> BridgeRequest {
        BridgeRequest(token: token, service: service, action: action, payload: try JSONValue.encode(payload))
    }
}

public struct BridgeFailure: Codable, Error, Equatable, Sendable {
    public enum Code: String, Codable, Sendable {
        case bridgeUnavailable, incompatibleVersion, invalidRequest, cancelled, timedOut
        case offline, permissionDenied, serviceFailure, unavailableOnIOS
    }

    public let code: Code
    public let message: String
    public let isRetryable: Bool

    public init(code: Code, message: String, isRetryable: Bool = false) {
        self.code = code
        self.message = message
        self.isRetryable = isRetryable
    }
}

public struct BridgeResponse: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let token: BridgeRequestToken
    public let payload: JSONValue?
    public let failure: BridgeFailure?

    public init(
        protocolVersion: Int = LXMusicBridgeProtocol.currentVersion,
        token: BridgeRequestToken,
        payload: JSONValue? = nil,
        failure: BridgeFailure? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.token = token
        self.payload = payload
        self.failure = failure
    }
}

public struct BridgeEvent: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let name: BridgeEventName
    public let sequence: UInt64
    public let payload: JSONValue

    public init(
        protocolVersion: Int = LXMusicBridgeProtocol.currentVersion,
        name: BridgeEventName,
        sequence: UInt64,
        payload: JSONValue = .null
    ) {
        self.protocolVersion = protocolVersion
        self.name = name
        self.sequence = sequence
        self.payload = payload
    }
}

public struct BridgeHandshake: Codable, Equatable, Sendable {
    public let minimumVersion: Int
    public let maximumVersion: Int
    public let services: [BridgeService]

    public init(
        minimumVersion: Int = LXMusicBridgeProtocol.currentVersion,
        maximumVersion: Int = LXMusicBridgeProtocol.currentVersion,
        services: [BridgeService] = BridgeService.allCases
    ) {
        self.minimumVersion = minimumVersion
        self.maximumVersion = maximumVersion
        self.services = services
    }

    public func accepts(_ version: Int) -> Bool {
        (minimumVersion...maximumVersion).contains(version)
    }
}
