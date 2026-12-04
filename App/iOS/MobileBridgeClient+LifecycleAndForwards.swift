import Foundation
import SSHMonCore
import SSHMonMobileCore

// MARK: - On-Demand Hibernation, Roaming, PTY Detach, SFTP FD & Port-Forward Bridge Extensions

extension MobileBridgeClient {
    private struct StatusEnvelope: Decodable {
        var ok: Bool?
        var hibernated: Bool?
        var status: MeshDaemonStatus?
        var error: String?
    }

    /// Hibernates `MeshMobileEngine` sockets/keepalives for 0% idle battery drain when 0 Mesh sessions are active.
    public func hibernateMesh() async throws -> MeshDaemonStatus {
        struct Req: Encodable { var action = "hibernate" }
        let data = try await invokeEncodedMeshCallRaw(Req())
        let raw = String(decoding: data, as: UTF8.self)
        try checkOK(raw)
        return (try? MeshJSON.makeDecoder().decode(StatusEnvelope.self, from: data).status) ?? MeshDaemonStatus()
    }

    /// Wakes `MeshMobileEngine` on demand before opening Mesh terminals, SFTP, forwards, or node management.
    public func wakeMeshOnDemand() async throws -> MeshDaemonStatus {
        struct Req: Encodable { var action = "wake" }
        let data = try await invokeEncodedMeshCallRaw(Req())
        let raw = String(decoding: data, as: UTF8.self)
        try checkOK(raw)
        return (try? MeshJSON.makeDecoder().decode(StatusEnvelope.self, from: data).status) ?? MeshDaemonStatus()
    }

    /// Notifies `MeshMobileEngine` (`NWPathMonitor`) to immediately rebind `MagicSock` and migrate streams.
    public func notifyNetworkChanged() async throws -> MeshDaemonStatus {
        struct Req: Encodable { var action = "networkChanged" }
        let data = try await invokeEncodedMeshCallRaw(Req())
        if let env = try? MeshJSON.makeDecoder().decode(StatusEnvelope.self, from: data),
           env.ok == true,
           let st = env.status {
            return st
        }
        // Fallback to `/v1/network-changed` meshControl endpoint
        struct EmptyBody: Encodable {}
        return try await meshControl(method: "POST", path: "/v1/network-changed", body: EmptyBody(), timeoutSeconds: 8)
    }

    /// Detaches a live or half-open `PEER_PTY` terminal handle WITHOUT sending `PTYFrameClose`,
    /// preserving the remote 12-hour `managedPTYSession` for instant byte-offset reattachment.
    public func detachTerminal(handle: Int64) async -> (ptySessionID: String?, receivedBytes: UInt64?) {
        guard handle > 0 else { return (nil, nil) }
        struct Req: Encodable {
            var action = "detachTerminal"
            var handle: Int64
        }
        struct Resp: Decodable {
            var ok: Bool?
            var ptySessionId: String?
            var receivedBytes: UInt64?
        }
        guard let data = try? await invokeEncodedMeshCallRaw(Req(handle: handle)),
              let resp = try? JSONDecoder().decode(Resp.self, from: data) else {
            return (nil, nil)
        }
        return (resp.ptySessionId, resp.receivedBytes)
    }

    /// Probes an active pooled SSH connection via `measureSSHRTT` to detect silent half-open TCP drops.
    public func probeSSHLiveness(serverID: String, timeoutMs: Int = 3200) async -> Bool {
        struct Req: Encodable {
            var action = "measureSSHRTT"
            var serverId: String
            var timeoutMs: Int
        }
        struct Resp: Decodable {
            var ok: Bool?
            var rttMs: Int64?
        }
        guard let data = try? await invokeEncodedMeshCallRaw(Req(serverId: serverID, timeoutMs: timeoutMs)),
              let resp = try? JSONDecoder().decode(Resp.self, from: data) else {
            return false
        }
        return resp.ok == true
    }

    // MARK: - SFTP Socketpair FD Bridge (`SMMobile_OpenSFTPFD`)

    public func openSFTPSocketFD(
        transport: MobileChannelTransport,
        sshConfig: MobileBridgeSSHConfig,
        peerNodeID: String?,
        promptSessionID: String? = nil,
        timeoutSeconds: Int = 20
    ) async throws -> Int32 {
        try initializeIfNeeded()
        struct OpenSFTPRequest: Encodable {
            var transport: MobileChannelTransport
            var ssh: MobileBridgeSSHConfig
            var peerNodeId: String?
            var isPeerSelfHost: Bool?
            var promptSessionId: String?
            var timeoutSeconds: Int
        }
        var resolvedSSH = sshConfig
        resolvedSSH.promptSessionId = promptSessionID
        let req = OpenSFTPRequest(
            transport: transport,
            ssh: resolvedSSH,
            peerNodeId: peerNodeID,
            isPeerSelfHost: transport == .meshPeer ? true : nil,
            promptSessionId: promptSessionID,
            timeoutSeconds: timeoutSeconds
        )
        let reqData = try JSONEncoder().encode(req)
        let reqStr = String(decoding: reqData, as: UTF8.self)

        return try await Task.detached(priority: .userInitiated) { () -> Int32 in
            var errPtr: UnsafeMutablePointer<CChar>?
            let fd = reqStr.withCString { SMMobile_OpenSFTPFD($0, &errPtr) }
            var errJSON = ""
            if let errPtr {
                errJSON = String(cString: errPtr)
                SMMobile_FreeString(errPtr)
            }
            if fd < 0 {
                if !errJSON.isEmpty {
                    try self.checkOK(errJSON)
                }
                throw MobileBridgeError.message("无法建立 SFTP 加密文件通道")
            }
            return fd
        }.value
    }

