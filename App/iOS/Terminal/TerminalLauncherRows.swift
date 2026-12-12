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
                    HStack(spacing: 6) {
                        Text(session.dynamicTitle.isEmpty ? session.title : session.dynamicTitle)
                            .font(MobileType.bodyStrong)
                            .foregroundStyle(MobilePalette.text)
                            .lineLimit(1)
                        if let aiBadge = session.aiActivityState.shortBadgeText {
                            Text(aiBadge)
                                .font(MobileType.monoMicro)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(
                                    (session.aiActivityState.isWaitingApproval ? MobilePalette.amber : MobilePalette.pulse).opacity(0.18),
                                    in: Capsule()
                                )
                                .foregroundStyle(session.aiActivityState.isWaitingApproval ? MobilePalette.amber : MobilePalette.pulse)
                        }
                    }
                    Text(sessionStatus)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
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
        case .connecting, .reconnecting, .daemonRestarting: return MobilePalette.amber
        case .exited, .failed: return MobilePalette.coral
        }
    }

    private var sessionStatus: String {
        switch session.phase {
        case .connected, .connecting, .reconnecting:
            return session.routeSummary ?? ""
        case .daemonRestarting: return String(localized: "连接服务重启中…")
        case .exited(let code):
            return code.map { String(localized: "会话已结束（退出码 \($0)）") }
                ?? String(localized: "会话已结束（退出码未知）")
        case .failed: return String(localized: "连接已断开")
        }
    }
}

struct TerminalRecentTargetRow: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(\.locale) private var locale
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
                    Text(model.routeSource(for: target.id).summary(languageCode: locale.identifier) ?? target.subtitle)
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
    @Environment(MobileAppModel.self) private var model
    let peer: MeshPeerRuntimeStatus
    let onTap: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            peerButton
            RouteBadgeView(source: model.routeSource(for: peer), destination: peer.node.displayName)
                .padding(.leading, MobileMetrics.statusDotSize + 10)
        }
    }

    private var peerButton: some View {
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
                    HStack(spacing: 6) {
                        Text(peer.node.osType)
                            .font(MobileType.caption)
                            .foregroundStyle(MobilePalette.secondary)
                            .lineLimit(1)
                        if !peer.node.allowHostPTY && peer.node.canUseHostSSH {
                            TerminalCapabilityChip(title: "本机 SSH")
                        }
                    }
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
    @Environment(MobileAppModel.self) private var model
    @Environment(\.locale) private var locale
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
                    HStack(spacing: 6) {
                        Text(model.routeSource(for: server.id).summary(languageCode: locale.identifier) ?? subtitle)
                            .font(MobileType.caption)
                            .foregroundStyle(MobilePalette.secondary)
                            .lineLimit(1)
                        if server.usesPeerHostSSH {
                            TerminalCapabilityChip(title: "本机 SSH")
                        }
                    }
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

    private var subtitle: String {
        if server.isPeerSelfHost { return server.peerNodeID ?? String(localized: "Mesh 节点") }
        if server.usesPeerHostSSH { return "\(server.username) · \(String((server.peerNodeID ?? "").prefix(8)))" }
        return "\(server.username)@\(server.host):\(server.port)"
    }
}

/// Small capsule tag describing a peer/server capability (e.g.「本机 SSH」).
struct TerminalCapabilityChip: View {
    let title: LocalizedStringKey

    var body: some View {
        Text(title)
            .font(MobileType.footnoteStrong)
            .foregroundStyle(MobilePalette.pulse)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(MobilePalette.pulse.opacity(0.12), in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }
}
