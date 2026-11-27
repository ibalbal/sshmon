import SSHMonCore
import SwiftUI

struct TerminalRecentTarget: Identifiable {
    let id: UUID
    let name: String
    let subtitle: String
}

struct TerminalActiveSessionRow: View {
    let session: MobileTerminalSessionController
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 10) {
                Circle()
                    .fill(phaseDotColor(session.phase))
                    .frame(width: MobileMetrics.statusDotSize, height: MobileMetrics.statusDotSize)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.dynamicTitle.isEmpty ? session.title : session.dynamicTitle)
                        .font(MobileType.bodyStrong)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                    Text(phaseStatusText(session.phase))
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Text("\(session.currentCols)×\(session.currentRows)")
                    .font(MobileType.footnote)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.muted)
            }
            .frame(minHeight: MobileMetrics.minTapSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func phaseDotColor(_ phase: MobileTerminalSessionController.ConnectionPhase) -> Color {
        switch phase {
        case .connected: return MobilePalette.pulse
        case .connecting, .awaitingHostTrust, .awaitingInteractivePrompt: return MobilePalette.amber
        case .exited, .failed: return MobilePalette.coral
        }
    }

    private func phaseStatusText(_ phase: MobileTerminalSessionController.ConnectionPhase) -> String {
        switch phase {
        case .connected: return "已连接"
        case .connecting: return "连接中"
        case .awaitingHostTrust: return "待确认主机指纹"
        case .awaitingInteractivePrompt(let p): return p.isOneTimeCode ? "待完成二次验证" : "待输入验证信息"
        case .exited(let code): return "已断开（退出码 \(code)）"
        case .failed: return "连接已断开"
        }
    }
}

struct TerminalRecentTargetRow: View {
    let target: TerminalRecentTarget
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 10) {
                Image(systemName: "clock")
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(MobilePalette.secondary)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(target.name)
                        .font(MobileType.bodyStrong)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                    Text(target.subtitle)
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.muted)
            }
            .frame(minHeight: MobileMetrics.minTapSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct TerminalMeshPeerRow: View {
    let peer: MeshPeerRuntimeStatus
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 10) {
                Circle()
                    .fill(MobilePalette.pulse)
                    .frame(width: MobileMetrics.statusDotSize, height: MobileMetrics.statusDotSize)
                VStack(alignment: .leading, spacing: 2) {
                    Text(peer.node.name.isEmpty ? peer.node.hostname : peer.node.name)
                        .font(MobileType.bodyStrong)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                    let linkName = peer.linkType == .direct ? "P2P 直连" : "加密中转"
                    Text("\(peer.node.osType) · \(linkName)")
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.muted)
            }
            .frame(minHeight: MobileMetrics.minTapSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct TerminalLocalServerRow: View {
    let server: ServerDefinition
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 10) {
                Image(systemName: "terminal")
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(MobilePalette.pulse)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(server.displayName)
                        .font(MobileType.bodyStrong)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                    Text(server.isPeerSelfHost ? "组网直连 · \(server.peerNodeID ?? "")" : "\(server.username)@\(server.host):\(server.port)")
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.muted)
            }
            .frame(minHeight: MobileMetrics.minTapSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
