import Foundation

public struct MeshNetPreferences: Codable, Equatable, Sendable {
    public var enablePortMap: Bool
    public var enablePublicStun: Bool
    public var directOnly: Bool
    public var publicStunServers: [String]

    public init(enablePortMap: Bool = false,
                enablePublicStun: Bool = false,
                directOnly: Bool = false,
                publicStunServers: [String] = []) {
        self.enablePortMap = enablePortMap
        self.enablePublicStun = enablePublicStun
        self.directOnly = directOnly
        self.publicStunServers = publicStunServers
    }

    enum CodingKeys: String, CodingKey {
        case enablePortMap, enablePublicStun, directOnly, publicStunServers
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enablePortMap = try c.decodeIfPresent(Bool.self, forKey: .enablePortMap) ?? false
        enablePublicStun = try c.decodeIfPresent(Bool.self, forKey: .enablePublicStun) ?? false
        directOnly = try c.decodeIfPresent(Bool.self, forKey: .directOnly) ?? false
        publicStunServers = try c.decodeIfPresent([String].self, forKey: .publicStunServers) ?? []
    }
}

/// A netd restart waiting for its PTY sessions to end, after netd found its
/// executable replaced (`/v1/status` `pendingRestart`, P2-11 patches F.2,
/// F.3). `sessions` are the live sessions' IDs: a confirmed restart names them.
public struct MeshPendingRestart: Codable, Equatable, Sendable {
    public var reason: String
    public var liveSessions: Int
    public var sessions: [String]

    public init(reason: String = "binaryReplaced", sessions: [String]) {
        self.reason = reason
        self.liveSessions = sessions.count
        self.sessions = sessions
    }
}

public struct MeshDaemonStatus: Codable, Equatable, Sendable {
    public var running: Bool
    public var hibernated: Bool
    public var version: String
    public var pid: Int
    public var activePTYCount: Int
    /// Present only while a restart waits for PTY sessions to end.
    public var pendingRestart: MeshPendingRestart?
    public var loggedIn: Bool
    public var serverUrl: String
    public var signalConnected: Bool
    public var selfNodeId: String
    public var selfPublicKey: String
    public var selfNatType: MeshNATType
    public var selfPolicy: MeshNodeSelfPolicy
    public var netPrefs: MeshNetPreferences
    public var portMapStatus: String
    public var udpRelayActive: Bool
    public var homeRelayId: String
    public var relayRegions: [MeshRelayRegion]
    public var localForwards: [MeshLocalForwardStatus]
    public var user: MeshUserInfo?
    public var peers: [MeshPeerRuntimeStatus]
    public var myShares: [MeshShareCodeInfo]
    public var receivedGrants: [MeshShareGrantInfo]

    public init(running: Bool = false,
                hibernated: Bool = false,
                version: String = "",
                pid: Int = 0,
                activePTYCount: Int = 0,
                pendingRestart: MeshPendingRestart? = nil,
                loggedIn: Bool = false,
                serverUrl: String = "",
                signalConnected: Bool = false,
                selfNodeId: String = "",
                selfPublicKey: String = "",
                selfNatType: MeshNATType = .unknown,
                selfPolicy: MeshNodeSelfPolicy = MeshNodeSelfPolicy(),
                netPrefs: MeshNetPreferences = MeshNetPreferences(),
                portMapStatus: String = "",
                udpRelayActive: Bool = false,
                homeRelayId: String = "",
                relayRegions: [MeshRelayRegion] = [],
                localForwards: [MeshLocalForwardStatus] = [],
                user: MeshUserInfo? = nil,
                peers: [MeshPeerRuntimeStatus] = [],
                myShares: [MeshShareCodeInfo] = [],
                receivedGrants: [MeshShareGrantInfo] = []) {
        self.running = running
        self.hibernated = hibernated
        self.version = version
        self.pid = pid
        self.activePTYCount = activePTYCount
        self.pendingRestart = pendingRestart
        self.loggedIn = loggedIn
        self.serverUrl = serverUrl
        self.signalConnected = signalConnected
        self.selfNodeId = selfNodeId
        self.selfPublicKey = selfPublicKey
        self.selfNatType = selfNatType
        self.selfPolicy = selfPolicy
        self.netPrefs = netPrefs
        self.portMapStatus = portMapStatus
        self.udpRelayActive = udpRelayActive
        self.homeRelayId = homeRelayId
        self.relayRegions = relayRegions
        self.localForwards = localForwards
        self.user = user
        self.peers = peers
        self.myShares = myShares
        self.receivedGrants = receivedGrants
    }

