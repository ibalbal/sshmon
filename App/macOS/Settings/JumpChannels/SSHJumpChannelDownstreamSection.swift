import SwiftUI
import SSHMonCore

/// Resolved runtime & identity snapshot for one downstream server forwarded through a jump channel.
struct SSHJumpDownstreamHostInfo: Identifiable {
    let server: ServerDefinition
    let resolvedUsername: String
    let linkedIdentityName: String?
    let osSummary: String?
    let isOnline: Bool
    let isConnecting: Bool
    let hostKeyChanged: Bool
    let alertMessage: String
    let cpuPercent: Double?
    let memPercent: Double?
    let cpuWarn: Bool
    let memWarn: Bool

    var id: UUID { server.id }

    var hasAttention: Bool {
        hostKeyChanged || isConnecting || !alertMessage.isEmpty || cpuWarn || memWarn
    }
}

/// Section 3 — Operational Forwarded Intranet Fleet Surface.
/// Unified grouped surface with live dual-ring health dots, resolved monospaced endpoints,
/// real-time CPU/MEM readouts, and ultra-quiet ghost Terminal / SFTP quick actions.
struct SSHJumpChannelDownstreamSection: View {
    let hosts: [SSHJumpDownstreamHostInfo]
    let busy: Bool
    let onSelectServer: (ServerDefinition) -> Void
    let onOpenTerminal: (ServerDefinition) -> Void
    let onOpenSFTP: (ServerDefinition) -> Void

    private var onlineCount: Int {
        hosts.filter(\.isOnline).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("转发的内网主机")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)

                Text("\(hosts.count)")
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(SettingsPalette.tertiaryText)

                if onlineCount > 0 {
                    HStack(spacing: 4.5) {
                        Circle()
                            .fill(MonitorColor.mint)
                            .frame(width: 5.5, height: 5.5)
                        Text("\(onlineCount) 台监控中")
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(MonitorColor.mint)
                    }
                    .padding(.leading, 4)
                }

                Spacer(minLength: 0)
            }

            if hosts.isEmpty {
                emptyFleetSurface
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(hosts.enumerated()), id: \.element.id) { index, host in
                        if index > 0 {
                            Rectangle()
                                .fill(SettingsPalette.divider)
                                .frame(height: 0.5)
                                .padding(.leading, 38)
                        }
                        SSHJumpDownstreamServerRow(
                            host: host,
                            busy: busy,
                            onSelect: { onSelectServer(host.server) },
                            onOpenTerminal: { onOpenTerminal(host.server) },
                            onOpenSFTP: { onOpenSFTP(host.server) }
                        )
                    }
                }
                .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(SettingsPalette.divider, lineWidth: 0.5)
                }
            }
        }
    }

    private var emptyFleetSurface: some View {
        HStack(spacing: 10) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 16, weight: .light))
                .foregroundStyle(SettingsPalette.tertiaryText)
            Text("暂未绑定内网主机，可在服务器连接设置中选择此跳板通道。")
                .font(.system(size: 12))
                .foregroundStyle(SettingsPalette.tertiaryText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(SettingsPalette.divider, lineWidth: 0.5)
        }
    }
}

private struct SSHJumpDownstreamServerRow: View {
    let host: SSHJumpDownstreamHostInfo
    let busy: Bool
    let onSelect: () -> Void
    let onOpenTerminal: () -> Void
    let onOpenSFTP: () -> Void

    @State private var hovered = false

    private var resolvedEndpoint: String {
        let portSuffix = host.server.port == 22 ? "" : ":\(host.server.port)"
        if !host.resolvedUsername.isEmpty {
            return "\(host.resolvedUsername)@\(host.server.host)\(portSuffix)"
        }
        return "\(host.server.host):\(host.server.port)"
    }

    private var secondaryDetail: String? {
        if let os = host.osSummary, !os.isEmpty {
            return os
        }
        if let identity = host.linkedIdentityName, !identity.isEmpty {
            return identity
        }
        return nil
    }

