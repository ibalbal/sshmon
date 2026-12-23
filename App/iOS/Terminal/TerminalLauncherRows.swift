import SSHMonCore
import SwiftUI

struct TerminalRecentTarget: Identifiable {
    let id: UUID
    let name: String
    let subtitle: String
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
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: target.name)
                        .font(MobileType.bodyStrong)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                    Text(verbatim: model.routeSource(for: target.id).summary(languageCode: locale.identifier) ?? target.subtitle)
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.muted)
                    .accessibilityHidden(true)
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
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: peer.node.name.isEmpty ? peer.node.hostname : peer.node.name)
                        .font(MobileType.bodyStrong)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(verbatim: peer.node.osType)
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
                    .accessibilityHidden(true)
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
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: server.displayName)
                        .font(MobileType.bodyStrong)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(verbatim: model.routeSource(for: server.id).summary(languageCode: locale.identifier) ?? subtitle)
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
                    .accessibilityHidden(true)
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
