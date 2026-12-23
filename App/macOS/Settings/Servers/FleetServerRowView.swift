import AppKit
import SwiftUI
import SSHMonCore

struct FleetServerRowView: View {
    var model: AppModel
    var state: HostState
    let server: ServerDefinition
    let onEdit: () -> Void
    let onOpenTrustList: () -> Void
    let onRequestForgetCredentials: () -> Void
    let onRequestDelete: () -> Void

    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isPeerSelf: Bool { server.isPeerSelfHost && server.peerNodeID != nil }
    private var boundMeshPeer: MeshPeerRuntimeStatus? { server.peerNodeID.flatMap { model.meshController.peer(for: $0) } }
    private var routeSource: AirTTYRouteBadgeSource { model.routeSource(for: server) }
    private var upgrading: Bool {
        guard let id = server.peerNodeID else { return false }
        return model.meshController.upgradingNodeIDs.contains(id)
    }
    private var canOfferDirectUpgrade: Bool {
        guard !model.isUpdatingServers, !model.isShuttingDown, let peer = boundMeshPeer else { return false }
        return peer.node.online && routeSource.route?.kind == .meshRelay
    }
    private var starred: Bool { model.dockPreferences.favorites.contains(server.id) }
    private var demoProfile: DemoServerProfile? {
        guard model.isDemo, state.snapshot == nil, !state.connecting, !state.hostKeyChanged else { return nil }
        return DemoServerProfile.resolve(for: server, demoMaximum: model.demoMaximum)
    }
    private var online: Bool { state.isMonitoring || (demoProfile?.online == true) }
    private var nodeSymbolName: String {
        Self.symbolName(for: server)
    }

    static func symbolName(for server: ServerDefinition) -> String {
        if server.isPeerDirect { return "point.3.connected.trianglepath.dotted" }
        if server.jumpChannelID != nil || server.peerNodeID != nil { return "network" }
        return "server.rack"
    }
    private var cpuPercent: Double? { state.snapshot?.cpu?.overallPercent ?? demoProfile?.cpu }
    private var memPercent: Double? { state.snapshot?.memory?.usedPercent ?? demoProfile?.memory }
    private var cpuWarn: Bool { (cpuPercent ?? 0) >= model.services.options.cpuThreshold || state.alertMessage.contains("CPU") }
    private var memWarn: Bool { (memPercent ?? 0) >= model.services.options.memoryThreshold || state.alertMessage.contains("内存") }
    private var statusDotColor: Color {
        if anomalyPillText != nil || state.connecting { return MonitorColor.copper }
        return online ? MonitorColor.mint.opacity(0.88) : SettingsPalette.tertiaryText.opacity(0.45)
    }

    private var anomalyPillText: String? {
        let lang = AppLanguageStore.shared
        if state.hostKeyChanged { return lang.tr("指纹变更") }
        if !state.alertMessage.isEmpty {
            return state.alertMessage.contains("演示") ? lang.tr("负载偏高") : cleanLabel(state.alertMessage)
        }
        if cpuWarn { return lang.tr("CPU 持续偏高") }
        if memWarn { return lang.tr("内存偏高") }
        return nil
    }

    private var secondaryMetaLine: String {
        let lang = AppLanguageStore.shared
        let base: String
        if isPeerSelf {
            return lang.tr("组网节点 · 免 SSHD")
        } else if server.usesPeerHostSSH {
            let suffix = server.port == 22 ? "" : ":\(server.port)"
            return [server.username, lang.tr("本机 SSH") + suffix].filter { !$0.isEmpty }.joined(separator: " · ")
        } else if let demo = demoProfile {
            base = demo.endpoint.replacingOccurrences(of: ":22", with: "")
        } else if server.username.isEmpty {
            base = server.usesSSHConfig && server.port == 22 ? server.host : "\(server.host):\(String(server.port))"
        } else {
            let portSuffix = server.port == 22 ? "" : ":\(String(server.port))"
            base = "\(server.username)@\(server.host)\(portSuffix)"
        }

        if server.jumpChannelID != nil, model.jumpChannel(for: server) == nil {
            return "\(base) · " + lang.tr("跳板缺失")
        }
        if server.usesSSHConfig && server.host != "demo.invalid" {
            return "\(base) · " + lang.tr("SSH 配置")
        }
        return base
    }

