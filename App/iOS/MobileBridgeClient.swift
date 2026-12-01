import SSHMonCore
import Foundation
import SSHMonMobileCore
import SSHMonShared

// MARK: - Go Bridge Wire Structs

public struct MobileAuthBundle: Codable, Equatable, Sendable {
    public var serverUrl: String
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Int64
    public var serverPublicKey: String?
    public var deviceName: String?
    public var user: MeshUserInfo
    public var status: MeshDaemonStatus?
}

public struct MobileHostKeyCheck: Codable, Equatable, Sendable {
    public var scopeKey: String
    public var target: String
    public var keyType: String
    public var fingerprint: String
    public var isJumpHost: Bool
    public var changed: Bool
    public var previousKeyType: String?
    public var previousFingerprint: String?
}

public struct MobilePromptEvent: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var check: MobileHostKeyCheck
}

public struct MobileTrustedHostKey: Codable, Equatable, Sendable, Identifiable {
    public var id: String { scopeKey }
    public var scopeKey: String
    public var target: String
    public var keyType: String
    public var fingerprint: String
    public var trustedAt: String?
}

public enum MobileChannelTransport: String, Codable, CaseIterable, Sendable, Identifiable {
    case direct = "direct"
    case jump = "jump"
    case meshPeer = "mesh_peer"
    case meshSubnet = "mesh_subnet"
    /// Mesh `HOST_SSH`: the peer pipes the stream into its OWN loopback Remote Login (`sshd`).
    /// Go ignores `host`/`port` for dialing; normal SSH auth (username/password/key) applies.
    case meshHostSSH = "mesh_host_ssh"

    public var id: String { rawValue }

    /// Uses a Mesh peer node (`peerNodeId`) to carry the SSH session.
    public var requiresPeerNode: Bool {
        self == .meshPeer || self == .meshSubnet || self == .meshHostSSH
    }

    /// Wire value for `peerRoute` (`sshcore.ConnectionRequest`); `nil` keeps the default `SUBNET_TCP`.
    public var peerRoute: String? {
        self == .meshHostSSH ? MeshPeerRouteMode.hostSSH.rawValue : nil
    }

    public var title: String {
        switch self {
        case .direct: return "SSH 直连"
        case .jump: return "SSH 跳板隧道"
        case .meshPeer: return "直连（免 SSHD）"
        case .meshSubnet: return "内网穿透（经组网）"
        case .meshHostSSH: return String(localized: "本机 SSH（经组网）")
        }
    }

    public var shortBadge: String {
        switch self {
        case .direct: return "SSH 直连"
        case .jump: return "跳板机"
        case .meshPeer: return "直连"
        case .meshSubnet: return "内网穿透"
        case .meshHostSSH: return String(localized: "本机 SSH")
        }
    }
}

public struct MobileBridgeSSHAuth: Codable, Sendable {
    public var method: String
    public var username: String
    public var password: String?
    public var privateKeyPem: String?
    public var passphrase: String?

    public init(method: String, username: String, password: String? = nil, privateKeyPem: String? = nil, passphrase: String? = nil) {
        self.method = method
        self.username = username
        self.password = (password?.isEmpty == false) ? password : nil
        self.privateKeyPem = (privateKeyPem?.isEmpty == false) ? privateKeyPem : nil
        self.passphrase = (passphrase?.isEmpty == false) ? passphrase : nil
    }
}

public struct MobileBridgeJumpEndpoint: Codable, Sendable {
    public var id: String
    public var host: String
    public var port: Int
    public var auth: MobileBridgeSSHAuth
}

public struct MobileBridgeSSHConfig: Codable, Sendable {
    public var identifier: String
    public var host: String
    public var port: Int
    public var timeoutSeconds: Int
    public var transport: MobileChannelTransport
    public var auth: MobileBridgeSSHAuth
    public var jump: MobileBridgeJumpEndpoint?
    public var peerNodeId: String?
    public var promptSessionId: String?
    /// `"HOST_SSH"` for `.meshHostSSH` (redundant with `transport`, matches `sshcore` `peerRoute`); omitted otherwise.
    public var peerRoute: String?

    public init(
        identifier: String,
        host: String,
        port: Int,
        timeoutSeconds: Int,
        transport: MobileChannelTransport,
        auth: MobileBridgeSSHAuth,
        jump: MobileBridgeJumpEndpoint? = nil,
        peerNodeId: String? = nil,
        promptSessionId: String? = nil
    ) {
        self.identifier = identifier
        self.host = host
        self.port = port
        self.timeoutSeconds = timeoutSeconds
        self.transport = transport
        self.auth = auth
        self.jump = jump
        self.peerNodeId = peerNodeId
        self.promptSessionId = promptSessionId
        self.peerRoute = transport.peerRoute
    }
}

