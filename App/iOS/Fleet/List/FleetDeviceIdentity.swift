import SSHMonCore
import SwiftUI

extension MobileAppModel {
    func fleetPeer(for hostID: UUID) -> MeshPeerRuntimeStatus? {
        if let server = fleetStore.localServers.first(where: { $0.id == hostID }) {
            guard server.isPeerSelfHost || server.usesPeerHostSSH else { return nil }
            return authStore.daemonStatus.peers.first { $0.node.id == server.peerNodeID }
        }
        return authStore.daemonStatus.peers.first { DeterministicNodeUUID.uuid(forNodeID: $0.node.id) == hostID }
    }

    /// A subnet connector is a hop. Only native and HOST_SSH targets share the node identity.
    func routeSource(for hostID: UUID, peer: MeshPeerRuntimeStatus? = nil) -> AirTTYRouteBadgeSource {
        let server = fleetStore.localServers.first { $0.id == hostID }
        let matchedPeer = peer ?? fleetPeer(for: hostID)
        let peerID = matchedPeer?.node.id ?? server.flatMap { $0.isPeerSelfHost || $0.usesPeerHostSSH ? $0.peerNodeID : nil }
        func matches(_ id: UUID?, _ targetPeer: String?) -> Bool {
            if id == hostID { return true }
            guard let targetPeer else { return false }
            return targetPeer == peerID || (server == nil && DeterministicNodeUUID.uuid(forNodeID: targetPeer) == hostID)
        }
        let terminals = terminalStore.sessions.filter {
            $0.hasLiveOrConnectingTransport && matches($0.serverID, $0.target.destinationPeerID)
        }
        let streams = fleetStore.activeStreams.values.filter { matches($0.hostID, $0.peerID) }
        return .host(
            sessions: terminals.map(\.sessionSnapshot) + streams.map(\.snapshot),
            isMesh: peerID != nil, peerRoute: matchedPeer?.route
        )
    }

    func routeSource(for peer: MeshPeerRuntimeStatus) -> AirTTYRouteBadgeSource {
        routeSource(for: DeterministicNodeUUID.uuid(forNodeID: peer.node.id), peer: peer)
    }
}

extension AirTTYConnectionTarget {
    var destinationPeerID: String? {
        guard peerService == .peer || peerService == .hostSSH else { return nil }
        return peerNodeID
    }
}

enum FleetDeviceIdentity {
    static func isMacNode(osType: String, name: String) -> Bool {
        let os = osType.lowercased()
        if os.contains("darwin") || os.contains("macos") { return true }
        let lower = name.lowercased()
        return lower == "this mac"
            || lower.contains("macbook")
            || lower.contains("mac-studio")
            || lower.contains("mac studio")
            || lower.contains("mac-mini")
            || lower.contains("mac mini")
            || lower.contains("imac")
    }
}

struct FleetThisMacPill: View {
    var body: some View {
        Text("This Mac")
            .font(MobileType.monoMicro)
            .foregroundStyle(MobilePalette.badgePurple)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(MobilePalette.badgePurple.opacity(0.14), in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }
}
