import Foundation
import SSHMonPersistence
import SSHMonShared

extension FleetStore {
    public func resolveConnectionTarget(for hostID: UUID, daemonStatus: MeshDaemonStatus) -> (
        title: String,
        subtitle: String,
        transport: MobileChannelTransport,
        sshConfig: MobileBridgeSSHConfig,
        peerNodeID: String?
    )? {
        if let srv = localServers.first(where: { $0.id == hostID }) {
            return buildTarget(from: srv)
        }
        if let peer = daemonStatus.peers.first(where: { DeterministicNodeUUID.uuid(forNodeID: $0.node.id) == hostID }) {
            let dummySSH = MobileBridgeSSHConfig(
                identifier: peer.node.id,
                host: peer.node.hostname.isEmpty ? peer.node.id : peer.node.hostname,
                port: 22,
                timeoutSeconds: 20,
                transport: .meshPeer,
                auth: MobileBridgeSSHAuth(method: "automatic", username: "peer"),
                jump: nil,
                peerNodeId: peer.node.id
            )
            let nodeTitle = peer.node.name.isEmpty ? (peer.node.hostname.isEmpty ? peer.node.id : peer.node.hostname) : peer.node.name
            return (nodeTitle, "组网节点 · \(peer.linkType.rawValue.uppercased())", .meshPeer, dummySSH, peer.node.id)
        }
        return nil
    }

    public func buildTarget(from srv: ServerDefinition) -> (
        title: String,
        subtitle: String,
        transport: MobileChannelTransport,
        sshConfig: MobileBridgeSSHConfig,
        peerNodeID: String?
    ) {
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

        if let jumpID = srv.jumpChannelID, let jump = jumpChannels.first(where: { $0.id == jumpID }) {
            let jSecrets = MobileKeychainStore.shared.readJumpSecrets(jumpID: jump.id)
            let jEndpoint = MobileBridgeJumpEndpoint(
                id: jump.id.uuidString, host: jump.host, port: jump.port,
                auth: MobileBridgeSSHAuth(
                    method: jump.authentication.rawValue, username: jump.username,
                    password: jSecrets.password, privateKeyPem: jSecrets.privateKeyPEM, passphrase: jSecrets.passphrase
                )
            )
            let cfg = MobileBridgeSSHConfig(
                identifier: srv.id.uuidString, host: srv.host, port: srv.port,
                timeoutSeconds: srv.connectionTimeoutSeconds,
                transport: .jump, auth: auth, jump: jEndpoint, peerNodeId: nil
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
        func curve(base: Double, amp: Double) -> [SnapshotPoint] {
            (0..<30).map { idx in
                let t = now.addingTimeInterval(Double(idx - 29) * 2.0)
                let v = min(99, max(2, base + sin(Double(idx) * 0.45) * amp))
                return SnapshotPoint(sampledAt: t, value: v)
            }
        }
        return [
            HostSnapshot(hostID: demoIDs[0], name: "hk-prod-api-01", status: .connected, sampledAt: now,
                         cpuPercent: 92.4, memoryPercent: 78.5, temperatureCelsius: 71.0,
                         receiveBytesPerSecond: 18_400_000, sendBytesPerSecond: 6_200_000, diskPercent: 64.0,
                         cpuHistory: curve(base: 89, amp: 6), memoryHistory: curve(base: 77, amp: 2)),
            HostSnapshot(hostID: demoIDs[1], name: "sg-core-db-primary", status: .connected, sampledAt: now,
                         cpuPercent: 34.2, memoryPercent: 68.1, temperatureCelsius: 52.0,
                         receiveBytesPerSecond: 4_120_000, sendBytesPerSecond: 2_890_000, diskPercent: 73.5,
                         cpuHistory: curve(base: 34, amp: 8), memoryHistory: curve(base: 68, amp: 1.5)),
            HostSnapshot(hostID: demoIDs[2], name: "bj-gpu-worker-02", status: .connected, sampledAt: now,
                         cpuPercent: 48.0, memoryPercent: 54.0, temperatureCelsius: 58.0,
                         receiveBytesPerSecond: 920_000, sendBytesPerSecond: 410_000, diskPercent: 41.2,
                         cpuHistory: curve(base: 46, amp: 11), memoryHistory: curve(base: 54, amp: 3)),
            HostSnapshot(hostID: demoIDs[3], name: "tok-edge-gateway", status: .disconnected,
                         sampledAt: now.addingTimeInterval(-180),
                         cpuPercent: 12.0, memoryPercent: 39.0, temperatureCelsius: 44.0,
                         receiveBytesPerSecond: 0, sendBytesPerSecond: 0, diskPercent: 29.0,
                         cpuHistory: curve(base: 14, amp: 3), memoryHistory: curve(base: 39, amp: 1)),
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