    // MARK: - SSH Port Forwards (`-L`, `-R`, `-D`) & Zero-SSHD Mesh Local Forwards

    public static func makeNativeConnectionPayload(from ssh: MobileBridgeSSHConfig) -> MobileNativeSSHConnectionPayload {
        let jumpPayload: MobileNativeSSHJumpPayload? = ssh.jump.map { j in
            MobileNativeSSHJumpPayload(
                host: j.host,
                port: j.port,
                username: j.auth.username,
                authMethod: j.auth.method,
                password: j.auth.password,
                privateKeyPEM: j.auth.privateKeyPem,
                passphrase: j.auth.passphrase
            )
        }
        return MobileNativeSSHConnectionPayload(
            serverId: ssh.identifier,
            host: ssh.host,
            port: ssh.port,
            username: ssh.auth.username,
            authMethod: ssh.auth.method,
            password: ssh.auth.password,
            privateKeyPEM: ssh.auth.privateKeyPem,
            passphrase: ssh.auth.passphrase,
            timeoutSeconds: ssh.timeoutSeconds,
            bypassTUN: false,
            peerNodeId: ssh.peerNodeId,
            peerRoute: ssh.peerRoute,
            jump: jumpPayload
        )
    }

    public func syncSSHPortForwards(
        serverID: String,
        sshConfig: MobileBridgeSSHConfig,
        rules: [SSHPortForwardRule],
        promptSessionID: String? = nil
    ) async throws -> [SSHPortForwardStatus] {
        struct Req: Encodable {
            var action = "syncPortForwards"
            var serverId: String
            var connection: MobileNativeSSHConnectionPayload
            var rules: [SSHPortForwardRule]
            var promptSessionId: String?
        }
        struct Resp: Decodable {
            var ok: Bool?
            var statuses: [SSHPortForwardStatus]?
            var error: String?
        }
        let conn = Self.makeNativeConnectionPayload(from: sshConfig)
        let data = try await invokeEncodedMeshCallRaw(Req(
            serverId: serverID,
            connection: conn,
            rules: rules,
            promptSessionId: promptSessionID
        ))
        let resp = try JSONDecoder().decode(Resp.self, from: data)
        if resp.ok == false, let err = resp.error, !err.isEmpty {
            throw MobileBridgeError.message(err)
        }
        return resp.statuses ?? []
    }

    public func listSSHPortForwards(serverID: String) async -> [SSHPortForwardStatus] {
        struct Req: Encodable {
            var action = "listPortForwards"
            var serverId: String
        }
        struct Resp: Decodable {
            var statuses: [SSHPortForwardStatus]?
        }
        guard let data = try? await invokeEncodedMeshCallRaw(Req(serverId: serverID)),
              let resp = try? JSONDecoder().decode(Resp.self, from: data) else {
            return []
        }
        return resp.statuses ?? []
    }

    public func startMeshLocalForward(
        peerID: String,
        remotePort: Int,
        localPort: Int = 0
    ) async throws -> MobileMeshLocalForwardItem {
        struct Req: Encodable {
            var action = "startMeshForward"
            var peerId: String
            var remotePort: Int
            var localPort: Int
        }
        struct Resp: Decodable {
            var ok: Bool?
            var forward: MobileMeshLocalForwardItem?
            var forwards: [MobileMeshLocalForwardItem]?
            var error: String?
        }
        let data = try await invokeEncodedMeshCallRaw(Req(peerId: peerID, remotePort: remotePort, localPort: localPort))
        let raw = String(decoding: data, as: UTF8.self)
        try checkOK(raw)
        let resp = try JSONDecoder().decode(Resp.self, from: data)
        if let fwd = resp.forward ?? resp.forwards?.last {
            return fwd
        }
        throw MobileBridgeError.message(resp.error ?? "未返回转发端口状态")
    }

    public func stopMeshLocalForward(forwardID: String) async throws -> [MobileMeshLocalForwardItem] {
        struct Req: Encodable {
            var action = "stopMeshForward"
            var forwardId: String
        }
        struct Resp: Decodable {
            var forwards: [MobileMeshLocalForwardItem]?
        }
        let data = try await invokeEncodedMeshCallRaw(Req(forwardId: forwardID))
        try checkOK(String(decoding: data, as: UTF8.self))
        return (try? JSONDecoder().decode(Resp.self, from: data).forwards) ?? []
    }

    public func listMeshLocalForwards(peerID: String? = nil) async -> [MobileMeshLocalForwardItem] {
        struct Req: Encodable {
            var action = "listMeshForwards"
            var peerId: String?
        }
        struct Resp: Decodable {
            var forwards: [MobileMeshLocalForwardItem]?
        }
        guard let data = try? await invokeEncodedMeshCallRaw(Req(peerId: peerID)),
              let resp = try? JSONDecoder().decode(Resp.self, from: data) else {
            return []
        }
        return resp.forwards ?? []
    }
}