    enum CodingKeys: String, CodingKey {
        case running, hibernated, version, pid, activePTYCount, pendingRestart, loggedIn, serverUrl, signalConnected
        case selfNodeId, selfPublicKey, selfNatType, selfPolicy
        case netPrefs, portMapStatus, udpRelayActive, homeRelayId, relayRegions, localForwards
        case user, peers, myShares, receivedGrants
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        running = try c.decodeIfPresent(Bool.self, forKey: .running) ?? false
        hibernated = try c.decodeIfPresent(Bool.self, forKey: .hibernated) ?? false
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        pid = try c.decodeIfPresent(Int.self, forKey: .pid) ?? 0
        activePTYCount = try c.decodeIfPresent(Int.self, forKey: .activePTYCount) ?? 0
        pendingRestart = try c.decodeIfPresent(MeshPendingRestart.self, forKey: .pendingRestart)
        loggedIn = try c.decodeIfPresent(Bool.self, forKey: .loggedIn) ?? false
        serverUrl = try c.decodeIfPresent(String.self, forKey: .serverUrl) ?? ""
        signalConnected = try c.decodeIfPresent(Bool.self, forKey: .signalConnected) ?? false
        selfNodeId = try c.decodeIfPresent(String.self, forKey: .selfNodeId) ?? ""
        selfPublicKey = try c.decodeIfPresent(String.self, forKey: .selfPublicKey) ?? ""
        selfNatType = try c.decodeIfPresent(MeshNATType.self, forKey: .selfNatType) ?? .unknown
        selfPolicy = try c.decodeIfPresent(MeshNodeSelfPolicy.self, forKey: .selfPolicy) ?? MeshNodeSelfPolicy()
        netPrefs = try c.decodeIfPresent(MeshNetPreferences.self, forKey: .netPrefs) ?? MeshNetPreferences()
        portMapStatus = try c.decodeIfPresent(String.self, forKey: .portMapStatus) ?? ""
        udpRelayActive = try c.decodeIfPresent(Bool.self, forKey: .udpRelayActive) ?? false
        homeRelayId = try c.decodeIfPresent(String.self, forKey: .homeRelayId) ?? ""
        relayRegions = try c.decodeIfPresent([MeshRelayRegion].self, forKey: .relayRegions) ?? []
        localForwards = try c.decodeIfPresent([MeshLocalForwardStatus].self, forKey: .localForwards) ?? []
        user = try c.decodeIfPresent(MeshUserInfo.self, forKey: .user)
        peers = try c.decodeIfPresent([MeshPeerRuntimeStatus].self, forKey: .peers) ?? []
        myShares = try c.decodeIfPresent([MeshShareCodeInfo].self, forKey: .myShares) ?? []
        receivedGrants = try c.decodeIfPresent([MeshShareGrantInfo].self, forKey: .receivedGrants) ?? []
    }
}

// MARK: - Local IPC Envelopes

public struct MeshDaemonAuthRequest: Codable, Equatable, Sendable {
    public var serverUrl: String
    public var username: String
    public var password: String
    public var totpCode: String?
    public var deviceName: String

    public init(serverUrl: String, username: String, password: String, totpCode: String? = nil, deviceName: String) {
        self.serverUrl = serverUrl
        self.username = username
        self.password = password
        self.totpCode = totpCode
        self.deviceName = deviceName
    }
}

