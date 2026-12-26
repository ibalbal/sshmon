import Foundation

public enum AirTTYPTYControlType: String, Codable, CaseIterable, Sendable {
    case session
    case route
    case shellReplaced
    case inputDropped
    case outputGeneration
    case outputSize
    case ackShellGeneration
    case replayBoundary
    case closeDenied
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
    public let controlLease: String?
    /// Informational only on `presence_update` (for session lists); clients must never mutate grid from this.
    public let cols: UInt16?
    /// Informational only on `presence_update` (for session lists); clients must never mutate grid from this.
    public let rows: UInt16?
    public let baseOffset: UInt64?
    public let currentOffset: UInt64?
    public let recoveryBytes: Int?
    public let attachments: [AirTTYPTYAttachmentInfo]?

    private enum CodingKeys: String, CodingKey {
        case type, shellGeneration, bytes, writeMode, controllerDeviceName, reason, yourRole, controlLease, cols, rows
        case baseOffset, currentOffset, recoveryBytes, attachments
        case controllerID = "controllerId"
        case controllerNodeID = "controllerNodeId"
        case yourAttachmentID = "yourAttachmentId"
    }
}

/// In-stream peer reattach replay boundary (`type == "replayBoundary"`, explicit 0 for `currentOffset`).
public struct AirTTYPTYReplayBoundaryControlMessage: Codable, Hashable, Sendable, Equatable {
    public let type: AirTTYPTYControlType
    public let currentOffset: UInt64
    public let shellGeneration: UInt64
    public let control: AirTTYPTYControlState

    public init(
        currentOffset: UInt64,
        shellGeneration: UInt64,
        control: AirTTYPTYControlState
    ) {
        self.type = .replayBoundary
        self.currentOffset = currentOffset
        self.shellGeneration = shellGeneration
        self.control = control
    }

    private enum CodingKeys: String, CodingKey {
        case type, currentOffset, shellGeneration, control
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let decodedType = try fields.decode(AirTTYPTYControlType.self, forKey: .type)
        guard decodedType == .replayBoundary else {
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: fields, debugDescription: "Expected replayBoundary control type"
            )
        }
        type = decodedType
        currentOffset = try fields.decode(UInt64.self, forKey: .currentOffset)
        shellGeneration = try fields.decode(UInt64.self, forKey: .shellGeneration)
        control = try fields.decode(AirTTYPTYControlState.self, forKey: .control)
    }
}

/// In-band producing shell generation marker (`type == "outputGeneration"`, explicit 0 for `atOffset`).
public struct AirTTYPTYOutputGenerationControlMessage: Codable, Hashable, Sendable, Equatable {
    public let type: AirTTYPTYControlType
    public let shellGeneration: UInt64
    public let atOffset: UInt64

    public init(shellGeneration: UInt64, atOffset: UInt64) {
        self.type = .outputGeneration
        self.shellGeneration = shellGeneration
        self.atOffset = atOffset
    }

    private enum CodingKeys: String, CodingKey {
        case type, shellGeneration, atOffset
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let decodedType = try fields.decode(AirTTYPTYControlType.self, forKey: .type)
        guard decodedType == .outputGeneration else {
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: fields, debugDescription: "Expected outputGeneration control type"
            )
        }
        type = decodedType
        shellGeneration = try fields.decode(UInt64.self, forKey: .shellGeneration)
        atOffset = try fields.decode(UInt64.self, forKey: .atOffset)
    }
}

/// In-band authoritative PTY grid size marker (`type == "outputSize"`, explicit 0 for `atOffset`).
public struct AirTTYPTYOutputSizeControlMessage: Codable, Hashable, Sendable, Equatable {
    public let type: AirTTYPTYControlType
    public let cols: Int
    public let rows: Int
    public let atOffset: UInt64

    public init(cols: Int, rows: Int, atOffset: UInt64) {
        self.type = .outputSize
        self.cols = cols
        self.rows = rows
        self.atOffset = atOffset
    }

    private enum CodingKeys: String, CodingKey {
        case type, cols, rows, atOffset
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let decodedType = try fields.decode(AirTTYPTYControlType.self, forKey: .type)
        guard decodedType == .outputSize else {
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: fields, debugDescription: "Expected outputSize control type"
            )
        }
        let decodedCols = try fields.decode(Int.self, forKey: .cols)
        let decodedRows = try fields.decode(Int.self, forKey: .rows)
        guard decodedCols >= 2, decodedCols <= Int(UInt16.max) else {
            throw DecodingError.dataCorruptedError(
                forKey: .cols, in: fields, debugDescription: "PTY outputSize cols must be in 2...65535"
            )
        }
        guard decodedRows >= 1, decodedRows <= Int(UInt16.max) else {
            throw DecodingError.dataCorruptedError(
                forKey: .rows, in: fields, debugDescription: "PTY outputSize rows must be in 1...65535"
            )
        }
        type = decodedType
        cols = decodedCols
        rows = decodedRows
        atOffset = try fields.decode(UInt64.self, forKey: .atOffset)
    }
}

