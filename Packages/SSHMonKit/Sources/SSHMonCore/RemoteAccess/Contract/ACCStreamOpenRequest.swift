import Foundation

// MARK: - StreamKind, AttachMode, AccessScope & StreamOpenErrorCode (`ACC-00-interface.md §2.3, §3.3, §3.5`)

/// Frozen peer QUIC stream kinds (`§2.3`, `mesh/proto/stream_open.go`).
public enum ACCStreamKind: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case peerHello = "PEER_HELLO"
    case pingDiag = "PING_DIAG"
    case accessRequest = "ACCESS_REQUEST"
    case peerPTY = "PEER_PTY"
    case peerPTYCtrl = "PEER_PTY_CTRL"
    case peerSFTP = "PEER_SFTP"
    case hostSSH = "HOST_SSH"
    case subnetTCP = "SUBNET_TCP"
    case streamLocalPort = "STREAM_LOCAL_PORT"
    case peerMetrics = "PEER_METRICS"
}

/// Convenience constant matching Go `proto.StreamAccessRequest` (`§2.7`).
public let streamAccessRequestKind: ACCStreamKind = .accessRequest

/// Four `PEER_PTY` attach modes (`§3.3`).
public enum ACCPTYAttachMode: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case create
    case attach
    case observe
    case takeover
}

/// Authenticated caller ownership scope on a hosted PTY (`owner | guest`).
public enum ACCPTYAccessScope: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case owner
    case guest
}

/// Frozen 18 peer stream open error codes (5 existing + 13 Peer-channel ACC codes, `§3.5`).
public enum StreamOpenErrorCode: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case upgradeRequired
    case maxSessions
    case invalidRequest
    case sessionNotFound
    case sessionTerminated
    case offline
    case onlineSessionClosed
    case authorizationUnavailable
    case authorizationStale
    case accessDenied
    case accessRevoked
    case grantExpired
    case resourceScopeMismatch
    case confirmationExpired
    case interactionUnavailable
    case accessLimitReached
    case resumeUnavailable
    case privacyModeConflict

    public var connectionErrorCode: AirTTYConnectionErrorCode {
        switch self {
        case .upgradeRequired: .upgradeRequired
        case .maxSessions: .maxSessions
        case .invalidRequest: .invalidRequest
        case .sessionNotFound: .sessionNotFound
        case .sessionTerminated: .sessionTerminated
        case .offline: .offline
        case .onlineSessionClosed: .onlineSessionClosed
        case .authorizationUnavailable: .authorizationUnavailable
        case .authorizationStale: .authorizationStale
        case .accessDenied: .accessDenied
        case .accessRevoked: .accessRevoked
        case .grantExpired: .grantExpired
        case .resourceScopeMismatch: .resourceScopeMismatch
        case .confirmationExpired: .confirmationExpired
        case .interactionUnavailable: .interactionUnavailable
        case .accessLimitReached: .accessLimitReached
        case .resumeUnavailable: .resumeUnavailable
        case .privacyModeConflict: .privacyModeConflict
        }
    }
}

// MARK: - ACC 2.0 StreamOpenRequest (`§2.5, §3.3`)

/// ACC 2.0 peer QUIC stream open request enforcing the frozen 4-mode matrix (`§3.3`).
/// Legacy fields (`grantTicket`, `env`, `term`, `deviceName`, `name`) are absent and rejected on wire decode.
public struct ACCStreamOpenRequest: Codable, Hashable, Equatable, Sendable {
    public static let protocolVersion = "2.0"

