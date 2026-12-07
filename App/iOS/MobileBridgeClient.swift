import Darwin
import Foundation
import SSHMonCore
import SSHMonMobileCore
import SSHMonShared
import UIKit

// MARK: - Bridge Client Actor

public final class MobileBridgeClient: Sendable {
    public static let shared = MobileBridgeClient()
    public static let deviceMachineIDFilename = "device_machine_id"

    private let initLock = NSLock()

    public init() {}

    public static func defaultStateDirectoryURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent(BrandConstants.iosMobileMeshDirName, isDirectory: true)
    }

    /// Persists the Keychain-backed stable device ID into `<stateDir>/device_machine_id` (mode `0600`)
    /// before initializing the Go Mesh engine so clean reinstalls reuse the same hashed `machineId` and `nodeId`.
    @discardableResult
    public func prepareDeviceMachineID(
        vendorIdentifier: String? = nil,
        stateDirectory: URL? = nil,
        keychain: MobileKeychainStore = .shared
    ) throws -> String {
        let stateURL = stateDirectory ?? Self.defaultStateDirectoryURL()
        let fm = FileManager.default
        try fm.createDirectory(
            at: stateURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stateURL.path)

        let machineID = keychain.readOrCreateDeviceMachineID(seedProvider: { vendorIdentifier })
        let idFileURL = stateURL.appendingPathComponent(Self.deviceMachineIDFilename, isDirectory: false)
        var st = stat()
        if Darwin.lstat(idFileURL.path, &st) == 0, (st.st_mode & S_IFMT) != S_IFREG {
            _ = Darwin.unlink(idFileURL.path)
        }
        let expected = Data((machineID + "\n").utf8)
        let current = try? Data(contentsOf: idFileURL)
        if current != expected {
            try expected.write(
                to: idFileURL,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
        }
        _ = Darwin.chmod(idFileURL.path, mode_t(0o600))
        return machineID
    }

    public func initializeIfNeeded() throws {
        initLock.lock()
        defer { initLock.unlock() }
        let stateURL = Self.defaultStateDirectoryURL()
        let vendorID: String? = Thread.isMainThread
            ? MainActor.assumeIsolated { UIDevice.current.identifierForVendor?.uuidString }
            : nil
        _ = try prepareDeviceMachineID(vendorIdentifier: vendorID, stateDirectory: stateURL)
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

    private struct MeshControlRequest<Body: Encodable>: Encodable {
        var action = "meshControl"
        var method: String
        var path: String
        var body: Body
        var timeoutSeconds: Int
    }

    private struct MeshControlEnvelope<Payload: Decodable>: Decodable {
        var ok: Bool?
        var statusCode: Int?
        var body: Payload?
        var error: String?
    }

    public func meshControl<Body: Encodable, Response: Decodable & Sendable>(
        method: String,
        path: String,
        body: Body,
        timeoutSeconds: Int = 15
    ) async throws -> Response {
        let req = MeshControlRequest(method: method, path: path, body: body, timeoutSeconds: timeoutSeconds)
        let data = try await invokeEncodedMeshCallRaw(req)
        let rawString = String(decoding: data, as: UTF8.self)
        try checkOK(rawString)
        let envelope = try MeshJSON.makeDecoder().decode(MeshControlEnvelope<Response>.self, from: data)
        guard let payload = envelope.body else {
            throw MobileBridgeError.message(envelope.error?.isEmpty == false ? envelope.error! : "组网控制响应缺少正文数据")
        }
        return payload
    }

    public func approvePeerNode(nodeID: String, approved: Bool = true) async throws -> MeshDaemonStatus {
        try await meshControl(
            method: "POST",
            path: "/v1/nodes/approve",
            body: MeshApproveNodeRequest(nodeId: nodeID, approved: approved)
        )
    }

    public func deletePeerNode(nodeID: String) async throws -> MeshDaemonStatus {
        try await meshControl(
            method: "POST",
            path: "/v1/nodes/delete",
            body: MeshDeleteNodeRequest(nodeId: nodeID)
        )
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
                var meshDemandToken: UUID?
                if effectiveTransport.requiresPeerNode {
                    meshDemandToken = await MainActor.run {
                        MobileLifecycleCoordinator.shared.acquireMeshDemand()
                    }
                }
                defer {
                    if let token = meshDemandToken {
                        Task { @MainActor in
                            MobileLifecycleCoordinator.shared.releaseMeshDemand(token)
                        }
                    }
                }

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