/// Client acknowledgement of writable shell generation after Q40 disposal (`type == "ackShellGeneration"`).
public struct AirTTYPTYAckShellGenerationControlMessage: Codable, Hashable, Sendable, Equatable {
    public let type: AirTTYPTYControlType
    public let shellGeneration: UInt64

    public init(shellGeneration: UInt64) {
        self.type = .ackShellGeneration
        self.shellGeneration = shellGeneration
    }

    private enum CodingKeys: String, CodingKey {
        case type, shellGeneration
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let decodedType = try fields.decode(AirTTYPTYControlType.self, forKey: .type)
        guard decodedType == .ackShellGeneration else {
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: fields, debugDescription: "Expected ackShellGeneration control type"
            )
        }
        type = decodedType
        shellGeneration = try fields.decode(UInt64.self, forKey: .shellGeneration)
    }
}

/// Payload for `PTYFrameClose` (frame type 4) identifying one host-arbitrated close request (P2-00 §2 Clause 6).
public struct AirTTYPTYCloseRequestPayload: Codable, Hashable, Sendable, Equatable {
    public static let maxRequestIDBytes = AirTTYConnectionWireConstants.ptyCloseRequestIDMaxBytes

    public let requestID: String

    public init(requestID: String) {
        self.requestID = requestID
    }

    public static func isValidRequestID(_ value: String) -> Bool {
        let count = value.utf8.count
        return count > 0 && count <= maxRequestIDBytes
    }

    private enum CodingKeys: String, CodingKey {
        case requestID
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let id = try fields.decode(String.self, forKey: .requestID)
        guard Self.isValidRequestID(id) else {
            throw DecodingError.dataCorruptedError(
                forKey: .requestID, in: fields,
                debugDescription: "PTY close requestID must be 1...\(Self.maxRequestIDBytes) UTF-8 bytes"
            )
        }
        requestID = id
    }
}

/// Dedicated host close-denial control frame (`type == "closeDenied"`, P2-00 §2 Clause 6).
public struct AirTTYPTYCloseDeniedControlMessage: Codable, Hashable, Sendable, Equatable {
    public let type: AirTTYPTYControlType
    public let requestID: String
    public let reason: String

    public init(requestID: String, reason: String) {
        self.type = .closeDenied
        self.requestID = requestID
        self.reason = reason
    }

    private enum CodingKeys: String, CodingKey {
        case type, requestID, reason
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let decodedType = try fields.decode(AirTTYPTYControlType.self, forKey: .type)
        guard decodedType == .closeDenied else {
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: fields, debugDescription: "Expected closeDenied control type"
            )
        }
        let id = try fields.decode(String.self, forKey: .requestID)
        guard AirTTYPTYCloseRequestPayload.isValidRequestID(id) else {
            throw DecodingError.dataCorruptedError(
                forKey: .requestID, in: fields,
                debugDescription: "PTY closeDenied requestID must be 1...\(AirTTYPTYCloseRequestPayload.maxRequestIDBytes) UTF-8 bytes"
            )
        }
        type = decodedType
        requestID = id
        reason = try fields.decode(String.self, forKey: .reason)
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
    case replayBoundary(AirTTYPTYReplayBoundaryControlMessage)
    case outputGeneration(AirTTYPTYOutputGenerationControlMessage)
    case outputSize(AirTTYPTYOutputSizeControlMessage)
    case ackShellGeneration(AirTTYPTYAckShellGenerationControlMessage)
    case closeDenied(AirTTYPTYCloseDeniedControlMessage)
    case managed(AirTTYPTYControlPayload)
    case error(AirTTYPTYErrorControlMessage)