    public var kind: ACCStreamKind
    public var controlProtocol: String
    public var accessID: AccessID?
    public var hostOnlineSessionID: OnlineSessionID?
    public var target: String?
    public var remotePort: UInt16?
    public var cols: UInt16?
    public var rows: UInt16?
    public var remoteTerminalOptions: RemoteTerminalOptions?
    public var sessionID: String?
    public var expectedShellGeneration: UInt64?
    public var resumable: Bool?
    public var resumeBackendID: BackendID?
    public var resumeOffset: UInt64?
    public var clientTime: Int64?
    public var cwd: String?
    public var command: String?
    public var args: [String]?
    public var attachMode: ACCPTYAttachMode?
    public var controlLease: String?
    public var ackedShellGeneration: UInt64?
    public var clientInstanceID: String?
    public var displayHintDeviceName: String?
    public var labels: [String: String]?
    public var ringCapacityBytes: Int?

    public init(
        kind: ACCStreamKind,
        controlProtocol: String = ACCStreamOpenRequest.protocolVersion,
        accessID: AccessID? = nil,
        hostOnlineSessionID: OnlineSessionID? = nil,
        target: String? = nil,
        remotePort: UInt16? = nil,
        cols: UInt16? = nil,
        rows: UInt16? = nil,
        remoteTerminalOptions: RemoteTerminalOptions? = nil,
        sessionID: String? = nil,
        expectedShellGeneration: UInt64? = nil,
        resumable: Bool? = nil,
        resumeBackendID: BackendID? = nil,
        resumeOffset: UInt64? = nil,
        clientTime: Int64? = nil,
        cwd: String? = nil,
        command: String? = nil,
        args: [String]? = nil,
        attachMode: ACCPTYAttachMode? = nil,
        controlLease: String? = nil,
        ackedShellGeneration: UInt64? = nil,
        clientInstanceID: String? = nil,
        displayHintDeviceName: String? = nil,
        labels: [String: String]? = nil,
        ringCapacityBytes: Int? = nil
    ) {
        self.kind = kind
        self.controlProtocol = controlProtocol
        self.accessID = accessID
        self.hostOnlineSessionID = hostOnlineSessionID
        self.target = target
        self.remotePort = remotePort
        self.cols = cols
        self.rows = rows
        self.remoteTerminalOptions = remoteTerminalOptions
        self.sessionID = sessionID
        self.expectedShellGeneration = expectedShellGeneration
        self.resumable = resumable
        self.resumeBackendID = resumeBackendID
        self.resumeOffset = resumeOffset
        self.clientTime = clientTime
        self.cwd = cwd
        self.command = command
        self.args = args
        self.attachMode = attachMode
        self.controlLease = controlLease
        self.ackedShellGeneration = ackedShellGeneration
        self.clientInstanceID = clientInstanceID
        self.displayHintDeviceName = displayHintDeviceName
        self.labels = labels
        self.ringCapacityBytes = ringCapacityBytes
    }

    /// Constructs the ACC 2.0 `ACCESS_REQUEST` stream open header (`§2.7`).
    public static func streamAccessRequest() -> ACCStreamOpenRequest {
        ACCStreamOpenRequest(kind: .accessRequest, controlProtocol: protocolVersion)
    }

    /// Strictly decodes and validates an ACC 2.0 `StreamOpenRequest` from raw JSON bytes,
    /// matching Go `proto.DecodeACCStreamOpenRequest` 1:1 (rejecting unknown, forbidden,
    /// zero-valued forbidden, null, duplicate, or trailing tokens).
    public static func decodeStrict(from data: Data) throws -> ACCStreamOpenRequest {
        let fields = try ACCStrictJSONScanner.parseTopLevelObject(data)
        if let optsData = fields["remoteTerminalOptions"], !ACCStrictCoding.isNullJSON(optsData) {
            _ = try RemoteTerminalOptions.decodeStrict(from: optsData)
        }
        return try AirTTYConnectionJSON.makeDecoder().decode(ACCStreamOpenRequest.self, from: data)
    }

