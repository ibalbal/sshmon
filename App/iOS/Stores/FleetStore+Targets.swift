import SSHMonCore
import Foundation
import SSHMonPersistence
import SSHMonShared

extension FleetStore {
    /// Why a connection target is being resolved: interactive shells vs. live metrics collection.
    public typealias ConnectionPurpose = MobilePeerConnectionPurpose

    public func resolveConnectionTarget(
        for hostID: UUID,
        daemonStatus: MeshDaemonStatus,
        purpose: ConnectionPurpose = .terminal
    ) -> (
        title: String,
        subtitle: String,
        transport: MobileChannelTransport,
        sshConfig: MobileBridgeSSHConfig,
        peerNodeID: String?
    )? {
        if let srv = localServers.first(where: { $0.id == hostID }) {
            if srv.usesPeerHostSSH, let peerID = srv.peerNodeID, !peerID.isEmpty {
                let livePeer = daemonStatus.peers.first(where: { $0.node.id == peerID })?.node
                let decision = MobilePeerRoutePolicy.resolveSavedHostSSHPeer(
                    purpose: purpose,
                    liveAllowHostPTY: livePeer?.allowHostPTY,
                    liveAllowHostMetrics: livePeer?.allowHostMetrics
                )
                guard decision != .unavailable else { return nil }
            }
            return buildTarget(from: srv, daemonStatus: daemonStatus, purpose: purpose)
        }
        if let peer = daemonStatus.peers.first(where: { DeterministicNodeUUID.uuid(forNodeID: $0.node.id) == hostID }) {
            let node = peer.node
            let nodeTitle = node.name.isEmpty ? (node.hostname.isEmpty ? node.id : node.hostname) : node.name
            let decision = MobilePeerRoutePolicy.resolveLivePeer(
                purpose: purpose,
                allowHostPTY: node.allowHostPTY,
                allowHostMetrics: node.allowHostMetrics,
                canUseHostSSH: node.canUseHostSSH
            )
            switch decision {
            case .unavailable:
                return nil
            case .meshHostSSH:
                return hostSSHTarget(forPeer: node, title: nodeTitle, daemonStatus: daemonStatus)
            case .meshPeer:
                let dummySSH = MobileBridgeSSHConfig(
                    identifier: node.id,
                    host: node.hostname.isEmpty ? node.id : node.hostname,
                    port: 22,
                    timeoutSeconds: 20,
                    transport: .meshPeer,
                    auth: MobileBridgeSSHAuth(method: "automatic", username: "peer"),
                    jump: nil,
                    peerNodeId: node.id
                )
                return (nodeTitle, "组网节点 · \(peer.linkType.rawValue.uppercased())", .meshPeer, dummySSH, node.id)
            }
        }
        return nil
    }

    /// Saved `HOST_SSH` server entry (with Keychain credentials) for a peer node, if any.
    public func savedHostSSHServer(forPeerNodeID nodeID: String) -> ServerDefinition? {
        localServers.first { $0.usesPeerHostSSH && $0.peerNodeID == nodeID }
    }

    /// `HOST_SSH` target for a live peer. Prefers a saved server (credentials); otherwise uses the peer's
    /// sanitized advisory login name with interactive auth. Returns `nil` when no username is known so the
    /// caller routes the user to the server editor.
    private func hostSSHTarget(forPeer node: MeshNodeInfo, title: String, daemonStatus: MeshDaemonStatus) -> (
        title: String,
        subtitle: String,
        transport: MobileChannelTransport,
        sshConfig: MobileBridgeSSHConfig,
        peerNodeID: String?
    )? {
        if let saved = savedHostSSHServer(forPeerNodeID: node.id) {
            return buildTarget(from: saved, daemonStatus: daemonStatus, purpose: .terminal)
        }
        guard let user = node.sanitizedHostSSHUser else { return nil }
        let cfg = MobileBridgeSSHConfig(
            identifier: node.id,
            host: ServerDefinition.hostSSHPlaceholderHost,
            port: node.effectiveHostSSHPort,
            timeoutSeconds: 20,
            transport: .meshHostSSH,
            auth: MobileBridgeSSHAuth(method: "automatic", username: user),
            jump: nil,
            peerNodeId: node.id
        )
        return (title, Self.hostSSHSubtitle(user: user, peerLabel: title), .meshHostSSH, cfg, node.id)
    }

