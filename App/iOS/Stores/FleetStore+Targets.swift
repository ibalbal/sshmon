import Foundation
import SSHMonCore
import SSHMonPersistence
import SSHMonShared

extension FleetStore {
    public typealias ConnectionPurpose = MobilePeerConnectionPurpose
    public typealias ConnectionTarget = (
        title: String, subtitle: String, transport: MobileChannelTransport, connectionTarget: AirTTYTarget
    )

    public func resolveConnectionTarget(
        for hostID: UUID,
        daemonStatus: MeshDaemonStatus,
        purpose: ConnectionPurpose = .terminal
    ) -> ConnectionTarget? {
        if let server = localServers.first(where: { $0.id == hostID }) {
            return buildTarget(from: server, daemonStatus: daemonStatus, purpose: purpose)
        }
        guard let peer = daemonStatus.peers.first(where: { DeterministicNodeUUID.uuid(forNodeID: $0.node.id) == hostID }) else {
            return nil
        }
        let node = peer.node
        let title = node.displayName
        switch MobilePeerRoutePolicy.resolveLivePeer(
            purpose: purpose,
            allowHostPTY: node.allowHostPTY,
            allowHostMetrics: node.allowHostMetrics,
            canUseHostSSH: node.canUseHostSSH
        ) {
        case .unavailable:
            return nil
        case .meshPeer:
            let target = AirTTYTarget(serverID: hostID.uuidString, peerNodeID: node.id, peerService: .peer)
            return (title, "组网节点 · \(meshPeerLinkLabel(peer.route?.kind))", .meshPeer, target)
        case .meshHostSSH:
            if let saved = savedHostSSHServer(forPeerNodeID: node.id) {
                return buildTarget(from: saved, daemonStatus: daemonStatus, purpose: purpose)
            }
            guard let user = node.sanitizedHostSSHUser else { return nil }
            let target = AirTTYTarget(
                serverID: hostID.uuidString, host: ServerDefinition.hostSSHPlaceholderHost,
                port: node.effectiveHostSSHPort, username: user, authMethod: "agent", timeoutSeconds: 20,
                peerNodeID: node.id, peerService: .hostSSH
            )
            return (title, Self.hostSSHSubtitle(user: user, peerLabel: title), .meshHostSSH, target)
        }
    }

    public func savedHostSSHServer(forPeerNodeID nodeID: String) -> ServerDefinition? {
        localServers.first { $0.usesPeerHostSSH && $0.peerNodeID == nodeID }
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
            _ = try connectionTarget(for: server, credentials: .init(), includeJumpCredentials: false)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func connectionTarget(
        for server: ServerDefinition,
        credentials: AirTTYConnectionCredentials? = nil,
        includeJumpCredentials: Bool = true,
        hostSSHPort: Int? = nil
    ) throws -> AirTTYTarget {
        let jump = try configuredJumpChannel(for: server)
        let configuration = server.sshConfiguration(jumpChain: jump.map { [$0] } ?? [])
        let keychain = MobileKeychainStore.shared
        var target = try configuration.connectionTarget(
            peerNodeID: server.isPeerSelfHost ? server.peerNodeID : nil
        ) { candidate in
            if candidate.identifier == configuration.identifier {
                return credentials ?? Self.connectionCredentials(keychain.readServerKeyMaterial(serverID: server.id))
            }
            guard includeJumpCredentials, let jump else { return AirTTYConnectionCredentials() }
            return Self.connectionCredentials(keychain.readJumpSecrets(jumpID: jump.id))
        }
        if let hostSSHPort { target.port = hostSSHPort }
        if credentials == nil, let reference = target.credentialRef {
            target.password = keychain.readPassword(for: reference)
        }
        return target
    }

    func connectionTarget(
        for jump: SSHJumpChannel,
        credentials: AirTTYConnectionCredentials? = nil,
        includeJumpCredentials: Bool = true
    ) throws -> AirTTYTarget {
        let upstream = try jump.parentJumpChannelID.map { try requiredJumpChannel(for: $0) }
        let configuration = jump.configuration(upstreamChain: upstream.map { [$0] } ?? [])
        return try configuration.connectionTarget { candidate in
            if candidate.identifier == configuration.identifier {
                return credentials ?? Self.connectionCredentials(MobileKeychainStore.shared.readJumpSecrets(jumpID: jump.id))
            }
            guard includeJumpCredentials, let upstream else { return AirTTYConnectionCredentials() }
            return Self.connectionCredentials(MobileKeychainStore.shared.readJumpSecrets(jumpID: upstream.id))
        }
    }

    private static func connectionCredentials(_ secrets: MobileKeychainStore.StoredSSHSecrets) -> AirTTYConnectionCredentials {
        AirTTYConnectionCredentials(
            password: secrets.password.isEmpty ? nil : secrets.password,
            privateKeyPEM: secrets.privateKeyPEM.isEmpty ? nil : secrets.privateKeyPEM,
            passphrase: secrets.passphrase.isEmpty ? nil : secrets.passphrase
        )
    }

    private func buildTarget(
        from server: ServerDefinition,
        daemonStatus: MeshDaemonStatus,
        purpose: ConnectionPurpose
    ) -> ConnectionTarget? {
        if let peerID = server.peerNodeID, server.isPeerSelfHost || server.usesPeerHostSSH {
            let livePeer = daemonStatus.peers.first { $0.node.id == peerID }
            let decision = MobilePeerRoutePolicy.resolveSavedHostSSHPeer(
                purpose: purpose,
                liveAllowHostPTY: livePeer?.node.allowHostPTY,
                liveAllowHostMetrics: livePeer?.node.allowHostMetrics
            )
            if server.usesPeerHostSSH && decision == .unavailable { return nil }
            if server.isPeerSelfHost || (decision == .meshPeer && server.enginePreference == .auto) {
                let target = AirTTYTarget(
                    serverID: server.id.uuidString, timeoutSeconds: server.connectionTimeoutSeconds,
                    peerNodeID: peerID, peerService: .peer
                )
                let subtitle = livePeer.map { "组网节点 · \(meshPeerLinkLabel($0.route?.kind))" }
                    ?? "直连（免 SSHD）· \(peerID.prefix(8))"
                return (server.displayName, subtitle, .meshPeer, target)
            }
            do {
                let port = livePeer?.node.effectiveHostSSHPort ?? MeshHostSSHPort.effective(server.port)
                let target = try connectionTarget(for: server, hostSSHPort: port)
                let label = livePeer?.node.displayName ?? server.displayName
                return (server.displayName, Self.hostSSHSubtitle(user: target.username, peerLabel: label), .meshHostSSH, target)
            } catch {
                return nil
            }
        }

        do {
            let target = try connectionTarget(for: server)
            if let jump = try configuredJumpChannel(for: server) {
                return (server.displayName, "\(target.username)@\(server.host) (经 \(jump.displayName))", .jump, target)
            }
            if let peerID = target.peerNodeID {
                return (server.displayName, "\(target.username)@\(server.host) (穿透 \(peerID.prefix(8)))", .meshSubnet, target)
            }
            return (server.displayName, "\(target.username)@\(server.host):\(server.port)", .direct, target)
        } catch {
            return nil
        }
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

private func meshPeerLinkLabel(_ kind: AirTTYRouteKind?) -> String {
    switch kind {
    case .lan, .meshDirect: "DIRECT"
    case .meshRelay: "RELAY"
    default: "DISCONNECTED"
    }
}