    public func validate() throws {
        guard controlProtocol == Self.protocolVersion else {
            throw ACCContractError.invalidValue(field: "controlProtocol", reason: "requires \"\(Self.protocolVersion)\", got \"\(controlProtocol)\"")
        }
        switch kind {
        case .peerHello:
            try validateTransportControl(allowClientTime: false)
        case .pingDiag:
            try validateTransportControl(allowClientTime: true)
        case .accessRequest:
            try validateTransportControl(allowClientTime: false)
        case .peerPTY:
            try validatePeerPTY()
        case .peerSFTP, .hostSSH, .subnetTCP, .streamLocalPort, .peerMetrics, .peerPTYCtrl:
            try validateNonPTYBusiness()
        }
    }

    private func validateTransportControl(allowClientTime: Bool) throws {
        if !allowClientTime && clientTime != nil {
            throw ACCContractError.forbiddenField(field: "clientTime", context: kind.rawValue)
        }
        guard accessID == nil, hostOnlineSessionID == nil, target == nil, remotePort == nil,
              sessionID == nil, attachMode == nil, cols == nil, rows == nil,
              remoteTerminalOptions == nil, command == nil, args == nil, cwd == nil,
              labels == nil, ringCapacityBytes == nil, controlLease == nil,
              ackedShellGeneration == nil, expectedShellGeneration == nil,
              resumable == nil, resumeBackendID == nil, resumeOffset == nil,
              clientInstanceID == nil, displayHintDeviceName == nil else {
            throw ACCContractError.invalidValue(field: kind.rawValue, reason: "must not carry business or PTY fields")
        }
    }

    private func validatePeerPTY() throws {
        guard accessID != nil, hostOnlineSessionID != nil,
              let clientInstanceID, !ACCGoString.isBlank(clientInstanceID) else {
            throw ACCContractError.invalidValue(field: "PEER_PTY", reason: "requires accessId, hostOnlineSessionId, and clientInstanceId")
        }
        guard target == nil, remotePort == nil, clientTime == nil else {
            throw ACCContractError.invalidValue(field: "PEER_PTY", reason: "must not set target, remotePort, or clientTime")
        }
        guard let attachMode else {
            throw ACCContractError.missingRequiredField(field: "attachMode", context: "PEER_PTY")
        }
        switch attachMode {
        case .create:
            guard let cols, let rows, cols >= 2, rows >= 1 else {
                throw ACCContractError.invalidValue(field: "PEER_PTY.size", reason: "create requires cols >= 2 and rows >= 1")
            }
            guard sessionID == nil, resumeOffset == nil, resumeBackendID == nil,
                  controlLease == nil, ackedShellGeneration == nil, expectedShellGeneration == nil else {
                throw ACCContractError.invalidValue(field: "PEER_PTY.create", reason: "forbids sessionId, resume, lease, and shellGeneration fields")
            }
            try remoteTerminalOptions?.validate()
            try validateRemoteLaunchFields()
        case .attach, .takeover:
            guard let sessionID, !ACCGoString.isBlank(sessionID) else {
                throw ACCContractError.missingRequiredField(field: "sessionId", context: "PEER_PTY \(attachMode.rawValue)")
            }
            guard !hasLaunchFields else {
                throw ACCContractError.invalidValue(field: "PEER_PTY.\(attachMode.rawValue)", reason: "forbids launch fields")
            }
            if cols != nil || rows != nil {
                guard let cols, let rows, cols >= 2, rows >= 1 else {
                    throw ACCContractError.invalidValue(field: "PEER_PTY.size", reason: "optional size requires both cols >= 2 and rows >= 1")
                }
            }
            try validateResumeFields()
        case .observe:
            guard let sessionID, !ACCGoString.isBlank(sessionID) else {
                throw ACCContractError.missingRequiredField(field: "sessionId", context: "PEER_PTY observe")
            }
            guard !hasLaunchFields else {
                throw ACCContractError.invalidValue(field: "PEER_PTY.observe", reason: "forbids launch fields")
            }
            guard cols == nil, rows == nil, controlLease == nil, ackedShellGeneration == nil else {
                throw ACCContractError.invalidValue(field: "PEER_PTY.observe", reason: "forbids cols, rows, controlLease, and ackedShellGeneration")
            }
            try validateResumeFields()
        }
    }

