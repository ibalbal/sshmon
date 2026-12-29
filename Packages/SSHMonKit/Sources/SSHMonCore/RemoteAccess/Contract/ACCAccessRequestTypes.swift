import Foundation

// MARK: - ACCESS_REQUEST / ACCESS_RESPONSE (`ACC-00-interface.md §2.7, §3.4`)

/// Three frozen `ACCESS_REQUEST` stream actions (`§2.7`).
public enum AccessRequestAction: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case request
    case wait
    case cancel
}

/// Authorization source selector on `ACCESS_REQUEST` (`§2.8 #2, §3.4`).
public enum AccessSubjectKind: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case ownDevice
    case shareGrant
}

/// Explicit authorization source on `ACCESS_REQUEST` (`§2.8 #2, §3.4`).
public struct AccessSubject: Codable, Hashable, Equatable, Sendable {
    public var kind: AccessSubjectKind
    public var grantID: GrantID?

    public init(kind: AccessSubjectKind, grantID: GrantID? = nil) {
        self.kind = kind
        self.grantID = grantID
    }

    public func validate() throws {
        switch kind {
        case .ownDevice:
            guard grantID == nil else {
                throw ACCContractError.invalidValue(field: "subject.grantId", reason: "ownDevice subject must not set grantId")
            }
        case .shareGrant:
            guard grantID != nil else {
                throw ACCContractError.invalidValue(field: "subject.grantId", reason: "shareGrant subject requires valid grantId")
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case grantID = "grantId"
    }

    public init(from decoder: Decoder) throws {
        let raw = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: ["kind", "grantId"])
        try ACCStrictCoding.rejectNullKeys(in: raw)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(AccessSubjectKind.self, forKey: .kind)
        grantID = try container.decodeIfPresent(GrantID.self, forKey: .grantID)
        try validate()
    }
}

/// Distinguishes host-wide vs single-session targets (`§2.4, §3.4`).
public enum AccessResourceKind: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case host
    case terminalSession
}

/// Target resource on `ACCESS_REQUEST` (`§2.4, §3.4`).
public struct AccessResource: Codable, Hashable, Equatable, Sendable {
    public var kind: AccessResourceKind
    public var sessionID: String?
    public var expectedShellGeneration: UInt64?

    public init(
        kind: AccessResourceKind,
        sessionID: String? = nil,
        expectedShellGeneration: UInt64? = nil
    ) {
        self.kind = kind
        self.sessionID = sessionID
        self.expectedShellGeneration = expectedShellGeneration
    }

