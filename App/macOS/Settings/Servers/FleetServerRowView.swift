import SwiftUI
import SSHMonCore

struct FleetServerRowView: View {
    var model: AppModel
    var state: HostState
    let server: ServerDefinition
    let onEdit: () -> Void
    let onRequestResetTrust: () -> Void
    let onRequestForgetCredentials: () -> Void
    let onRequestDelete: () -> Void

    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isPeerSelf: Bool { server.isPeerSelfHost && server.peerNodeID != nil }
    private var detached: Bool { model.detachedHostIDs.contains(server.id) }
    private var starred: Bool { model.dockPreferences.favorites.contains(server.id) }
    private var demoProfile: DemoServerProfile? {
        guard model.isDemo, state.snapshot == nil, !state.connecting, !state.hostKeyChanged else { return nil }
        return DemoServerProfile.resolve(for: server, demoMaximum: model.demoMaximum)
    }
    private var online: Bool { state.isMonitoring || (demoProfile?.online == true) }
    private var cpuPercent: Double? { state.snapshot?.cpu?.overallPercent ?? demoProfile?.cpu }
    private var memPercent: Double? { state.snapshot?.memory?.usedPercent ?? demoProfile?.memory }
    private var cpuWarn: Bool {
        let opts = model.services.options
        return (cpuPercent ?? 0) >= opts.cpuThreshold || state.alertMessage.contains("CPU")
    }
    private var memWarn: Bool {
        let opts = model.services.options
        return (memPercent ?? 0) >= opts.memoryThreshold || state.alertMessage.contains("内存")
    }
    private var hasAttention: Bool {
        state.hostKeyChanged || !state.alertMessage.isEmpty || state.connecting || cpuWarn || memWarn
    }

    private var statusDotColor: Color {
        if hasAttention { return MonitorColor.copper }
        if online { return MonitorColor.mint.opacity(0.88) }
        return SettingsPalette.tertiaryText.opacity(0.45)
    }

    private var anomalyPillText: String? {
        if state.hostKeyChanged { return "指纹变更" }
        if !state.alertMessage.isEmpty {
            return state.alertMessage.contains("演示") ? "负载偏高" : cleanLabel(state.alertMessage)
        }
        if cpuWarn { return "CPU 持续偏高" }
        if memWarn { return "内存偏高" }
        return nil
    }

    private var secondaryMetaLine: String {
        let base: String
        if isPeerSelf {
            base = "加密直连（无需配置 SSHD）"
        } else if let demo = demoProfile {
            base = demo.endpoint.replacingOccurrences(of: ":22", with: "")
        } else if server.username.isEmpty {
            base = server.usesSSHConfig && server.port == 22 ? server.host : "\(server.host):\(String(server.port))"
        } else {
            let portSuffix = server.port == 22 ? "" : ":\(String(server.port))"
            base = "\(server.username)@\(server.host)\(portSuffix)"
        }

        if let jump = model.jumpChannel(for: server) {
            return "\(base) · 经\(cleanLabel(jump.displayName))"
        } else if server.jumpChannelID != nil {
            return "\(base) · 跳板缺失"
        } else if !isPeerSelf, let peerID = server.peerNodeID {
            let peerName = model.meshController.peer(for: peerID)?.node.displayName ?? peerID
            return "\(base) · 经\(cleanLabel(peerName))"
        } else if server.usesSSHConfig && server.host != "demo.invalid" {
            return "\(base) · SSH 配置"
        }
        return base
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onEdit) {
                HStack(spacing: 12) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 7, height: 7)
                        .accessibilityLabel(state.hostKeyChanged ? "指纹变更" : (state.connecting ? "连接中" : (online ? "监控中" : "未连接")))

                    VStack(alignment: .leading, spacing: 2.5) {
                        HStack(spacing: 7) {
                            Text(cleanLabel(server.displayName))
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(MonitorColor.text)
                                .lineLimit(1)

                            if let pill = anomalyPillText {
                                Text(pill)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(MonitorColor.copper)
                                    .lineLimit(1)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(MonitorColor.copper.opacity(0.13), in: Capsule())
                            }
                        }

                        Text(secondaryMetaLine)
                            .font(.system(size: 11.5))
                            .foregroundStyle(SettingsPalette.tertiaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    restingTelemetryText
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            inlineActionCluster
        }
        .padding(.horizontal, 14)
        .frame(height: 58)
        .background(hovered ? SettingsPalette.hover : .clear)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .contextMenu { rowContextMenu }
    }