    private func validateNonPTYBusiness() throws {
        guard accessID != nil, hostOnlineSessionID != nil else {
            throw ACCContractError.invalidValue(field: kind.rawValue, reason: "requires accessId and hostOnlineSessionId")
        }
        guard !hasLaunchFields, attachMode == nil, cols == nil, rows == nil, sessionID == nil,
              controlLease == nil, ackedShellGeneration == nil, expectedShellGeneration == nil,
              clientInstanceID == nil, clientTime == nil else {
            throw ACCContractError.invalidValue(field: kind.rawValue, reason: "forbids PTY fields")
        }
        switch kind {
        case .subnetTCP:
            guard remotePort == nil else {
                throw ACCContractError.forbiddenField(field: "remotePort", context: "SUBNET_TCP")
            }
            guard let target, ACCNetworkValidation.isValidHostPort(target) else {
                throw ACCContractError.invalidValue(field: "target", reason: "SUBNET_TCP requires valid host:port target")
            }
        case .streamLocalPort:
            guard target == nil else {
                throw ACCContractError.forbiddenField(field: "target", context: "STREAM_LOCAL_PORT")
            }
            guard let remotePort, remotePort > 0 else {
                throw ACCContractError.invalidValue(field: "remotePort", reason: "STREAM_LOCAL_PORT requires remotePort > 0")
            }
        default:
            guard target == nil, remotePort == nil else {
                throw ACCContractError.invalidValue(field: kind.rawValue, reason: "forbids target and remotePort")
            }
        }
        try validateResumeFields()
    }

    private var hasLaunchFields: Bool {
        remoteTerminalOptions != nil || command != nil || args != nil
            || cwd != nil || labels != nil || ringCapacityBytes != nil
    }

    private func validateResumeFields() throws {
        if (resumeBackendID != nil || resumeOffset != nil) && resumable != true {
            throw ACCContractError.invalidValue(field: "resume", reason: "resumeBackendId and resumeOffset require resumable=true")
        }
    }

