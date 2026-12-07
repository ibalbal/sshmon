import SSHMonCore
import SSHMonShared
import SwiftUI

/// Three-tier zero-forced-install remote connection classification (Master Plan N9).
enum FleetNodeConnectionTier: Equatable, Sendable {
    case t1SSH
    case t2SMLD
    case t3Mesh

    var pillTitle: String {
        switch self {
        case .t1SSH: return "T1 SSH"
        case .t2SMLD: return "T2 SMLD"
        case .t3Mesh: return "T3 Mesh"
        }
    }

    var tint: Color {
        switch self {
        case .t1SSH: return MobilePalette.secondary
        case .t2SMLD: return MobilePalette.cyan
        case .t3Mesh: return MobilePalette.pulse
        }
    }
}

enum FleetNodeTierResolver {
    static func resolve(
        host: HostSnapshot,
        server: ServerDefinition?,
        peers: [MeshPeerRuntimeStatus]
    ) -> (tier: FleetNodeConnectionTier, isThisMac: Bool, rttLabel: String?) {
        let matchedPeer: MeshPeerRuntimeStatus? = {
            if let pid = server?.peerNodeID, !pid.isEmpty {
                return peers.first(where: { $0.node.id == pid })
            }
            return peers.first(where: { DeterministicNodeUUID.uuid(forNodeID: $0.node.id) == host.hostID })
        }()

        let isMac = isMacNode(osType: matchedPeer?.node.osType ?? "", name: host.name)

        if let peer = matchedPeer {
            let rtt: String? = peer.rttMillis > 0 ? "\(peer.rttMillis)ms" : nil
            if peer.linkType == .direct, isLANRemoteAddress(peer.remoteAddr) {
                return (.t2SMLD, isMac, rtt)
            }
            return (.t3Mesh, isMac, rtt)
        }

        if let server, server.isPeerSelfHost || server.usesPeerHostSSH {
            return (.t3Mesh, isMac, nil)
        }
        return (.t1SSH, isMac, nil)
    }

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

    private static func isLANRemoteAddress(_ addr: String?) -> Bool {
        guard let addr = addr?.trimmingCharacters(in: .whitespacesAndNewlines), !addr.isEmpty else {
            return false
        }
        let hostPart: String
        if addr.hasPrefix("["), let end = addr.firstIndex(of: "]") {
            hostPart = String(addr[addr.index(after: addr.startIndex)..<end]).lowercased()
        } else {
            hostPart = (addr.split(separator: ":").first.map(String.init) ?? addr).lowercased()
        }
        if hostPart.hasSuffix(".local")
            || (hostPart.contains(":") && (hostPart.hasPrefix("fe80:") || hostPart.hasPrefix("fd") || hostPart.hasPrefix("fc"))) {
            return true
        }
        let octets = hostPart.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return false }
        if octets[0] == 10 { return true }
        if octets[0] == 192 && octets[1] == 168 { return true }
        if octets[0] == 172 && (16...31).contains(octets[1]) { return true }
        return false
    }
}

struct FleetNodeTierPill: View {
    let tier: FleetNodeConnectionTier

    var body: some View {
        Text(tier.pillTitle)
            .font(MobileType.monoMicro)
            .foregroundStyle(tier.tint)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(tier.tint.opacity(0.12), in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }
}

struct FleetThisMacPill: View {
    var body: some View {
        Text("This Mac")
            .font(MobileType.monoMicro)
            .foregroundStyle(MobilePalette.accentText)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(MobilePalette.accentSoft, in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }
}