public struct MeshApproveNodeRequest: Codable, Equatable, Sendable {
    public var nodeId: String
    public var approved: Bool
    public init(nodeId: String, approved: Bool) {
        self.nodeId = nodeId
        self.approved = approved
    }
}

public struct MeshDeleteNodeRequest: Codable, Equatable, Sendable {
    public var nodeId: String
    public init(nodeId: String) {
        self.nodeId = nodeId
    }
}

public struct MeshTrustPeerKeyRequest: Codable, Equatable, Sendable {
    public var nodeId: String
    public init(nodeId: String) { self.nodeId = nodeId }
}

public struct MeshRevokeShareRequest: Codable, Equatable, Sendable {
    public var shareId: String
    public init(shareId: String) { self.shareId = shareId }
}

public struct MeshRevokeGrantRequest: Codable, Equatable, Sendable {
    public var grantId: String
    public init(grantId: String) { self.grantId = grantId }
}

public struct MeshRedeemShareIPCRequest: Codable, Equatable, Sendable {
    public var serverUrl: String
    public var code: String
    public init(serverUrl: String, code: String) {
        self.serverUrl = serverUrl
        self.code = code
    }
}

public struct MeshPingPeerRequest: Codable, Equatable, Sendable {
    public var nodeId: String
    public var preferCached: Bool?
    public var maxAgeMs: Int64?

    public init(nodeId: String, preferCached: Bool? = nil, maxAgeMs: Int64? = nil) {
        self.nodeId = nodeId
        self.preferCached = preferCached
        self.maxAgeMs = maxAgeMs
    }
}

/// `POST /v1/restart` (P2-11 patch F.3): the sessions the user confirmed ending.
public struct MeshRestartRequest: Codable, Equatable, Sendable {
    public var confirmedSessions: [String]

    public init(confirmedSessions: [String]) {
        self.confirmedSessions = confirmedSessions
    }
}

public struct MeshOKResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public init(ok: Bool) { self.ok = ok }
}

public struct MeshAPIErrorResponse: Codable, Equatable, Sendable {
    public var error: String
    public var totpRequired: Bool
    /// A machine-readable reason, e.g. `sessionsChanged` (P2-11 patch F.3).
    public var code: String?

    public init(error: String, totpRequired: Bool = false, code: String? = nil) {
        self.error = error
        self.totpRequired = totpRequired
        self.code = code
    }

    enum CodingKeys: String, CodingKey {
        case error, totpRequired, code
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        error = try c.decode(String.self, forKey: .error)
        totpRequired = try c.decodeIfPresent(Bool.self, forKey: .totpRequired) ?? false
        code = try c.decodeIfPresent(String.self, forKey: .code)
    }
}

// MARK: - HOST_SSH (macOS Remote Login) Local Probe

/// Response of `GET /v1/host-ssh/probe?port=<n>`: whether this Mac's own loopback `sshd`
/// (System Settings › General › Sharing › Remote Login) answers with an `SSH-2.0` banner.
public struct MeshHostSSHProbeResult: Codable, Equatable, Sendable {
    public var reachable: Bool
    public var port: Int
    public var banner: String
    public var error: String

    public init(reachable: Bool = false, port: Int = MeshHostSSHPort.defaultPort, banner: String = "", error: String = "") {
        self.reachable = reachable
        self.port = port
        self.banner = banner
        self.error = error
    }

    enum CodingKeys: String, CodingKey {
        case reachable, port, banner, error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reachable = try c.decodeIfPresent(Bool.self, forKey: .reachable) ?? false
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? MeshHostSSHPort.defaultPort
        banner = try c.decodeIfPresent(String.self, forKey: .banner) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
    }

    /// Query path for the local control API (port is clamped to the valid range).
    public static func probePath(port: Int) -> String {
        "/v1/host-ssh/probe?port=\(MeshHostSSHPort.effective(port))"
    }
}