    public func validate() throws {
        switch kind {
        case .host:
            guard (sessionID == nil || sessionID == ""), (expectedShellGeneration == nil || expectedShellGeneration == 0) else {
                throw ACCContractError.invalidValue(
                    field: "resource",
                    reason: "host resource must not set sessionId or expectedShellGeneration"
                )
            }
        case .terminalSession:
            guard let sessionID, !ACCGoString.isBlank(sessionID) else {
                throw ACCContractError.invalidValue(field: "resource.sessionId", reason: "terminalSession resource requires sessionId")
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case sessionID = "sessionId"
        case expectedShellGeneration
    }

    public init(from decoder: Decoder) throws {
        let raw = try ACCStrictCoding.rejectUnknownKeys(
            in: decoder,
            allowed: ["kind", "sessionId", "expectedShellGeneration"]
        )
        try ACCStrictCoding.rejectNullKeys(in: raw)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(AccessResourceKind.self, forKey: .kind)
        sessionID = try container.decodeIfPresent(String.self, forKey: .sessionID)
        expectedShellGeneration = try container.decodeIfPresent(UInt64.self, forKey: .expectedShellGeneration)
        try validate()
    }
}

/// Normalized port and CIDR constraints for `port.forward` / `lan.access` (`§2.2, §2.7, §3.4`).
public struct AccessTargets: Codable, Hashable, Equatable, Sendable {
    public var ports: [UInt16]
    public var cidrs: [String]

    public init(ports: [UInt16] = [], cidrs: [String] = []) {
        self.ports = ports
        self.cidrs = cidrs
    }

    public func validate() throws {
        for (index, port) in ports.enumerated() where port == 0 {
            throw ACCContractError.invalidValue(field: "targets.ports[\(index)]", reason: "must be 1..65535")
        }
        for (index, cidr) in cidrs.enumerated() where !ACCNetworkValidation.isValidCIDR(cidr) {
            throw ACCContractError.invalidValue(field: "targets.cidrs[\(index)]", reason: "invalid CIDR \"\(cidr)\"")
        }
    }

    public init(from decoder: Decoder) throws {
        _ = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: ["ports", "cidrs"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ports = try container.decode([UInt16].self, forKey: .ports)
        cidrs = try container.decode([String].self, forKey: .cidrs)
        try validate()
    }
}

/// Payload sent on `ACCESS_REQUEST` streams (`§2.7, §3.4`).
public struct AccessRequest: Codable, Hashable, Equatable, Sendable {
    public var action: AccessRequestAction
    public var requestID: RequestID
    public var peerOnlineSessionID: OnlineSessionID?
    public var subject: AccessSubject?
    public var resource: AccessResource?
    public var capabilities: [RemoteCapability]?
    public var targets: AccessTargets?
    public var displayHintDeviceName: String?

    public init(
        action: AccessRequestAction,
        requestID: RequestID,
        peerOnlineSessionID: OnlineSessionID? = nil,
        subject: AccessSubject? = nil,
        resource: AccessResource? = nil,
        capabilities: [RemoteCapability]? = nil,
        targets: AccessTargets? = nil,
        displayHintDeviceName: String? = nil
    ) {
        self.action = action
        self.requestID = requestID
        self.peerOnlineSessionID = peerOnlineSessionID
        self.subject = subject
        self.resource = resource
        self.capabilities = capabilities
        self.targets = targets
        self.displayHintDeviceName = displayHintDeviceName
    }

    public func validate() throws {
        if action == .wait || action == .cancel {
            guard subject == nil, resource == nil, (capabilities?.isEmpty ?? true), targets == nil else {
                throw ACCContractError.invalidValue(
                    field: "action",
                    reason: "action \"\(action.rawValue)\" must not carry subject, resource, capabilities, or targets"
                )
            }
            return
        }
        guard peerOnlineSessionID != nil else {
            throw ACCContractError.invalidValue(field: "peerOnlineSessionId", reason: "request action requires valid peerOnlineSessionId")
        }
        guard let subject else {
            throw ACCContractError.invalidValue(field: "subject", reason: "request action requires subject")
        }
        try subject.validate()
        guard let resource else {
            throw ACCContractError.invalidValue(field: "resource", reason: "request action requires resource")
        }
        try resource.validate()
        try targets?.validate()
        guard let capabilities, !capabilities.isEmpty else {
            throw ACCContractError.invalidValue(field: "capabilities", reason: "request action requires at least one capability")
        }
        var seenCaps: Set<RemoteCapability> = []
        var needPorts = false
        var needCIDRs = false
        for cap in capabilities {
            guard seenCaps.insert(cap).inserted else {
                throw ACCContractError.invalidValue(field: "capabilities", reason: "duplicate requested capability \"\(cap.rawValue)\"")
            }
            if resource.kind == .terminalSession && !cap.allowedInSingleSessionShare {
                throw ACCContractError.invalidValue(
                    field: "capabilities",
                    reason: "capability \"\(cap.rawValue)\" is forbidden on terminalSession resource"
                )
            }
            if cap == .portForward {
                needPorts = true
            } else if cap == .lanAccess {
                needPorts = true
                needCIDRs = true
            }
        }
        if needPorts && (targets?.ports.isEmpty ?? true) {
            throw ACCContractError.invalidValue(field: "targets.ports", reason: "port.forward and lan.access require non-empty targets.ports")
        }
        if needCIDRs && (targets?.cidrs.isEmpty ?? true) {
            throw ACCContractError.invalidValue(field: "targets.cidrs", reason: "lan.access requires non-empty targets.cidrs")
        }
    }

    private enum CodingKeys: String, CodingKey {
        case action
        case requestID = "requestId"
        case peerOnlineSessionID = "peerOnlineSessionId"
        case subject
        case resource
        case capabilities
        case targets
        case displayHintDeviceName
    }

    private static let allowedKeys: Set<String> = [
        "action", "requestId", "peerOnlineSessionId", "subject",
        "resource", "capabilities", "targets", "displayHintDeviceName",
    ]

    public init(from decoder: Decoder) throws {
        let raw = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        try ACCStrictCoding.rejectNullKeys(in: raw)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        action = try container.decode(AccessRequestAction.self, forKey: .action)
        requestID = try container.decode(RequestID.self, forKey: .requestID)
        peerOnlineSessionID = try container.decodeIfPresent(OnlineSessionID.self, forKey: .peerOnlineSessionID)
        subject = try container.decodeIfPresent(AccessSubject.self, forKey: .subject)
        resource = try container.decodeIfPresent(AccessResource.self, forKey: .resource)
        capabilities = try container.decodeIfPresent([RemoteCapability].self, forKey: .capabilities)
        targets = try container.decodeIfPresent(AccessTargets.self, forKey: .targets)
        displayHintDeviceName = try container.decodeIfPresent(String.self, forKey: .displayHintDeviceName)
        try validate()
    }
}

/// Distinguishes non-terminal `"pending"` from terminal `"allowed"` / `"denied"` (`§2.7, §3.5`).
public enum AccessResponseStatus: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case pending
    case allowed
    case denied

    public var isTerminal: Bool {
        self == .allowed || self == .denied
    }
}

/// Response returned on `ACCESS_REQUEST` streams (`§2.7, §3.4`).
public struct AccessResponse: Codable, Hashable, Equatable, Sendable {
    public var status: AccessResponseStatus
    public var requestID: RequestID
    public var deadline: ACCTimestamp?
    public var accessID: AccessID?
    public var hostOnlineSessionID: OnlineSessionID?
    public var grantedCapabilities: [RemoteCapability]?
    public var visibleFromOffset: UInt64?
    public var grantExpiresAt: ACCTimestamp?
    public var leaseExpiresAt: ACCTimestamp?
    public var errorCode: StreamOpenErrorCode?
    public var error: String?
    public var upgrade: AirTTYUpgrade?

    public init(
        status: AccessResponseStatus,
        requestID: RequestID,
        deadline: ACCTimestamp? = nil,
        accessID: AccessID? = nil,
        hostOnlineSessionID: OnlineSessionID? = nil,
        grantedCapabilities: [RemoteCapability]? = nil,
        visibleFromOffset: UInt64? = nil,
        grantExpiresAt: ACCTimestamp? = nil,
        leaseExpiresAt: ACCTimestamp? = nil,
        errorCode: StreamOpenErrorCode? = nil,
        error: String? = nil,
        upgrade: AirTTYUpgrade? = nil
    ) {
        self.status = status
        self.requestID = requestID
        self.deadline = deadline
        self.accessID = accessID
        self.hostOnlineSessionID = hostOnlineSessionID
        self.grantedCapabilities = grantedCapabilities
        self.visibleFromOffset = visibleFromOffset
        self.grantExpiresAt = grantExpiresAt
        self.leaseExpiresAt = leaseExpiresAt
        self.errorCode = errorCode
        self.error = error
        self.upgrade = upgrade
    }

    public func validate() throws {
        switch status {
        case .pending:
            guard let deadline else {
                throw ACCContractError.invalidValue(field: "deadline", reason: "pending access response requires deadline")
            }
            try ACCTimestampValidation.requireNonZero(deadline, field: "accessResponse.deadline")
            guard accessID == nil, hostOnlineSessionID == nil, (grantedCapabilities?.isEmpty ?? true),
                  visibleFromOffset == nil, grantExpiresAt == nil, leaseExpiresAt == nil,
                  errorCode == nil, (error == nil || error == ""), upgrade == nil else {
                throw ACCContractError.invalidValue(
                    field: "accessResponse",
                    reason: "pending access response must not carry terminal allow/deny fields"
                )
            }
        case .allowed:
            guard accessID != nil else {
                throw ACCContractError.invalidValue(field: "accessId", reason: "allowed access response requires valid accessId")
            }
            guard hostOnlineSessionID != nil else {
                throw ACCContractError.invalidValue(field: "hostOnlineSessionId", reason: "allowed access response requires valid hostOnlineSessionId")
            }
            guard let grantedCapabilities, !grantedCapabilities.isEmpty else {
                throw ACCContractError.invalidValue(field: "grantedCapabilities", reason: "allowed access response requires grantedCapabilities")
            }
            var seen: Set<RemoteCapability> = []
            for cap in grantedCapabilities {
                guard seen.insert(cap).inserted else {
                    throw ACCContractError.invalidValue(field: "grantedCapabilities", reason: "duplicate granted capability \"\(cap.rawValue)\"")
                }
            }
            if let grantExpiresAt {
                try ACCTimestampValidation.requireNonZero(grantExpiresAt, field: "accessResponse.grantExpiresAt")
            }
            guard let leaseExpiresAt else {
                throw ACCContractError.invalidValue(field: "leaseExpiresAt", reason: "allowed access response requires leaseExpiresAt")
            }
            try ACCTimestampValidation.requireNonZero(leaseExpiresAt, field: "accessResponse.leaseExpiresAt")
            guard deadline == nil, errorCode == nil, (error == nil || error == ""), upgrade == nil else {
                throw ACCContractError.invalidValue(
                    field: "accessResponse",
                    reason: "allowed access response must not carry pending or deny fields"
                )
            }
        case .denied:
            guard let errorCode else {
                throw ACCContractError.invalidValue(field: "errorCode", reason: "denied access response requires valid errorCode")
            }
            if errorCode == .upgradeRequired {
                try ACCUpgradeValidation.validate(upgrade, expectedTarget: .peerNetd)
            } else if upgrade != nil {
                throw ACCContractError.invalidValue(field: "upgrade", reason: "upgrade payload is only valid with upgradeRequired errorCode")
            }
            guard deadline == nil, accessID == nil, hostOnlineSessionID == nil,
                  (grantedCapabilities?.isEmpty ?? true), visibleFromOffset == nil,
                  grantExpiresAt == nil, leaseExpiresAt == nil else {
                throw ACCContractError.invalidValue(
                    field: "accessResponse",
                    reason: "denied access response must not carry pending or allow fields"
                )
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case status
        case requestID = "requestId"
        case deadline
        case accessID = "accessId"
        case hostOnlineSessionID = "hostOnlineSessionId"
        case grantedCapabilities
        case visibleFromOffset
        case grantExpiresAt
        case leaseExpiresAt
        case errorCode
        case error
        case upgrade
    }

    private static let allowedKeys: Set<String> = [
        "status", "requestId", "deadline", "accessId", "hostOnlineSessionId",
        "grantedCapabilities", "visibleFromOffset", "grantExpiresAt",
        "leaseExpiresAt", "errorCode", "error", "upgrade",
    ]

    public init(from decoder: Decoder) throws {
        let raw = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        try ACCStrictCoding.rejectNullKeys(in: raw)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        status = try container.decode(AccessResponseStatus.self, forKey: .status)
        requestID = try container.decode(RequestID.self, forKey: .requestID)
        deadline = try container.decodeIfPresent(ACCTimestamp.self, forKey: .deadline)
        accessID = try container.decodeIfPresent(AccessID.self, forKey: .accessID)
        hostOnlineSessionID = try container.decodeIfPresent(OnlineSessionID.self, forKey: .hostOnlineSessionID)
        grantedCapabilities = try container.decodeIfPresent([RemoteCapability].self, forKey: .grantedCapabilities)
        visibleFromOffset = try container.decodeIfPresent(UInt64.self, forKey: .visibleFromOffset)
        grantExpiresAt = try container.decodeIfPresent(ACCTimestamp.self, forKey: .grantExpiresAt)
        leaseExpiresAt = try container.decodeIfPresent(ACCTimestamp.self, forKey: .leaseExpiresAt)
        errorCode = try container.decodeIfPresent(StreamOpenErrorCode.self, forKey: .errorCode)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        upgrade = try container.decodeIfPresent(AirTTYUpgrade.self, forKey: .upgrade)
        try validate()
    }
}