    @ViewBuilder
    private var restingTelemetryText: some View {
        if state.hostKeyChanged {
            Text("待核对指纹")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(MonitorColor.copper)
                .fixedSize()
        } else if state.connecting {
            Text("连接中…")
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.copper)
                .fixedSize()
        } else if online {
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Text("CPU")
                        .font(.system(size: 10.5))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                    Text(cpuPercent.map { String(format: "%2d%%", Int($0.rounded())) } ?? "—")
                        .font(.system(size: 12, weight: cpuWarn ? .semibold : .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(cpuWarn ? MonitorColor.copper : MonitorColor.secondary)
                }
                .frame(width: 60, alignment: .trailing)

                HStack(spacing: 4) {
                    Text("内存")
                        .font(.system(size: 10.5))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                    Text(memPercent.map { String(format: "%2d%%", Int($0.rounded())) } ?? "—")
                        .font(.system(size: 12, weight: memWarn ? .semibold : .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(memWarn ? MonitorColor.copper : MonitorColor.secondary)
                }
                .frame(width: 62, alignment: .trailing)
            }
            .fixedSize()
        } else {
            Text("未连接")
                .font(.system(size: 11.5))
                .foregroundStyle(SettingsPalette.tertiaryText)
                .fixedSize()
        }
    }

    private var inlineActionCluster: some View {
        let running = state.isMonitoring || state.connecting
        return HStack(spacing: 5) {
            if !model.isDemo {
                SettingsInlineIconButton(
                    symbol: running ? "stop.fill" : "play.fill",
                    tint: running ? MonitorColor.copper : MonitorColor.mint,
                    active: running,
                    help: running ? "断开监控连接" : "开始实时监控"
                ) {
                    if running { model.stop(server.id) } else { model.start(server.id) }
                }
                .disabled(model.isUpdatingServers || model.isShuttingDown)
            }

            SettingsInlineIconButton(
                symbol: "terminal",
                tint: MonitorColor.mint,
                help: "打开交互式终端与监控"
            ) {
                model.openTerminal(for: server.id)
            }
            .disabled(model.isUpdatingServers || model.isShuttingDown)

            SettingsInlineIconButton(
                symbol: "folder",
                tint: MonitorColor.mint,
                help: "打开 SFTP 文件管理"
            ) {
                model.openSFTP(for: server.id)
            }
            .disabled(model.isUpdatingServers || model.isShuttingDown)

            SettingsInlineIconButton(
                symbol: "macwindow.on.rectangle",
                tint: MonitorColor.mint,
                active: detached,
                help: detached ? "收纳独立浮窗" : "独立显示悬浮面板"
            ) {
                if detached { model.hidePanel(for: server.id) } else { model.showPanel(for: server.id) }
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private var rowContextMenu: some View {
        Button("编辑服务器配置…") { onEdit() }

        let running = state.isMonitoring || state.connecting
        Button(running ? "断开监控连接" : "开始实时监控") {
            if running { model.stop(server.id) } else { model.start(server.id) }
        }
        .disabled(model.isDemo || model.isUpdatingServers || model.isShuttingDown)

        Button("打开交互式终端") {
            model.openTerminal(for: server.id)
        }
        .disabled(model.isUpdatingServers || model.isShuttingDown)

        Button("打开 SFTP 文件管理") {
            model.openSFTP(for: server.id)
        }
        .disabled(model.isUpdatingServers || model.isShuttingDown)

        Button(detached ? "收纳独立浮窗" : "独立显示悬浮面板") {
            if detached { model.hidePanel(for: server.id) } else { model.showPanel(for: server.id) }
        }

        Button(starred ? "取消监控坞星标" : "设为监控坞星标置顶") {
            model.updateDockPreferences {
                if starred { $0.favorites.remove(server.id) } else { $0.favorites.insert(server.id) }
            }
        }

        Divider()

        if !isPeerSelf {
            Button("重置信任的主机指纹…") {
                onRequestResetTrust()
            }
            .disabled(model.isDemo || model.isUpdatingServers || model.isShuttingDown)

            Button("清除已保存凭据…", role: .destructive) {
                onRequestForgetCredentials()
            }
            .disabled(model.isDemo || model.isUpdatingServers || model.isShuttingDown)

            Divider()
        }

        Button("删除此服务器…", role: .destructive) {
            onRequestDelete()
        }
        .disabled(model.isUpdatingServers || model.isShuttingDown)
    }
}