    private func validateRemoteLaunchFields() throws {
        if let ringCapacityBytes, ringCapacityBytes <= 0 {
            throw ACCContractError.invalidValue(field: "ringCapacityBytes", reason: "must be > 0 when present")
        }
        if let command {
            guard !ACCGoString.isBlank(command),
                  !command.unicodeScalars.contains(where: { $0.value == 0 }) else {
                throw ACCContractError.invalidValue(field: "command", reason: "must be non-empty without NUL bytes")
            }
        }
        if let args {
            guard let command, !ACCGoString.isBlank(command) else {
                throw ACCContractError.invalidValue(field: "args", reason: "args requires non-empty command")
            }
            for (idx, arg) in args.enumerated() where arg.unicodeScalars.contains(where: { $0.value == 0 }) {
                throw ACCContractError.invalidValue(field: "args[\(idx)]", reason: "must not contain NUL byte")
            }
        }
        if let cwd, !ACCNetworkValidation.isValidNormalizedAbsoluteCwd(cwd) {
            throw ACCContractError.invalidValue(field: "cwd", reason: "must be a normalized absolute path without NUL bytes")
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind, controlProtocol, target, remotePort, cols, rows, remoteTerminalOptions
        case expectedShellGeneration, resumable, resumeOffset, clientTime, cwd, command, args
        case attachMode, controlLease, ackedShellGeneration, displayHintDeviceName, labels, ringCapacityBytes
        case accessID = "accessId"
        case hostOnlineSessionID = "hostOnlineSessionId"
        case sessionID = "sessionId"
        case resumeBackendID = "resumeBackendId"
        case clientInstanceID = "clientInstanceId"
    }

    private struct FieldSpec {
        let required: [String]
        let allowed: Set<String>
        init(required: [String], optional: [String] = []) {
            self.required = required
            self.allowed = Set(required).union(optional)
        }
    }

    private static let knownWireKeys: Set<String> = [
        "controlProtocol", "name", "kind", "accessId", "hostOnlineSessionId",
        "target", "remotePort", "cols", "rows", "term", "remoteTerminalOptions",
        "sessionId", "expectedShellGeneration", "resumable", "resumeBackendId",
        "resumeOffset", "grantTicket", "clientTime", "cwd", "command", "args",
        "env", "attachMode", "controlLease", "ackedShellGeneration",
        "clientInstanceId", "deviceName", "displayHintDeviceName", "labels",
        "ringCapacityBytes",
    ]

    private static let helloSpec = FieldSpec(required: ["controlProtocol", "kind"])
    private static let pingSpec = FieldSpec(required: ["controlProtocol", "kind"], optional: ["clientTime"])
    private static let accessSpec = FieldSpec(required: ["controlProtocol", "kind"])
    private static let ptyCreateSpec = FieldSpec(
        required: ["controlProtocol", "kind", "accessId", "hostOnlineSessionId", "attachMode", "clientInstanceId", "cols", "rows"],
        optional: ["remoteTerminalOptions", "command", "args", "cwd", "labels", "ringCapacityBytes", "resumable", "displayHintDeviceName"]
    )
    private static let ptyAttachSpec = FieldSpec(
        required: ["controlProtocol", "kind", "accessId", "hostOnlineSessionId", "attachMode", "clientInstanceId", "sessionId"],
        optional: ["cols", "rows", "resumable", "resumeOffset", "resumeBackendId", "controlLease", "ackedShellGeneration", "expectedShellGeneration", "displayHintDeviceName"]
    )
    private static let ptyObserveSpec = FieldSpec(
        required: ["controlProtocol", "kind", "accessId", "hostOnlineSessionId", "attachMode", "clientInstanceId", "sessionId"],
        optional: ["resumable", "resumeOffset", "resumeBackendId", "expectedShellGeneration", "displayHintDeviceName"]
    )
    private static let nonPTYBaseSpec = FieldSpec(
        required: ["controlProtocol", "kind", "accessId", "hostOnlineSessionId"],
        optional: ["resumable", "resumeBackendId", "resumeOffset", "displayHintDeviceName"]
    )
    private static let subnetSpec = FieldSpec(
        required: ["controlProtocol", "kind", "accessId", "hostOnlineSessionId", "target"],
        optional: ["resumable", "resumeBackendId", "resumeOffset", "displayHintDeviceName"]
    )
    private static let localPortSpec = FieldSpec(
        required: ["controlProtocol", "kind", "accessId", "hostOnlineSessionId", "remotePort"],
        optional: ["resumable", "resumeBackendId", "resumeOffset", "displayHintDeviceName"]
    )

    public init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: ACCAnyCodingKey.self)
        let presentKeys = Set(raw.allKeys.map(\.stringValue))
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedKind = try container.decode(ACCStreamKind.self, forKey: .kind)

        let spec: FieldSpec
        switch decodedKind {
        case .peerHello: spec = Self.helloSpec
        case .pingDiag: spec = Self.pingSpec
        case .accessRequest: spec = Self.accessSpec
        case .peerPTY:
            let mode = try container.decode(ACCPTYAttachMode.self, forKey: .attachMode)
            switch mode {
            case .create: spec = Self.ptyCreateSpec
            case .attach, .takeover: spec = Self.ptyAttachSpec
            case .observe: spec = Self.ptyObserveSpec
            }
        case .subnetTCP: spec = Self.subnetSpec
        case .streamLocalPort: spec = Self.localPortSpec
        case .peerSFTP, .hostSSH, .peerMetrics, .peerPTYCtrl: spec = Self.nonPTYBaseSpec
        }

