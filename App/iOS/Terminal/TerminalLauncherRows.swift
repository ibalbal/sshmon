import SSHMonCore
import SwiftUI

struct TerminalRecentTarget: Identifiable {
    let id: UUID
    let name: String
    let subtitle: String
}

/// Standard active session row strictly programming against `MobileTerminalSessionDriving`.
struct TerminalActiveSessionRow<Session: MobileTerminalSessionDriving>: View {
    @Environment(\.locale) private var locale

    let session: Session
    let onSelect: () -> Void

    private var displayTitle: String {
        let osc = session.state.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return osc.isEmpty ? session.title : osc
    }

    private var statusVisual: (symbol: String, tint: Color, summary: String) {
        if session.state.isHistoryOnly {
            return ("clock.arrow.circlepath", MobilePalette.secondary, "上次画面 · 只读")
        }
        if session.isAwaitingDeferredAttach {
            return ("archivebox", MobilePalette.secondary, "本地存档 · 切换后附着")
        }
        switch session.state.link {
        case .attached:
            let route = session.routeSource.summary(languageCode: locale.identifier)
            let role = session.state.canWrite ? "可输入" : "旁观 · 只读"
            let text = [role, route].compactMap { $0 }.joined(separator: " · ")
            return (session.state.canWrite ? "keyboard" : "eye",
                    session.state.canWrite ? MobilePalette.pulse : MobilePalette.secondary,
                    text)
        case .connecting:
            return ("arrow.triangle.2.circlepath", MobilePalette.amber, "正在连接…")
        case .reconnecting:
            return ("arrow.triangle.2.circlepath", MobilePalette.amber, "正在重连…")
        case .daemonRestarting:
            return ("arrow.triangle.2.circlepath", MobilePalette.amber, "连接服务重启中…")
        case .restored:
            return ("archivebox", MobilePalette.secondary, "本地存档")
        case .ended(let code, let error):
            if let code, error == nil {
                return ("checkmark.circle", MobilePalette.secondary, "会话已结束（退出码 \(code)）")
            }
            return ("wifi.slash", MobilePalette.coral, "连接已断开")
        }
    }

    var body: some View {
        let visual = statusVisual
        Button(action: onSelect) {
            HStack(spacing: 10) {
                Image(systemName: visual.symbol)
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(visual.tint)
                    .frame(width: 20)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: displayTitle)
                            .font(MobileType.bodyStrong)
                            .foregroundStyle(MobilePalette.text)
                            .lineLimit(1)
                        if session.state.activity == .waitingApproval {
                            Text("待审批")
                                .font(MobileType.monoMicro)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(MobilePalette.amber.opacity(0.18), in: Capsule())
                                .foregroundStyle(MobilePalette.amber)
                        }
                    }
                    Text(verbatim: visual.summary)
                        .font(MobileType.caption)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)
                Text(verbatim: "\(session.currentCols)×\(session.currentRows)")
                    .font(MobileType.footnote)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.muted)
            }
            .frame(minHeight: MobileMetrics.minTapSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