    private var inlineAlertTag: String? {
        let lang = AppLanguageStore.shared
        if host.hostKeyChanged { return lang.tr("指纹变更") }
        if host.isConnecting { return lang.tr("连接中") }
        if !host.alertMessage.isEmpty {
            return host.alertMessage.contains("演示") ? lang.tr("负载偏高") : cleanLabel(host.alertMessage)
        }
        return nil
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSelect) {
                HStack(spacing: 6) {
                    statusIndicator
                        .padding(.trailing, 2)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(cleanLabel(host.server.displayName))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(MonitorColor.text)
                                .lineLimit(1)

                            if let tag = inlineAlertTag {
                                Text(verbatim: tag)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(MonitorColor.copper)
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                        }

                        HStack(spacing: 3) {
                            Text(verbatim: resolvedEndpoint)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(SettingsPalette.tertiaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .layoutPriority(1)

                            if let detail = secondaryDetail {
                                Text("·")
                                    .font(.system(size: 10))
                                    .foregroundStyle(SettingsPalette.tertiaryText.opacity(0.6))
                                Text(verbatim: detail)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(SettingsPalette.tertiaryText)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    telemetryReadout
                        .fixedSize()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 0) {
                SSHJumpGhostIconButton(
                    symbol: "terminal",
                    rowHovered: hovered,
                    help: "经此跳板打开终端",
                    action: onOpenTerminal
                )
                .disabled(busy)

                SSHJumpGhostIconButton(
                    symbol: "folder",
                    rowHovered: hovered,
                    help: "打开 SFTP 文件管理",
                    action: onOpenSFTP
                )
                .disabled(busy)

                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(hovered ? MonitorColor.secondary : SettingsPalette.tertiaryText.opacity(0.65))
                    .frame(width: 11, alignment: .trailing)
                    .onTapGesture(perform: onSelect)
            }
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .frame(height: 52)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hovered ? SettingsPalette.hover : Color.clear)
        .onHover { hovered = $0 }
    }

    private var statusIndicator: some View {
        ZStack {
            if host.hasAttention {
                Circle()
                    .fill(MonitorColor.copper.opacity(0.20))
                    .frame(width: 14, height: 14)
                Circle()
                    .fill(MonitorColor.copper)
                    .frame(width: 7, height: 7)
            } else if host.isOnline {
                Circle()
                    .fill(MonitorColor.mint.opacity(0.18))
                    .frame(width: 14, height: 14)
                Circle()
                    .fill(MonitorColor.mint)
                    .frame(width: 7, height: 7)
            } else {
                Circle()
                    .strokeBorder(SettingsPalette.tertiaryText.opacity(0.32), lineWidth: 1)
                    .frame(width: 11, height: 11)
                Circle()
                    .fill(SettingsPalette.tertiaryText.opacity(0.38))
                    .frame(width: 5, height: 5)
            }
        }
        .frame(width: 14, height: 14)
    }

    @ViewBuilder
    private var telemetryReadout: some View {
        if host.hostKeyChanged {
            Text("待核对指纹")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(MonitorColor.copper)
        } else if host.isConnecting {
            Text("连接中…")
                .font(.system(size: 11))
                .foregroundStyle(MonitorColor.copper)
        } else if host.isOnline {
            HStack(spacing: 6) {
                HStack(spacing: 2.5) {
                    Text(verbatim: "CPU")
                        .font(.system(size: 9.5))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                    Text(host.cpuPercent.map { String(format: "%2d%%", Int($0.rounded())) } ?? "—")
                        .font(.system(size: 10.5, weight: host.cpuWarn ? .semibold : .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(host.cpuWarn ? MonitorColor.copper : MonitorColor.secondary)
                }
                HStack(spacing: 2.5) {
                    Text("内存")
                        .font(.system(size: 9.5))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                    Text(host.memPercent.map { String(format: "%2d%%", Int($0.rounded())) } ?? "—")
                        .font(.system(size: 10.5, weight: host.memWarn ? .semibold : .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(host.memWarn ? MonitorColor.copper : MonitorColor.secondary)
                }
            }
        } else {
            Text("待机")
                .font(.system(size: 11))
                .foregroundStyle(SettingsPalette.tertiaryText)
        }
    }
}

private struct SSHJumpGhostIconButton: View {
    let symbol: String
    let rowHovered: Bool
    let help: LocalizedStringKey
    let action: () -> Void

    @State private var hovered = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(
                    hovered && enabled
                        ? MonitorColor.mint
                        : (rowHovered ? MonitorColor.secondary : SettingsPalette.tertiaryText.opacity(0.82))
                )
                .frame(width: 22, height: 22)
                .background(
                    hovered && enabled ? SettingsPalette.selectedRow : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.4)
        .help(Text(help))
        .accessibilityLabel(Text(help))
        .onHover { hovered = enabled && $0 }
    }
}