    static func hostSSHSubtitle(user: String, peerLabel: String) -> String {
        String(localized: "\(user)@\(peerLabel)（本机 SSH 隧道）")
    }

    func requiredJumpChannel(for id: UUID?) throws(MobileBridgeError) -> SSHJumpChannel {
        guard let id else {
            throw .message(String(localized: "请选择一个已配置的跳板通道。"))
        }
        guard let jump = jumpChannels.first(where: { $0.id == id }) else {
            throw .message(String(localized: "所选跳板通道已不存在，请重新选择。"))
        }
        guard jump.parentJumpChannelID == nil else {
            throw .message(String(localized: "iOS 当前只支持单级跳板，请选择没有上级跳板的通道。"))
        }
        return jump
    }

    func configuredJumpChannel(for server: ServerDefinition) throws(MobileBridgeError) -> SSHJumpChannel? {
        guard let jumpID = server.jumpChannelID else { return nil }
        guard server.peerNodeID == nil, !server.isPeerSelfHost else {
            throw .message(String(localized: "iOS 无法同时使用 SSH 跳板和组网通道，请重新选择连接通道。"))
        }
        return try requiredJumpChannel(for: jumpID)
    }

    func connectionConfigurationError(for hostID: UUID) -> String? {
        guard let server = localServers.first(where: { $0.id == hostID }) else { return nil }
        do {
            _ = try configuredJumpChannel(for: server)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func jumpEndpoint(for jump: SSHJumpChannel) -> MobileBridgeJumpEndpoint {
        let secrets = MobileKeychainStore.shared.readJumpSecrets(jumpID: jump.id)
        return MobileBridgeJumpEndpoint(
            id: jump.id.uuidString, host: jump.host, port: jump.port,
            auth: MobileBridgeSSHAuth(
                method: jump.authentication.rawValue, username: jump.username,
                password: secrets.password, privateKeyPem: secrets.privateKeyPEM, passphrase: secrets.passphrase
            )
        )
    }

    public func buildTarget(
        from srv: ServerDefinition,
        daemonStatus: MeshDaemonStatus? = nil,
        purpose: ConnectionPurpose = .terminal
    ) -> (
        title: String,
        subtitle: String,
        transport: MobileChannelTransport,
        sshConfig: MobileBridgeSSHConfig,
        peerNodeID: String?
    )? {
        let jump: SSHJumpChannel?
        do {
            jump = try configuredJumpChannel(for: srv)
        } catch {
            return nil
        }

        let secrets = MobileKeychainStore.shared.readServerSecrets(serverID: srv.id)
        let authMethod: String
        switch srv.authentication {
        case .password: authMethod = "password"
        case .privateKey: authMethod = "privateKey"
        case .agent: authMethod = "automatic"
        }
        let auth = MobileBridgeSSHAuth(
            method: authMethod,
            username: srv.username,
            password: secrets.password,
            privateKeyPem: secrets.privateKeyPEM,
            passphrase: secrets.passphrase
        )

        if srv.isPeerSelfHost, let peerID = srv.peerNodeID {
            let cfg = MobileBridgeSSHConfig(
                identifier: srv.id.uuidString, host: srv.host.isEmpty ? peerID : srv.host,
                port: srv.port, timeoutSeconds: srv.connectionTimeoutSeconds,
                transport: .meshPeer, auth: auth, jump: nil, peerNodeId: peerID
            )
            return (srv.displayName, "直连（免 SSHD）· \(peerID.prefix(8))", .meshPeer, cfg, peerID)
        }

        if srv.usesPeerHostSSH, let peerID = srv.peerNodeID, !peerID.isEmpty {
            let livePeerStatus = daemonStatus?.peers.first(where: { $0.node.id == peerID })
            let livePeer = livePeerStatus?.node
            let peerLabel = livePeer?.displayName
                ?? (srv.name.trimmingCharacters(in: .whitespaces).isEmpty ? String(peerID.prefix(8)) : srv.displayName)
            let title = srv.name.trimmingCharacters(in: .whitespaces).isEmpty ? peerLabel : srv.displayName

            // Monitoring a peer always uses Mesh PEER_METRICS (`mesh_peer`) instead of running
            // Linux `/proc/stat` scripts over `HOST_SSH`. If the peer advertises `allowHostPTY`
            // (macOS Direct Developer ID edition), upgrade both metrics and terminal to zero-SSHD `mesh_peer`.
            let decision = MobilePeerRoutePolicy.resolveSavedHostSSHPeer(
                purpose: purpose,
                liveAllowHostPTY: livePeer?.allowHostPTY,
                liveAllowHostMetrics: livePeer?.allowHostMetrics
            )
            if decision == .meshPeer || purpose == .metrics {
                let peerHost = (livePeer?.hostname.isEmpty == false) ? (livePeer?.hostname ?? peerID) : peerID
                let cfg = MobileBridgeSSHConfig(
                    identifier: srv.id.uuidString,
                    host: peerHost,
                    port: 22,
                    timeoutSeconds: srv.connectionTimeoutSeconds,
                    transport: .meshPeer,
                    auth: MobileBridgeSSHAuth(method: "automatic", username: "peer"),
                    jump: nil,
                    peerNodeId: peerID
                )
                let subtitle = livePeerStatus.map { "组网节点 · \($0.linkType.rawValue.uppercased())" }
                    ?? "直连（免 SSHD）· \(peerID.prefix(8))"
                return (title, subtitle, .meshPeer, cfg, peerID)
            }

            // Go ignores host/port for HOST_SSH dialing (the peer always uses its own loopback sshd).
            let effectivePort = livePeer?.effectiveHostSSHPort ?? MeshHostSSHPort.effective(srv.port)
            let cfg = MobileBridgeSSHConfig(
                identifier: srv.id.uuidString, host: ServerDefinition.hostSSHPlaceholderHost,
                port: effectivePort, timeoutSeconds: srv.connectionTimeoutSeconds,
                transport: .meshHostSSH, auth: auth, jump: nil, peerNodeId: peerID
            )
            return (title, Self.hostSSHSubtitle(user: srv.username, peerLabel: peerLabel), .meshHostSSH, cfg, peerID)
        }

        if let jump {
            let cfg = MobileBridgeSSHConfig(
                identifier: srv.id.uuidString, host: srv.host, port: srv.port,
                timeoutSeconds: srv.connectionTimeoutSeconds,
                transport: .jump, auth: auth, jump: jumpEndpoint(for: jump), peerNodeId: nil
            )
            return (srv.displayName, "\(srv.username)@\(srv.host) (经 \(jump.displayName))", .jump, cfg, nil)
        }

        if let peerID = srv.peerNodeID, !peerID.isEmpty {
            let cfg = MobileBridgeSSHConfig(
                identifier: srv.id.uuidString, host: srv.host, port: srv.port,
                timeoutSeconds: srv.connectionTimeoutSeconds,
                transport: .meshSubnet, auth: auth, jump: nil, peerNodeId: peerID
            )
            return (srv.displayName, "\(srv.username)@\(srv.host) (穿透 \(peerID.prefix(8)))", .meshSubnet, cfg, peerID)
        }

        let cfg = MobileBridgeSSHConfig(
            identifier: srv.id.uuidString, host: srv.host, port: srv.port,
            timeoutSeconds: srv.connectionTimeoutSeconds,
            transport: .direct, auth: auth, jump: nil, peerNodeId: nil
        )
        return (srv.displayName, "\(srv.username)@\(srv.host):\(srv.port)", .direct, cfg, nil)
    }

    public static func demoFleetSnapshots() -> [HostSnapshot] {
        let now = Date()
        func curve(_ values: [Double], stepSeconds: TimeInterval = 15.0) -> [SnapshotPoint] {
            values.enumerated().map { idx, val in
                let t = now.addingTimeInterval(Double(idx - (values.count - 1)) * stepSeconds)
                return SnapshotPoint(sampledAt: t, value: min(100, max(0, val)))
            }
        }
        return [
            HostSnapshot(
                hostID: demoIDs[0], name: "prod-01", status: .connected, sampledAt: now,
                cpuPercent: 94, memoryPercent: 42, temperatureCelsius: 52,
                receiveBytesPerSecond: 2_400_000, sendBytesPerSecond: 186_000, diskPercent: 63,
                cpuHistory: curve([40, 46, 52, 57, 61, 66, 70, 76, 82, 87, 91, 88, 92, 94]),
                memoryHistory: curve([41, 41, 42, 43, 42, 41, 42, 42, 43, 42, 42, 42, 42, 42])
            ),
            HostSnapshot(
                hostID: demoIDs[1], name: "mysql-01", status: .connected, sampledAt: now,
                cpuPercent: 12, memoryPercent: 78, temperatureCelsius: 46,
                receiveBytesPerSecond: 4_120_000, sendBytesPerSecond: 2_890_000, diskPercent: 40,
                cpuHistory: curve([10, 14, 12, 18, 11, 13, 12, 12]),
                memoryHistory: curve([76, 77, 78, 77, 78, 78, 78, 78])
            ),
            HostSnapshot(
                hostID: demoIDs[2], name: "worker-01", status: .connected, sampledAt: now,
                cpuPercent: 37, memoryPercent: 51, temperatureCelsius: 55,
                receiveBytesPerSecond: 920_000, sendBytesPerSecond: 410_000, diskPercent: 22,
                cpuHistory: curve([30, 42, 35, 50, 33, 39, 36, 37]),
                memoryHistory: curve([49, 50, 51, 52, 51, 51, 51, 51])
            ),
            HostSnapshot(
                hostID: demoIDs[3], name: "edge-gw", status: .connected, sampledAt: now,
                cpuPercent: 8, memoryPercent: 26, temperatureCelsius: 41,
                receiveBytesPerSecond: 620_000, sendBytesPerSecond: 310_000, diskPercent: 18,
                cpuHistory: curve([6, 9, 7, 8, 10, 7, 8, 8]),
                memoryHistory: curve([25, 26, 26, 26, 26, 26, 26, 26])
            ),
            HostSnapshot(
                hostID: demoIDs[4], name: "build-mac", status: .connected, sampledAt: now,
                cpuPercent: 55, memoryPercent: 64, temperatureCelsius: 59,
                receiveBytesPerSecond: 1_850_000, sendBytesPerSecond: 640_000, diskPercent: 71,
                cpuHistory: curve([20, 48, 70, 62, 58, 44, 60, 55]),
                memoryHistory: curve([60, 62, 63, 64, 64, 63, 64, 64])
            ),
            HostSnapshot(
                hostID: demoIDs[5], name: "staging", status: .disconnected,
                sampledAt: now.addingTimeInterval(-300),
                cpuPercent: 15, memoryPercent: 38, temperatureCelsius: 44,
                receiveBytesPerSecond: 0, sendBytesPerSecond: 0, diskPercent: 29,
                cpuHistory: [], memoryHistory: []
            ),
        ]
    }

    public static func demoHistorySamples(hostID: UUID, hours: Double) -> [BasicHistorySample] {
        let now = Date()
        let count = 48
        let step = (hours * 3600) / Double(count)
        let seed = Double(hostID.uuidString.utf8.last ?? 1)
        return (0..<count).map { i in
            let ts = now.addingTimeInterval(-Double(count - 1 - i) * step)
            let cpu = min(98, max(8, 42 + sin(Double(i) * 0.35 + seed) * 24))
            let mem = min(95, max(20, 62 + cos(Double(i) * 0.20 + seed) * 10))
            return BasicHistorySample(
                hostID: hostID, sampledAt: ts, cpuPercent: cpu, memoryPercent: mem,
                receiveBytesPerSecond: 2_400_000, sendBytesPerSecond: 950_000,
                temperatureCelsius: 54, volumePercent: 58
            )
        }
    }
}
