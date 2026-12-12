import Foundation
import SSHMonCore

enum SSHTopologyModelBuilder {
    struct MeshPeerTopologySummary {
        var displayName: String
        var online: Bool
        var route: AirTTYRoute?
        var label: String?
    }

    static func buildServerTopology(
        draft: ServerDefinition,
        jumpChannels: [SSHJumpChannel],
        identities: [SSHIdentityProfile],
        meshPeer: MeshPeerTopologySummary?,
        remoteLoginLabel: String,
        report: AirTTYProbeReport?,
        isTesting: Bool,
        liveRTTMillis: Int?
    ) -> (nodes: [TopologyHopNode], edges: [TopologyHopEdge]) {
        let identityByID = Dictionary(identities.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
        let localSub = draft.peerNodeID != nil
            ? "QUIC 组网通道"
            : (draft.usesSSHConfig ? "SSH Config 路由" : "SSH")
        let srvIdentity = draft.identityID.flatMap { identityByID[$0] }
        let trimmedUser = draft.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let effUser = trimmedUser.isEmpty ? (srvIdentity?.username ?? "") : trimmedUser
        let rawHost = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetAddr = rawHost.isEmpty ? "待填目标地址" : "\(effUser.isEmpty ? "" : effUser + "@")\(rawHost):\(draft.port)"
        let targetBadge = srvIdentity.map { "🔑 \($0.displayName)" } ?? draft.authentication.title
        let failedKind = report?.failedStageKind
        let ok = report.map { $0.ok || $0.authenticated } ?? false

        let resolvedChain: [SSHJumpChannel]
        if let jumpID = draft.jumpChannelID {
            if let chain = try? SSHJumpChannel.resolveChain(leafID: jumpID, channels: jumpChannels), !chain.isEmpty {
                resolvedChain = chain
            } else if let single = jumpChannels.first(where: { $0.id == jumpID }) {
                resolvedChain = [single]
            } else {
                resolvedChain = []
            }
        } else {
            resolvedChain = []
        }

        var nodes: [TopologyHopNode] = [
            TopologyHopNode(id: "local", role: .localMac, title: "本机 Mac", subtitle: localSub, health: .active)
        ]
        var edges: [TopologyHopEdge] = []

        if let peerID = draft.peerNodeID, draft.isPeerSelfHost {
            let route = report == nil ? meshPeer?.route : report?.route
            let health: TopologyHopNode.Health = report.map { $0.ok ? .healthy : .unreachable } ?? .neutral
            nodes.append(TopologyHopNode(
                id: "target", role: .targetServer,
                title: draft.name.isEmpty ? (meshPeer?.displayName ?? peerID) : draft.displayName,
                subtitle: AirTTYPeerService.peer.displayName,
                health: health
            ))
            edges.append(TopologyHopEdge(
                id: "e-final", protocolLabel: (report == nil ? meshPeer?.label : route?.displayName) ?? "QUIC",
                latencyMs: route.flatMap { $0.hasKnownRTT ? $0.rttMs : nil },
                health: isTesting ? .probing : (report.map { $0.ok ? .healthy : .failed } ?? .neutral)
            ))
            return (nodes, edges)
        }

        if let peerID = draft.peerNodeID {
            let online = meshPeer?.online ?? false
            let route = meshPeer?.route
            let isDirect = route?.kind == .lan || route?.kind == .meshDirect
            let isHostSSH = draft.usesPeerHostSSH
            nodes.append(TopologyHopNode(
                id: "mesh",
                role: .meshGateway(online: online, isDirect: isDirect),
                title: meshPeer?.displayName ?? peerID,
                subtitle: online ? (isHostSSH ? "本机 SSH 隧道在线" : "组网入口在线") : "节点当前离线",
                badge: meshPeer?.label,
                health: online ? (isDirect ? .healthy : .warning) : .warning
            ))
            edges.append(TopologyHopEdge(
                id: "e-mesh",
                protocolLabel: "QUIC",
                latencyMs: route.flatMap { $0.hasKnownRTT ? $0.rttMs : nil },
                health: !online ? .warning : (isDirect ? .healthy : .warning)
            ))
        }

        if let jumpID = draft.jumpChannelID {
            let hop1Fail = failedKind == .tcp || resolvedChain.isEmpty
            let jAuthFail = failedKind == .jumpAuth
            let hop2Fail = failedKind == .jumpForward || (failedKind == .jump && !jAuthFail)

            if resolvedChain.isEmpty {
                nodes.append(TopologyHopNode(
                    id: "jump-\(jumpID.uuidString)",
                    role: .jumpBastion,
                    title: "未知跳板",
                    subtitle: "通道缺失或存在环路",
                    health: .failed
                ))
                edges.append(TopologyHopEdge(id: "e-jump-missing", protocolLabel: "TCP", health: .failed))
            } else {
                for (idx, hop) in resolvedChain.enumerated() {
                    let jIdentity = hop.identityID.flatMap { identityByID[$0] }
                    let jUser = hop.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? (jIdentity?.username ?? "")
                        : hop.username
                    let jSub = "\(jUser.isEmpty ? "" : jUser + "@")\(hop.host):\(hop.port)"
                    let jBadge = jIdentity.map { "🔑 \($0.displayName)" }
                        ?? (hop.usesSecureEnclavePrivateKey ? "安全隔区密钥" : (hop.authentication == .password ? "账号密码" : (hop.authentication == .privateKey ? "SSH 密钥" : "SSH 代理")))
                    let isLastHop = idx == resolvedChain.count - 1
                    let nodeHealth: TopologyHopNode.Health
                    if isLastHop && jAuthFail {
                        nodeHealth = .failed
                    } else if idx == 0 && hop1Fail {
                        nodeHealth = .unreachable
                    } else {
                        nodeHealth = report != nil ? .healthy : .active
                    }
                    nodes.append(TopologyHopNode(
                        id: idx == 0 && resolvedChain.count == 1 ? "jump" : "jump-\(idx)",
                        role: .jumpBastion,
                        title: hop.displayName,
                        subtitle: jSub,
                        badge: jBadge,
                        health: nodeHealth
                    ))
                    let edgeProto = idx == 0
                        ? (draft.peerNodeID != nil ? (draft.usesPeerHostSSH ? "本机 SSH" : "子网转发") : "TCP")
                        : "SSH 级联"
                    let edgeLatency = idx == 0 ? report.flatMap { $0.tcpConnectMs > 0 || !hop1Fail ? Int($0.tcpConnectMs) : nil } : nil
                    edges.append(TopologyHopEdge(
                        id: "e-hop-\(idx)",
                        protocolLabel: edgeProto,
                        latencyMs: edgeLatency,
                        health: isTesting ? .probing : (idx == 0 && hop1Fail ? .failed : (report != nil ? .healthy : .neutral))
                    ))
                }
            }

            let tgtFail = failedKind == .handshake || failedKind == .hostKey || failedKind == .auth || failedKind == .probe
            nodes.append(TopologyHopNode(
                id: "target",
                role: .targetServer,
                title: draft.name.isEmpty ? (rawHost.isEmpty ? "目标服务器" : rawHost) : draft.displayName,
                subtitle: targetAddr,
                badge: targetBadge,
                health: (hop1Fail || jAuthFail || hop2Fail) ? .unreachable : (tgtFail ? .failed : ((ok || liveRTTMillis != nil) ? .healthy : .neutral))
            ))
            edges.append(TopologyHopEdge(
                id: "e-target",
                protocolLabel: "SSH 隧道",
                latencyMs: (!hop1Fail && !jAuthFail ? report.map { Int($0.jumpConnectMs + $0.sshHandshakeMs) } : nil) ?? liveRTTMillis,
                health: isTesting ? .probing : ((hop1Fail || jAuthFail) ? .unreachable : (hop2Fail ? .failed : (report != nil ? .healthy : .neutral)))
            ))
            return (nodes, edges)
        }

        let tcpFail = failedKind == .tcp
        let tgtFail = failedKind != nil && !tcpFail
        let isDirectHostSSH = draft.usesPeerHostSSH
        let hostSSHSub = effUser.isEmpty ? "\(remoteLoginLabel) :\(draft.port)" : "\(effUser)@\(remoteLoginLabel) :\(draft.port)"
        nodes.append(TopologyHopNode(
            id: "target",
            role: .targetServer,
            title: draft.name.isEmpty ? (isDirectHostSSH ? "对端本机 SSH" : (rawHost.isEmpty ? "目标服务器" : rawHost)) : draft.displayName,
            subtitle: isDirectHostSSH ? hostSSHSub : targetAddr,
            badge: targetBadge,
            health: tcpFail ? .unreachable : (tgtFail ? .failed : ((ok || liveRTTMillis != nil) ? .healthy : .neutral))
        ))
        let finalProto: String
        if draft.peerNodeID != nil {
            finalProto = isDirectHostSSH ? "本机 SSH" : "子网转发"
        } else {
            finalProto = "SSH"
        }
        edges.append(TopologyHopEdge(
            id: "e-final",
            protocolLabel: finalProto,
            latencyMs: draft.peerNodeID != nil ? (report.map { Int($0.tcpConnectMs) } ?? liveRTTMillis) : (report.map { Int($0.totalMs) } ?? liveRTTMillis),
            health: isTesting ? .probing : (tcpFail ? .failed : ((ok || report != nil || liveRTTMillis != nil) ? .healthy : .neutral))
        ))
        return (nodes, edges)
    }

    static func buildJumpEditorTopology(
        draft: SSHJumpChannel,
        allChannels: [SSHJumpChannel],
        identities: [SSHIdentityProfile],
        boundCount: Int,
        report: AirTTYProbeReport?,
        isTesting: Bool
    ) -> (nodes: [TopologyHopNode], edges: [TopologyHopEdge]) {
        let identityByID = Dictionary(identities.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
        let upstreamHops: [SSHJumpChannel] = draft.parentJumpChannelID.flatMap {
            try? SSHJumpChannel.resolveChain(leafID: $0, channels: allChannels)
        } ?? []

        var nodes: [TopologyHopNode] = [
            TopologyHopNode(id: "local", role: .localMac, title: "本机 Mac", subtitle: "SSH", health: .active)
        ]
        var edges: [TopologyHopEdge] = []

        for (idx, up) in upstreamHops.enumerated() {
            let upLinked = up.identityID.flatMap { identityByID[$0] }
            let upUser = up.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? (upLinked?.username ?? "") : up.username
            nodes.append(TopologyHopNode(
                id: "upstream-\(idx)",
                role: .jumpBastion,
                title: up.displayName,
                subtitle: "\(upUser.isEmpty ? "" : upUser + "@")\(up.host):\(up.port)",
                badge: "上级跳板",
                health: .active
            ))
            edges.append(TopologyHopEdge(id: "e-up-\(idx)", protocolLabel: idx == 0 ? "SSH" : "SSH 级联", health: isTesting ? .probing : .neutral))
        }

        let linked = draft.identityID.flatMap { identityByID[$0] }
        let rawHost = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let effUser = draft.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? (linked?.username ?? "") : draft.username
        let jumpAddr = rawHost.isEmpty ? "待填写跳板地址" : "\(effUser.isEmpty ? "" : effUser + "@")\(rawHost):\(draft.port)"
        let badge = linked.map { "🔑 \($0.displayName)" }
            ?? (draft.usesSecureEnclavePrivateKey ? "安全隔区密钥" : (draft.authentication == .password ? "账号密码" : (draft.authentication == .privateKey ? "SSH 私钥" : "SSH 代理")))
        let ok = report.map { $0.ok || $0.authenticated } ?? false
        let tcpFail = report?.failedStageKind == .tcp
        let jumpFail = report != nil && !ok && !tcpFail

        nodes.append(TopologyHopNode(
            id: "jump",
            role: .jumpBastion,
            title: draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? (rawHost.isEmpty ? "跳板机" : rawHost) : draft.displayName,
            subtitle: jumpAddr,
            badge: badge,
            health: tcpFail ? .unreachable : (jumpFail ? .failed : (ok ? .healthy : .active))
        ))
        edges.append(TopologyHopEdge(
            id: "e1",
            protocolLabel: upstreamHops.isEmpty ? "SSH" : "SSH 级联",
            latencyMs: report.map { Int(max(1, $0.totalMs)) },
            health: isTesting ? .probing : (tcpFail ? .failed : (ok ? .healthy : (jumpFail ? .warning : .neutral)))
        ))

        nodes.append(TopologyHopNode(
            id: "downstream",
            role: .boundTargetsSummary(count: boundCount),
            title: boundCount > 0 ? "\(boundCount) 台内网主机" : "内网目标主机",
            subtitle: boundCount > 0 ? "复用此加密跳板隧道" : "保存后可在服务器中选用",
            health: ok ? .healthy : .neutral
        ))
        edges.append(TopologyHopEdge(id: "e2", protocolLabel: "TCP 转发", health: ok ? .healthy : .neutral))
        return (nodes, edges)
    }
}