    var body: some View {
        HStack(spacing: FleetServerTable.spacing) {
            VStack(alignment: .leading, spacing: 2) {
                Button(action: onEdit) {
                    HStack(spacing: 10) {
                        ZStack(alignment: .bottomTrailing) {
                            Image(systemName: nodeSymbolName)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(online ? MonitorColor.text.opacity(0.85) : MonitorColor.secondary)
                                .frame(width: 28, height: 28)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(SettingsPalette.subtleFill)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(SettingsPalette.cardBorder.opacity(0.8), lineWidth: 0.75)
                                )
                            Circle()
                                .fill(statusDotColor)
                                .frame(width: 7, height: 7)
                                .overlay {
                                    Circle().strokeBorder(SettingsPalette.canvas, lineWidth: 1.4)
                                }
                                .offset(x: 2, y: 2)
                        }
                        .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: cleanLabel(server.displayName))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(MonitorColor.text)
                                .lineLimit(1)
                                .help(Text(verbatim: cleanLabel(server.displayName)))
                            Text(verbatim: secondaryMetaLine)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(MonitorColor.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(Text(verbatim: secondaryMetaLine))
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text("编辑服务器配置…"))
                if routeSource.state != .hidden {
                    RouteBadgeView(source: routeSource, destination: cleanLabel(server.displayName))
                        .padding(.leading, 38)
                }
            }
            .padding(.vertical, 6)
            connectionStatus
            metric("CPU", value: cpuPercent, warning: cpuWarn, width: FleetServerTable.cpuWidth)
            metric("内存", value: memPercent, warning: memWarn, width: FleetServerTable.memoryWidth)
            inlineActionCluster
        }
        .padding(.horizontal, FleetServerTable.sidePadding)
        .frame(minHeight: 54)
        .background(hovered ? SettingsPalette.hover : .clear)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .contextMenu { rowContextMenu }
    }

    private var connectionStatus: some View {
        let lang = AppLanguageStore.shared
        let label = upgrading ? lang.tr("正在升级协议…")
            : anomalyPillText ?? lang.tr(state.connecting ? "连接中…" : (online ? "监控中" : "未监控"))
        return HStack(spacing: 5) {
            Circle().fill(statusDotColor).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(verbatim: label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(anomalyPillText == nil ? MonitorColor.secondary : MonitorColor.copper)
                .lineLimit(1)
                .help(Text(verbatim: label))
        }
        .frame(width: FleetServerTable.statusWidth, alignment: .leading)
    }

    private func metric(_ label: LocalizedStringKey, value: Double?, warning: Bool, width: CGFloat) -> some View {
        let percent = online ? value.flatMap { $0.isFinite ? min(100, max(0, $0)) : nil } : nil
        let display = percent.map { "\(Int($0.rounded()))%" } ?? "—"
        return Text(verbatim: display)
            .font(.system(size: 12, weight: warning ? .semibold : .regular, design: .monospaced))
            .foregroundStyle(percent != nil && warning ? MonitorColor.copper : MonitorColor.secondary)
            .frame(width: width, alignment: .trailing)
            .accessibilityLabel(Text(label))
            .accessibilityValue(Text(verbatim: display))
    }

    private var inlineActionCluster: some View {
        HStack(spacing: 3) {
            Button { _ = model.workbenchRouter.ensureWindow(selecting: server.id, focus: true) } label: {
                Text("终端").lineLimit(1)
            }
            .buttonStyle(SettingsNeutralButtonStyle(compact: true))
            .help(Text("打开交互式终端与监控"))
            .disabled(model.isUpdatingServers || model.isShuttingDown)

            SettingsInlineIconButton(symbol: "folder", tint: MonitorColor.secondary, help: "打开 SFTP 文件管理") {
                model.openSFTP(for: server.id)
            }
            .disabled(model.isUpdatingServers || model.isShuttingDown)

            Menu {
                rowContextMenu
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 14))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(Text("更多操作"))
            .accessibilityLabel(Text("更多操作"))
        }
        .frame(width: FleetServerTable.actionsWidth, alignment: .trailing)
    }

    @ViewBuilder
    private var rowContextMenu: some View {
        Button("编辑服务器配置…") { onEdit() }
        let running = state.isMonitoring || state.connecting
        Button(running ? "断开监控连接" : "开始实时监控") {
            if running { model.stop(server.id) } else { model.start(server.id) }
        }.disabled(model.isDemo || model.isUpdatingServers || model.isShuttingDown)
        Button("打开交互式终端") {
            _ = model.workbenchRouter.ensureWindow(selecting: server.id, focus: true)
        }.disabled(model.isUpdatingServers || model.isShuttingDown)
        Button("打开 SFTP 文件管理") { model.openSFTP(for: server.id) }.disabled(model.isUpdatingServers || model.isShuttingDown)
        if (canOfferDirectUpgrade || upgrading), let peerID = server.peerNodeID {
            Button(upgrading ? "正在升级协议…" : "升级直连") {
                Task { _ = await model.performPeerDirectUpgrade(nodeID: peerID) }
            }
            .disabled(upgrading)
        }
        Button(starred ? "取消侧边栏置顶" : "置顶到侧边栏") {
            model.updateDockPreferences { if starred { $0.favorites.remove(server.id) } else { $0.favorites.insert(server.id) } }
        }
        Divider()
        if !isPeerSelf {
            Button("管理受信任主机指纹…") { onOpenTrustList() }.disabled(model.isDemo || model.isUpdatingServers || model.isShuttingDown)
            Button("清除已保存凭据…", role: .destructive) { onRequestForgetCredentials() }.disabled(model.isDemo || model.isUpdatingServers || model.isShuttingDown)
            Divider()
        }
        Button("删除此服务器…", role: .destructive) { onRequestDelete() }.disabled(model.isUpdatingServers || model.isShuttingDown)
    }
}
