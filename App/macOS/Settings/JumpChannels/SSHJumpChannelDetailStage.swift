import AppKit
import SwiftUI
import SSHMonCore

/// Editorial right-side detail canvas for a selected `SSHJumpChannel`.
/// Zero nested card boxes: dominant Hero Title + RTT metric, one flat architectural
/// vector diagram surface, aligned property rows, and clean clickable downstream server rows.
struct SSHJumpChannelDetailStage: View {
    let channel: SSHJumpChannel
    let linkedIdentity: SSHIdentityProfile?
    let probeState: JumpChannelProbeState
    let downstreamHosts: [SSHJumpDownstreamHostInfo]
    let bypassTUNEnabled: Bool
    let isDemo: Bool
    let busy: Bool
    let onProbe: () -> Void
    let onEdit: () -> Void
    let onResetHostTrust: () -> Void
    let onForgetCredentials: () -> Void
    let onDelete: () -> Void
    let onOpenIdentities: () -> Void
    let onSelectServer: (ServerDefinition) -> Void
    let onOpenTerminal: (ServerDefinition) -> Void
    let onOpenSFTP: (ServerDefinition) -> Void

    @State private var endpointHovered = false
    @State private var copiedEndpoint = false
    @State private var menuHovered = false

    private var effectiveUser: String {
        let own = channel.username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !own.isEmpty { return own }
        return linkedIdentity?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var endpoint: String {
        "\(effectiveUser.isEmpty ? "ssh" : effectiveUser)@\(channel.host):\(channel.port)"
    }

    private var probeReport: SSHConnectionProbeReport? {
        switch probeState {
        case .reachable(_, let report, _): return report
        case .failed(_, let report, _): return report
        case .untested, .probing: return nil
        }
    }

    private var bastionAuthCaption: String {
        let lang = AppLanguageStore.shared
        if let linkedIdentity {
            switch linkedIdentity.authentication {
            case .privateKey:
                let pub = linkedIdentity.publicKey?.lowercased() ?? ""
                if pub.hasPrefix("ssh-ed25519") { return "Ed25519" }
                if pub.hasPrefix("ssh-rsa") { return "RSA" }
                if pub.hasPrefix("ecdsa-") { return "ECDSA" }
                return lang.tr("私钥认证")
            case .password:
                return lang.tr("密码认证")
            case .agent:
                return lang.tr("SSH 代理")
            }
        }
        switch channel.authentication {
        case .privateKey:
            return lang.tr(channel.usesKeychainPrivateKey ? "钥匙串私钥" : "私钥认证")
        case .password:
            return lang.tr("密码认证")
        case .automatic:
            return lang.tr("SSH 代理")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            heroHeaderSection
                .padding(.horizontal, 28)
                .padding(.top, 18)
                .padding(.bottom, 16)

            Rectangle()
                .fill(SettingsPalette.divider)
                .frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SSHJumpRouteVectorDiagram(
                        authCaption: bastionAuthCaption,
                        probeState: probeState,
                        downstreamHosts: downstreamHosts,
                        bypassTUNEnabled: bypassTUNEnabled,
                        onSelectServer: onSelectServer
                    )

                    SSHJumpChannelIdentityTrustSection(
                        channel: channel,
                        linkedIdentity: linkedIdentity,
                        probeReport: probeReport,
                        onOpenIdentities: onOpenIdentities,
                        onEdit: onEdit
                    )

                    SSHJumpChannelDownstreamSection(
                        hosts: downstreamHosts,
                        busy: busy,
                        onSelectServer: onSelectServer,
                        onOpenTerminal: onOpenTerminal,
                        onOpenSFTP: onOpenSFTP
                    )
                }
                .padding(.horizontal, 28)
                .padding(.top, 16)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SettingsPalette.canvas)
        .onChange(of: channel.id) { _, _ in
            copiedEndpoint = false
        }
        .task(id: copiedEndpoint) {
            guard copiedEndpoint else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copiedEndpoint = false
        }
    }

    private var heroHeaderSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    statusEyebrow

                    Text(cleanLabel(channel.displayName))
                        .font(.system(size: 22, weight: .bold))
                        .tracking(-0.3)
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(2)