    private enum CodingKeys: String, CodingKey { case type }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        switch try fields.decode(AirTTYPTYControlType.self, forKey: .type) {
        case .session:
            self = .session(try AirTTYPTYSessionControlMessage(from: decoder))
        case .route:
            self = .route(try AirTTYPTYRouteControlMessage(from: decoder))
        case .replayBoundary:
            self = .replayBoundary(try AirTTYPTYReplayBoundaryControlMessage(from: decoder))
        case .outputGeneration:
            self = .outputGeneration(try AirTTYPTYOutputGenerationControlMessage(from: decoder))
        case .outputSize:
            self = .outputSize(try AirTTYPTYOutputSizeControlMessage(from: decoder))
        case .ackShellGeneration:
            self = .ackShellGeneration(try AirTTYPTYAckShellGenerationControlMessage(from: decoder))
        case .closeDenied:
            self = .closeDenied(try AirTTYPTYCloseDeniedControlMessage(from: decoder))
        case .error:
            self = .error(try AirTTYPTYErrorControlMessage(from: decoder))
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
            guard session.replayUntil >= session.replayFrom else {
                throw AirTTYConnectionHTTP.protocolError("Invalid PTY replay range")
            }
            if let lease = session.control.controlLease {
                guard !lease.isEmpty, session.control.role == .controller else {
                    throw AirTTYConnectionHTTP.protocolError("Invalid PTY session controlLease")
                }
                required = ["pty.hosted", "pty.shellGeneration", "pty.replayFrom", "pty.replayUntil", "pty.resumeIntent"]
            } else {
                required = ["pty.hosted", "pty.shellGeneration", "pty.replayFrom", "pty.replayUntil"]
            }
        case .replayBoundary(let boundary):
            guard boundary.shellGeneration > 0 else {
                throw AirTTYConnectionHTTP.protocolError("Invalid PTY replay boundary shell generation")
            }
            if let lease = boundary.control.controlLease {
                guard !lease.isEmpty, boundary.control.role == .controller else {
                    throw AirTTYConnectionHTTP.protocolError("Invalid PTY replay boundary controlLease")
                }
                required = ["pty.hosted", "pty.replayFrom", "pty.replayUntil", "pty.shellGeneration", "pty.resumeIntent"]
            } else {
                required = ["pty.hosted", "pty.replayFrom", "pty.replayUntil", "pty.shellGeneration"]
            }
        case .outputGeneration(let generation):
            guard generation.shellGeneration > 0 else {
                throw AirTTYConnectionHTTP.protocolError("Invalid PTY output shell generation")
            }
            required = ["pty.outputGeneration", "pty.shellGeneration"]
        case .outputSize(let size):
            guard size.cols >= 2, size.cols <= Int(UInt16.max),
                  size.rows >= 1, size.rows <= Int(UInt16.max) else {
                throw AirTTYConnectionHTTP.protocolError("Invalid PTY output size dimensions")
            }
            required = ["pty.outputSize"]
        case .ackShellGeneration(let ack):
            guard ack.shellGeneration > 0 else {
                throw AirTTYConnectionHTTP.protocolError("Invalid PTY shell generation ack")
            }
            required = ["pty.outputGeneration", "pty.shellGeneration"]
        case .closeDenied(let denied):
            guard AirTTYPTYCloseRequestPayload.isValidRequestID(denied.requestID) else {
                throw AirTTYConnectionHTTP.protocolError("Invalid PTY closeDenied requestID")
            }
            required = ["pty.closeRequest"]
        case .managed(let message):
            if message.type == .presenceUpdate {
                if let lease = message.controlLease {
                    guard !lease.isEmpty, message.yourRole == AirTTYPTYControlState.Role.controller.rawValue else {
                        throw AirTTYConnectionHTTP.protocolError("Invalid PTY presence controlLease")
                    }
                    required = ["pty.resumeIntent"]
                } else {
                    return
                }
            } else {
                if message.controlLease != nil {
                    throw AirTTYConnectionHTTP.protocolError("Unexpected PTY controlLease on \(message.type.rawValue)")
                }
                switch message.type {
                case .shellReplaced:
                    required = ["pty.shellGeneration"]
                case .inputDropped:
                    required = ["pty.inputDropped"]
                case .overflowReset:
                    required = ["pty.replayFrom"]
                default:
                    return
                }
            }
        case .route, .error:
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
        case .replayBoundary(let payload): try payload.encode(to: encoder)
        case .outputGeneration(let payload): try payload.encode(to: encoder)
        case .outputSize(let payload): try payload.encode(to: encoder)
        case .ackShellGeneration(let payload): try payload.encode(to: encoder)
        case .closeDenied(let payload): try payload.encode(to: encoder)
        case .managed(let payload): try payload.encode(to: encoder)
        case .error(let payload): try payload.encode(to: encoder)
        }
    }
}