struct MobileCollectorStartPayload: Codable, Sendable {
    var transport: MobileChannelTransport
    var ssh: MobileBridgeSSHConfig
    var peerNodeId: String?
    var isPeerSelfHost: Bool?
    var basicScript: String?
    var slowScript: String?
}

struct MobileCollectorPollPayload: Decodable, Sendable {
    var state: String
    var lines: [String]?
    var prompt: MobilePromptEvent?
    var error: String?
}

struct MobileTerminalOpenPayload: Codable, Sendable {
    var transport: MobileChannelTransport
    var ssh: MobileBridgeSSHConfig
    var peerNodeId: String?
    var isPeerSelfHost: Bool?
    var cols: Int
    var rows: Int
    var term: String
}

struct MobileTerminalMetaPayload: Decodable, Sendable {
    var state: String
    var prompt: MobilePromptEvent?
    var exitCode: Int?
    var error: String?
}

// MARK: - Bridge Client Actor

public final class MobileBridgeClient: Sendable {
    public static let shared = MobileBridgeClient()

    public init() {}

    public func initializeIfNeeded() throws {
        let stateURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("SSHMonMobileMesh", isDirectory: true)
        try FileManager.default.createDirectory(at: stateURL, withIntermediateDirectories: true)
        let res = callCString {
            stateURL.path.withCString { SMMobile_Init($0) }
        }
        try checkOK(res)
    }