                    endpointCopyButton
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .trailing, spacing: 4) {
                    heroMetricReadout
                }
                .fixedSize()
            }

            HStack(spacing: 8) {
                Button(action: onProbe) {
                    HStack(spacing: 5) {
                        if probeState.isProbing {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.75)
                        } else {
                            Image(systemName: "bolt.horizontal.fill")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        Text("探测连通性")
                    }
                }
                .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                .fixedSize()
                .disabled(busy || probeState.isProbing)

                Button("编辑通道", action: onEdit)
                    .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    .fixedSize()
                    .disabled(busy)

                Spacer(minLength: 8)

                overflowMenuButton
            }
            .padding(.top, 12)
        }
    }

    @ViewBuilder
    private var statusEyebrow: some View {
        HStack(spacing: 5.5) {
            switch probeState {
            case .reachable:
                Circle()
                    .fill(MonitorColor.mint)
                    .frame(width: 6.5, height: 6.5)
                Text("链路可达")
                    .foregroundStyle(MonitorColor.mint)
            case .failed:
                Circle()
                    .fill(MonitorColor.coral)
                    .frame(width: 6.5, height: 6.5)
                Text("探测未通过")
                    .foregroundStyle(MonitorColor.coral)
            case .probing:
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.58)
                    .frame(width: 10, height: 10)
                Text("探测中…")
                    .foregroundStyle(MonitorColor.blue)
            case .untested:
                Circle()
                    .strokeBorder(SettingsPalette.tertiaryText.opacity(0.65), lineWidth: 1.2)
                    .frame(width: 6.5, height: 6.5)
                Text("尚未探测")
                    .foregroundStyle(SettingsPalette.tertiaryText)
            }
        }
        .font(.system(size: 11, weight: .medium))
    }

    private var endpointCopyButton: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(endpoint, forType: .string)
            copiedEndpoint = true
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: endpoint)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(endpointHovered ? MonitorColor.text : MonitorColor.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if copiedEndpoint {
                    HStack(spacing: 2.5) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9.5, weight: .bold))
                        Text("已复制")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(MonitorColor.mint)
                    .fixedSize()
                } else {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10.5))
                        .foregroundStyle(endpointHovered ? MonitorColor.secondary : SettingsPalette.tertiaryText)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { endpointHovered = $0 }
        .help(Text("点击复制 \(endpoint)"))
    }

    @ViewBuilder
    private var heroMetricReadout: some View {
        switch probeState {
        case .reachable(let ms, _, _):
            let clamped = max(1, ms)
            HStack(alignment: .firstTextBaseline, spacing: 2.5) {
                Text("\(clamped)")
                    .font(.system(size: 28, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(SSHJumpRouteVectorDiagram.latencyColor(clamped))
                Text("ms")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SettingsPalette.tertiaryText)
            }
        case .failed:
            Text("不可达")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(MonitorColor.coral)
                .padding(.top, 4)
        case .probing:
            ProgressView()
                .controlSize(.small)
                .padding(.top, 8)
        case .untested:
            Text("—")
                .font(.system(size: 24, weight: .light, design: .monospaced))
                .foregroundStyle(SettingsPalette.tertiaryText)
        }
    }

    private var overflowMenuButton: some View {
        Menu {
            Button("重置跳板主机指纹…", action: onResetHostTrust).disabled(isDemo || busy)
            Button("清除保存的凭据…", role: .destructive, action: onForgetCredentials).disabled(isDemo || busy)
            Divider()
            Button("删除此通道…", role: .destructive, action: onDelete).disabled(busy || !downstreamHosts.isEmpty)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(menuHovered && !busy ? MonitorColor.text : MonitorColor.secondary)
                .frame(width: 26, height: 26)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .tint(menuHovered && !busy ? MonitorColor.text : MonitorColor.secondary)
        .frame(width: 26, height: 26)
        .background(
            menuHovered && !busy ? SettingsPalette.hover : Color.clear,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .opacity(busy ? 0.42 : 1)
        .fixedSize()
        .disabled(busy)
        .help(Text("更多操作"))
        .accessibilityLabel(Text("更多操作"))
        .onHover { menuHovered = !busy && $0 }
    }
}
