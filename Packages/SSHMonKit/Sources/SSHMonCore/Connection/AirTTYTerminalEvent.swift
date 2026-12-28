import Foundation

/// Trust scope of the current PTY attachment derived by netd from the authenticated caller (§2, §6.2).
public enum AirTTYAttachAccessScope: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case owner
    case guest
}

/// Distinguishes write-control denial from host close denial on `.controlDenied` (P2-00 §2 Clause 6).
public enum AirTTYControlDeniedKind: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case write
    case close
}

/// Control role and write-arbitration state for the current PTY attachment (§2).
public struct AirTTYPTYControlState: Codable, Hashable, Sendable, Equatable {
    public enum Role: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
        case controller
        case observer
    }

    public let role: Role
    public let writeMode: String
    public let controllerDeviceName: String?
    public let controlLease: String?
    /// Connection-minted local arbitration epoch (not serialized on wire, excluded from wire equality).
    var arbitrationEpoch: UInt64?
    /// Non-wire host controller attachment ID populated from `presence_update` / `control_denied`
    /// (not serialized on wire, excluded from `Codable` and `Equatable`/`Hashable`).
    public var controllerID: UInt64?

    public init(
        role: Role,
        writeMode: String,
        controllerDeviceName: String? = nil,
        controlLease: String? = nil,
        controllerID: UInt64? = nil
    ) {
        self.role = role
        self.writeMode = writeMode
        self.controllerDeviceName = controllerDeviceName
        self.controlLease = controlLease
        self.arbitrationEpoch = nil
        self.controllerID = controllerID.flatMap { $0 == 0 ? nil : $0 }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.role == rhs.role
            && lhs.writeMode == rhs.writeMode
            && lhs.controllerDeviceName == rhs.controllerDeviceName
            && lhs.controlLease == rhs.controlLease
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(role)
        hasher.combine(writeMode)
        hasher.combine(controllerDeviceName)
        hasher.combine(controlLease)
    }

    private enum CodingKeys: String, CodingKey {
        case role, writeMode, controllerDeviceName, controlLease
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        role = try fields.decode(Role.self, forKey: .role)
        writeMode = try fields.decode(String.self, forKey: .writeMode)
        guard writeMode == "exclusive" || writeMode == "shared" else {
            throw DecodingError.dataCorruptedError(
                forKey: .writeMode, in: fields, debugDescription: "Invalid PTY write mode \(writeMode)"
            )
        }
        controllerDeviceName = try fields.decodeIfPresent(String.self, forKey: .controllerDeviceName)
        if let lease = try fields.decodeIfPresent(String.self, forKey: .controlLease) {
            guard !lease.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .controlLease, in: fields, debugDescription: "PTY controlLease must be non-empty when present"
                )
            }
            guard role == .controller else {
                throw DecodingError.dataCorruptedError(
                    forKey: .controlLease, in: fields, debugDescription: "PTY observer control state must not carry controlLease"
                )
            }
            controlLease = lease
        } else {
            controlLease = nil
        }
        arbitrationEpoch = nil
        controllerID = nil
    }

    /// True when this attachment or another active attachment currently holds PTY control.
    public var hasActiveController: Bool {
        role == .controller
            || !(controllerDeviceName?.isEmpty ?? true)
            || (controllerID ?? 0) != 0
    }

    /// Writable iff the confirmed role is controller or the session write mode is shared (§2).
    var canWrite: Bool {
        role == .controller || writeMode == "shared"
    }
}

/// Immutable attachment metadata emitted once per opened PTY stream (§2).
public struct AirTTYTerminalAttachedInfo: Sendable, Equatable {
    // Local identity only. Synthetic transports use the session ID.
    var writeHandleID: String
    public let sessionID: String
    public let ptySessionID: String?
    public let route: AirTTYRoute
    public let resumed: Bool
    public let replayFrom: UInt64
    public let replayUntil: UInt64
    public let shellGeneration: UInt64
    public let replacedSession: Bool
    public let accessScope: AirTTYAttachAccessScope?

    public init(
        sessionID: String,
        ptySessionID: String?,
        route: AirTTYRoute,
        resumed: Bool,
        replayFrom: UInt64,
        replayUntil: UInt64,
        shellGeneration: UInt64,
        replacedSession: Bool,
        accessScope: AirTTYAttachAccessScope? = nil
    ) {
        self.writeHandleID = sessionID
        self.sessionID = sessionID
        self.ptySessionID = ptySessionID
        self.route = route
        self.resumed = resumed
        self.replayFrom = replayFrom
        self.replayUntil = replayUntil
        self.shellGeneration = shellGeneration
        self.replacedSession = replacedSession
        self.accessScope = accessScope
    }
}

/// One ordered output segment carrying its classification, real stream offset range, and producing generation (§2).
public struct AirTTYTerminalOutput: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case live
        case replay
        case synthetic
    }

    public let bytes: Data
    public let kind: Kind
    public let offsets: Range<UInt64>
    public let shellGeneration: UInt64

    public init(
        bytes: Data,
        kind: Kind,
        offsets: Range<UInt64>,
        shellGeneration: UInt64
    ) {
        self.bytes = bytes
        self.kind = kind
        self.offsets = offsets
        self.shellGeneration = shellGeneration
    }
}

/// First-open intent passed to `TerminalPTYTransport.start(_:)` (§2).
public enum AirTTYTerminalOpenIntent: Sendable, Equatable {
    case new
    case restore(AirTTYPTYResume)
}

/// Ordered terminal transport events delivered over L2 (§2).
public enum AirTTYTerminalEvent: Sendable, Equatable {
    case attached(AirTTYTerminalAttachedInfo)
    case output(AirTTYTerminalOutput)
    case outputSize(cols: Int, rows: Int, atOffset: UInt64)
    case streamGap(resumeAt: UInt64)
    case replayLegChanged(leg: UInt64, inReplay: Bool)
    case replayEnded(at: UInt64)
    case shellReplaced(generation: UInt64)
    case routeChanged(AirTTYRoute)
    case controlChanged(AirTTYPTYControlState)
    case controlDenied(reason: String, kind: AirTTYControlDeniedKind = .write)
    case reconnecting(attempt: Int, retryInSeconds: Double?)
    case reconnected
    case input(AirTTYPTYInputEvent)
    case daemonRestarting
    case reconnectFailed(AirTTYConnError)
    case ended(exitCode: Int32?, error: AirTTYConnError?)
}