    private func callCString(_ body: () -> UnsafeMutablePointer<CChar>?) -> String {
        guard let ptr = body() else { return #"{"ok":false,"error":"bridge returned null"}"# }
        defer { SMMobile_FreeString(ptr) }
        return String(cString: ptr)
    }

    func invokeEncodedMeshCallRaw<Req: Encodable>(_ request: Req) async throws -> Data {
        try initializeIfNeeded()
        let reqData = try JSONEncoder().encode(request)
        let reqString = String(decoding: reqData, as: UTF8.self)
        let rawResp = await Task.detached(priority: .userInitiated) { () -> String in
            guard let ptr = reqString.withCString({ SMMobile_MeshCall($0) }) else {
                return #"{"ok":false,"error":"null bridge response"}"#
            }
            defer { SMMobile_FreeString(ptr) }
            return String(cString: ptr)
        }.value
        return Data(rawResp.utf8)
    }

    private func meshRPC(_ payload: [String: Any]) async throws -> Data {
        try initializeIfNeeded()
        let reqData = try JSONSerialization.data(withJSONObject: payload)
        let reqString = String(decoding: reqData, as: UTF8.self)
        let rawResp = await Task.detached(priority: .userInitiated) { () -> String in
            guard let ptr = reqString.withCString({ SMMobile_MeshCall($0) }) else {
                return #"{"ok":false,"error":"null bridge response"}"#
            }
            defer { SMMobile_FreeString(ptr) }
            return String(cString: ptr)
        }.value
        try checkOK(rawResp)
        return Data(rawResp.utf8)
    }

    func checkOK(_ rawJSON: String) throws {
        struct BaseEnvelope: Decodable {
            var ok: Bool?
            var error: String?
            var totpRequired: Bool?
        }
        let data = Data(rawJSON.utf8)
        if let env = try? JSONDecoder().decode(BaseEnvelope.self, from: data), env.ok == false {
            let trimmed = env.error?.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = (trimmed?.isEmpty == false) ? trimmed : nil
            let lower = (message ?? "").lowercased()
            let matchesTOTPFallback = lower.contains("两步验证") || lower.contains("2fa") || lower.contains("totp")
            if env.totpRequired == true || matchesTOTPFallback {
                throw MobileBridgeError.totpRequired(message ?? "请输入两步验证码")
            }
            throw MobileBridgeError.message(message ?? "操作失败")
        }
    }

    public static func sanitizePassword(_ password: String) -> String {
        String(password.unicodeScalars.filter { $0 != "\r" && $0 != "\n" })
    }

    // MARK: - Mesh Auth, Peers & Host Key Store

    public func login(
        serverURL: String,
        username: String,
        password: String,
        totpCode: String? = nil,
        deviceName: String
    ) async throws -> MobileAuthBundle {
        var payload: [String: Any] = [
            "action": "login",
            "serverUrl": serverURL,
            "username": username.trimmingCharacters(in: .whitespacesAndNewlines),
            "password": Self.sanitizePassword(password),
            "deviceName": deviceName,
        ]
        if let cleanCode = totpCode?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanCode.isEmpty {
            payload["totpCode"] = cleanCode
        }
        let data = try await meshRPC(payload)
        struct Resp: Decodable { var bundle: MobileAuthBundle }
        return try MeshJSON.makeDecoder().decode(Resp.self, from: data).bundle
    }

    public func register(serverURL: String, username: String, password: String, deviceName: String) async throws -> MobileAuthBundle {
        let data = try await meshRPC([
            "action": "register",
            "serverUrl": serverURL,
            "username": username.trimmingCharacters(in: .whitespacesAndNewlines),
            "password": Self.sanitizePassword(password),
            "deviceName": deviceName,
        ])
        struct Resp: Decodable { var bundle: MobileAuthBundle }
        return try MeshJSON.makeDecoder().decode(Resp.self, from: data).bundle
    }

    public func restoreSession(_ bundle: MobileAuthBundle) async throws -> MobileAuthBundle {
        try initializeIfNeeded()
        struct Req: Encodable {
            var action = "restoreSession"
            var bundle: MobileAuthBundle
        }
        let reqData = try MeshJSON.makeEncoder().encode(Req(bundle: bundle))
        let reqString = String(decoding: reqData, as: UTF8.self)
        let rawResp = await Task.detached(priority: .userInitiated) { () -> String in
            guard let ptr = reqString.withCString({ SMMobile_MeshCall($0) }) else {
                return #"{"ok":false,"error":"null bridge response"}"#
            }
            defer { SMMobile_FreeString(ptr) }
            return String(cString: ptr)
        }.value
        try checkOK(rawResp)
        struct Resp: Decodable { var bundle: MobileAuthBundle }
        return try MeshJSON.makeDecoder().decode(Resp.self, from: Data(rawResp.utf8)).bundle
    }

    public func refreshToken() async throws -> MobileAuthBundle {
        let data = try await meshRPC(["action": "refreshToken"])
        struct Resp: Decodable { var bundle: MobileAuthBundle }
        return try MeshJSON.makeDecoder().decode(Resp.self, from: data).bundle
    }

    public func logout() async throws -> MeshDaemonStatus {
        let data = try await meshRPC(["action": "logout"])
        struct Resp: Decodable { var status: MeshDaemonStatus }
        return try MeshJSON.makeDecoder().decode(Resp.self, from: data).status
    }

    public func status() async throws -> MeshDaemonStatus {
        let data = try await meshRPC(["action": "status"])
        struct Resp: Decodable { var status: MeshDaemonStatus }
        return try MeshJSON.makeDecoder().decode(Resp.self, from: data).status
    }

    public func refreshPeers() async throws -> MeshDaemonStatus {
        let data = try await meshRPC(["action": "refreshPeers"])
        struct Resp: Decodable { var status: MeshDaemonStatus }
        return try MeshJSON.makeDecoder().decode(Resp.self, from: data).status
    }

    public func pingPeer(peerID: String) async throws -> MeshPeerRuntimeStatus {
        let data = try await meshRPC(["action": "pingPeer", "peerId": peerID])
        struct Resp: Decodable { var peerStatus: MeshPeerRuntimeStatus }
        return try MeshJSON.makeDecoder().decode(Resp.self, from: data).peerStatus
    }

    public func redeemShare(serverURL: String, code: String) async throws -> MeshShareGrantInfo {
        let data = try await meshRPC(["action": "redeemShare", "serverUrl": serverURL, "code": code])
        struct Resp: Decodable { var grant: MeshShareGrantInfo }
        return try MeshJSON.makeDecoder().decode(Resp.self, from: data).grant
    }

    public func listTrustedHostKeys() async -> [MobileTrustedHostKey] {
        guard let data = try? await meshRPC(["action": "listHostKeys"]) else { return [] }
        struct Resp: Decodable { var hostKeys: [MobileTrustedHostKey]? }
        return (try? JSONDecoder().decode(Resp.self, from: data).hostKeys) ?? []
    }

    public func resetTrustedHostKey(scopeKey: String) async throws {
        _ = try await meshRPC(["action": "resetHostKey", "scopeKey": scopeKey])
    }

    public func respondToPrompt(promptID: String, approved: Bool) {
        _ = promptID.withCString { SMMobile_RespondPrompt($0, approved ? 1 : 0) }
    }

    // MARK: - Live SM2 Collector Stream (Docker Containers & Top Processes)

    public enum CollectorStreamEvent: Sendable {
        case connecting
        case prompt(MobilePromptEvent)
        case sshPrompt(MobileSSHPromptItem)
        case snapshot(LinuxMetricsSnapshot)
        case error(String)
        case stopped
    }

    public func streamLiveMetrics(
        transport: MobileChannelTransport,
        sshConfig: MobileBridgeSSHConfig,
        peerNodeID: String?,
        includeSlow: Bool = true
    ) -> AsyncStream<CollectorStreamEvent> {
        AsyncStream { continuation in
            let worker = Task.detached(priority: .utility) {
                do {
                    try self.initializeIfNeeded()
                } catch {
                    continuation.yield(.error(error.localizedDescription))
                    continuation.finish()
                    return
                }

                // Peer self-monitoring (both `mesh_peer` and `mesh_host_ssh`) MUST collect via
                // Mesh `PEER_METRICS` (`isPeerSelfHost: true`) rather than running Linux `/proc/stat`
                // scripts over SSH to macOS. Interactive terminal & SFTP keep using `mesh_host_ssh`.
                let effectivePeerID = [peerNodeID, sshConfig.peerNodeId]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first(where: { !$0.isEmpty })
                let usesPeerMetrics = MobilePeerRoutePolicy.shouldUsePeerMetricsCollector(
                    transportRawValue: transport.rawValue,
                    peerNodeID: effectivePeerID
                )
                let effectiveTransport: MobileChannelTransport = usesPeerMetrics ? .meshPeer : transport

                let promptSID = usesPeerMetrics ? nil : "ios-col-\(UUID().uuidString.lowercased())"
                var resolvedSSH = sshConfig
                resolvedSSH.promptSessionId = promptSID
                if usesPeerMetrics {
                    resolvedSSH.transport = .meshPeer
                    resolvedSSH.peerRoute = nil
                    resolvedSSH.peerNodeId = effectivePeerID
                }

                let payload = MobileCollectorStartPayload(
                    transport: effectiveTransport,
                    ssh: resolvedSSH,
                    peerNodeId: effectivePeerID ?? peerNodeID,
                    isPeerSelfHost: usesPeerMetrics ? true : nil,
                    basicScript: usesPeerMetrics ? nil : RemoteCollectorScript.basic,
                    slowScript: (usesPeerMetrics || !includeSlow) ? nil : RemoteCollectorScript.slow
                )
                guard let reqData = try? JSONEncoder().encode(payload) else {
                    continuation.yield(.error("编码采集参数失败"))
                    continuation.finish()
                    return
                }
                let reqStr = String(decoding: reqData, as: UTF8.self)
                let handle = reqStr.withCString { SMMobile_StartCollector($0) }
                continuation.yield(.connecting)

                var promptPoller: Task<Void, Never>?
                if let promptSID {
                    promptPoller = Task.detached(priority: .utility) {
                        while !Task.isCancelled {
                            guard let items = try? await self.pollSSHPrompts(sessionID: promptSID, timeoutMs: 1200) else {
                                try? await Task.sleep(for: .milliseconds(250))
                                continue
                            }
                            for item in items where !Task.isCancelled {
                                continuation.yield(.sshPrompt(item))
                            }
                        }
                    }
                }

                var decoder = LinuxFrameDecoder()
                var processor = LinuxMetricsProcessor()

                defer {
                    promptPoller?.cancel()
                    SMMobile_StopCollector(handle)
                }

                while !Task.isCancelled {
                    guard let ptr = SMMobile_PollCollector(handle, 400) else { break }
                    let rawJSON = String(cString: ptr)
                    SMMobile_FreeString(ptr)

                    guard let poll = try? JSONDecoder().decode(MobileCollectorPollPayload.self, from: Data(rawJSON.utf8)) else {
                        continue
                    }
                    if let prompt = poll.prompt {
                        continuation.yield(.prompt(prompt))
                    }
                    if let lines = poll.lines, !lines.isEmpty {
                        promptPoller?.cancel()
                        promptPoller = nil
                        let chunk = lines.joined(separator: "\n") + "\n"
                        if let frames = try? decoder.append(Data(chunk.utf8)) {
                            var latest: LinuxMetricsSnapshot?
                            let now = Date()
                            for frame in frames {
                                if let snap = processor.process(frame, receivedAt: now, slowHibernated: false) {
                                    latest = snap
                                }
                            }
                            if let latest {
                                continuation.yield(.snapshot(latest))
                            }
                        }
                    }
                    if poll.state == "error" {
                        continuation.yield(.error(poll.error ?? "采集连接中断"))
                        break
                    }
                    if poll.state == "stopped" {
                        continuation.yield(.stopped)
                        break
                    }
                }
                continuation.finish()
            }

            continuation.onTermination = { _ in
                worker.cancel()
            }
        }
    }
}

public enum MobileBridgeError: Error, LocalizedError, Equatable, Sendable {
    case message(String)
    case totpRequired(String)

    public var errorDescription: String? {
        switch self {
        case .message(let msg), .totpRequired(let msg):
            return msg
        }
    }
}