        for key in raw.allKeys {
            let name = key.stringValue
            guard Self.knownWireKeys.contains(name) else {
                throw ACCContractError.unknownJSONField(name)
            }
            guard spec.allowed.contains(name) else {
                throw ACCContractError.forbiddenField(field: name, context: "ACC 2.0 \(decodedKind.rawValue)")
            }
            if try raw.decodeNil(forKey: key) {
                throw ACCContractError.nullField(field: name, context: "ACC 2.0 \(decodedKind.rawValue)")
            }
        }
        for reqKey in spec.required where !presentKeys.contains(reqKey) {
            throw ACCContractError.missingRequiredField(field: reqKey, context: "ACC 2.0 \(decodedKind.rawValue)")
        }

        kind = decodedKind
        controlProtocol = try container.decode(String.self, forKey: .controlProtocol)
        accessID = try container.decodeIfPresent(AccessID.self, forKey: .accessID)
        hostOnlineSessionID = try container.decodeIfPresent(OnlineSessionID.self, forKey: .hostOnlineSessionID)
        target = try container.decodeIfPresent(String.self, forKey: .target)
        remotePort = try container.decodeIfPresent(UInt16.self, forKey: .remotePort)
        cols = try container.decodeIfPresent(UInt16.self, forKey: .cols)
        rows = try container.decodeIfPresent(UInt16.self, forKey: .rows)
        remoteTerminalOptions = try container.decodeIfPresent(RemoteTerminalOptions.self, forKey: .remoteTerminalOptions)
        sessionID = try container.decodeIfPresent(String.self, forKey: .sessionID)
        expectedShellGeneration = try container.decodeIfPresent(UInt64.self, forKey: .expectedShellGeneration)
        resumable = try container.decodeIfPresent(Bool.self, forKey: .resumable)
        resumeBackendID = try container.decodeIfPresent(BackendID.self, forKey: .resumeBackendID)
        resumeOffset = try container.decodeIfPresent(UInt64.self, forKey: .resumeOffset)
        clientTime = try container.decodeIfPresent(Int64.self, forKey: .clientTime)
        cwd = try container.decodeIfPresent(String.self, forKey: .cwd)
        command = try container.decodeIfPresent(String.self, forKey: .command)
        args = try container.decodeIfPresent([String].self, forKey: .args)
        attachMode = try container.decodeIfPresent(ACCPTYAttachMode.self, forKey: .attachMode)
        controlLease = try container.decodeIfPresent(String.self, forKey: .controlLease)
        ackedShellGeneration = try container.decodeIfPresent(UInt64.self, forKey: .ackedShellGeneration)
        clientInstanceID = try container.decodeIfPresent(String.self, forKey: .clientInstanceID)
        displayHintDeviceName = try container.decodeIfPresent(String.self, forKey: .displayHintDeviceName)
        labels = try container.decodeIfPresent([String: String].self, forKey: .labels)
        ringCapacityBytes = try container.decodeIfPresent(Int.self, forKey: .ringCapacityBytes)

        if presentKeys.contains("displayHintDeviceName"),
           ACCGoString.isBlank(displayHintDeviceName ?? "") {
            throw ACCContractError.invalidValue(field: "displayHintDeviceName", reason: "must be non-empty when present")
        }
        if presentKeys.contains("controlLease"),
           ACCGoString.isBlank(controlLease ?? "") {
            throw ACCContractError.invalidValue(field: "controlLease", reason: "must be non-empty when present")
        }
        if presentKeys.contains("ackedShellGeneration"), (ackedShellGeneration ?? 0) == 0 {
            throw ACCContractError.invalidValue(field: "ackedShellGeneration", reason: "must be > 0 when present")
        }
        if presentKeys.contains("expectedShellGeneration"), (expectedShellGeneration ?? 0) == 0 {
            throw ACCContractError.invalidValue(field: "expectedShellGeneration", reason: "must be > 0 when present")
        }
        try validate()
    }
}
