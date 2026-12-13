import Foundation

public enum AirTTYPTYControlType: String, Codable, CaseIterable, Sendable {
    case session
    case route
    case shellReplaced
    case inputDropped
    case claimControl = "claim_control"
    case releaseControl = "release_control"
    case presenceUpdate = "presence_update"
    case controlDenied = "control_denied"
    case setWriteMode = "set_write_mode"
    case overflowReset = "overflow_reset"
    case error
}

public struct AirTTYPTYAttachmentInfo: Codable, Hashable, Sendable {
    public let id: UInt64
    public let nodeID: String?
    public let clientInstanceID: String
    public let deviceName: String?
    public let role: String
    public let cols: UInt16?
    public let rows: UInt16?
    public let lastActiveAt: Int64?

    private enum CodingKeys: String, CodingKey {
        case id, deviceName, role, cols, rows, lastActiveAt
        case nodeID = "nodeId"
        case clientInstanceID = "clientInstanceId"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UInt64.self, forKey: .id)
        nodeID = try fields.decodeIfPresent(String.self, forKey: .nodeID)
        clientInstanceID = try fields.decode(String.self, forKey: .clientInstanceID)
        guard !clientInstanceID.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .clientInstanceID, in: fields, debugDescription: "Missing PTY client instance ID"
            )
        }
        deviceName = try fields.decodeIfPresent(String.self, forKey: .deviceName)
        role = try fields.decode(String.self, forKey: .role)
        cols = try fields.decodeIfPresent(UInt16.self, forKey: .cols)
        rows = try fields.decodeIfPresent(UInt16.self, forKey: .rows)
        lastActiveAt = try fields.decodeIfPresent(Int64.self, forKey: .lastActiveAt)
    }
}

/// 托管 PTY 控制消息，与 `proto.PTYControlPayload` 一致。Go 会省略零值。
public struct AirTTYPTYControlPayload: Codable, Hashable, Sendable {
    public let type: AirTTYPTYControlType
    public let shellGeneration: UInt64?
    public let bytes: Int?
    public let writeMode: String?
    public let controllerID: UInt64?
    public let controllerNodeID: String?
    public let controllerDeviceName: String?
    public let reason: String?
    public let yourAttachmentID: UInt64?
    public let yourRole: String?
    public let cols: UInt16?
    public let rows: UInt16?
    public let baseOffset: UInt64?
    public let currentOffset: UInt64?
    public let recoveryBytes: Int?
    public let attachments: [AirTTYPTYAttachmentInfo]?

    private enum CodingKeys: String, CodingKey {
        case type, shellGeneration, bytes, writeMode, controllerDeviceName, reason, yourRole, cols, rows
        case baseOffset, currentOffset, recoveryBytes, attachments
        case controllerID = "controllerId"
        case controllerNodeID = "controllerNodeId"
        case yourAttachmentID = "yourAttachmentId"
    }
}

/// PTY stream failure (Q41). Policy denials carry their reason and detail in the API error.
public struct AirTTYPTYErrorControlMessage: Codable, Hashable, Sendable {
    public let type: AirTTYPTYControlType
    public let error: AirTTYConnError

    public init(error: AirTTYConnError) {
        type = .error
        self.error = error
    }
}

/// 所有 PTY 控制帧先按必填 `type` 分派，再解码相应 payload。
public enum AirTTYPTYControlMessage: Codable, Hashable, Sendable {
    case session(AirTTYPTYSessionControlMessage)
    case route(AirTTYPTYRouteControlMessage)
    case managed(AirTTYPTYControlPayload)
    case error(AirTTYPTYErrorControlMessage)

    private enum CodingKeys: String, CodingKey { case type }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        switch try fields.decode(AirTTYPTYControlType.self, forKey: .type) {
        case .session: self = .session(try AirTTYPTYSessionControlMessage(from: decoder))
        case .route: self = .route(try AirTTYPTYRouteControlMessage(from: decoder))
        case .error: self = .error(try AirTTYPTYErrorControlMessage(from: decoder))
        case .shellReplaced, .inputDropped, .claimControl, .releaseControl, .presenceUpdate,
             .controlDenied, .setWriteMode, .overflowReset:
            self = .managed(try AirTTYPTYControlPayload(from: decoder))
        }
    }

    /// A control frame cannot opt a connection into an unnegotiated feature.
    func validate(capabilities: Set<String>) throws {
        let required: [String]
        switch self {
        case .session(let session):
            guard session.shellGeneration > 0 else {
                throw AirTTYConnectionHTTP.protocolError("Invalid initial PTY shell generation")
            }
            required = ["pty.hosted", "pty.shellGeneration", "pty.replayFrom"]
        case .managed(let message) where message.type == .shellReplaced:
            required = ["pty.shellGeneration"]
        case .managed(let message) where message.type == .inputDropped:
            required = ["pty.inputDropped"]
        case .managed(let message) where message.type == .overflowReset:
            required = ["pty.replayFrom"]
        case .route, .error, .managed:
            return
        }
        for capability in required where !capabilities.contains(capability) {
            throw AirTTYConnectionHTTP.protocolError("Unnegotiated PTY capability \(capability)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .session(let payload): try payload.encode(to: encoder)
        case .route(let payload): try payload.encode(to: encoder)
        case .managed(let payload): try payload.encode(to: encoder)
        case .error(let payload): try payload.encode(to: encoder)
        }
    }
}
