import SwiftUI
import AppKit
import SSHMonCore

private enum ConnectionInput { case host, port, timeout, username, privateKey, password }
private enum ConnectionSaveFeedback: Equatable { case idle, saving(UUID), saved(UUID) }
private enum RouteSelection: Hashable {
    case direct
    case jump(UUID)
    case meshPeer(String)
}
private enum FleetFilter: Hashable {
    case all, online, attention, offline
}
private enum ConnectionSubTab: Hashable {
    case auth, security
}
private enum InspectorTab: Hashable {
    case connection, panel, security
}

fileprivate struct DemoServerProfile {
    let online: Bool
    let cpu: Double?
    let memory: Double?
    let disk: Double?
    let osSummary: String
    let endpoint: String

    static func resolve(for server: ServerDefinition, demoMaximum: Bool) -> DemoServerProfile? {
        guard server.host == "demo.invalid" else { return nil }
        let scale: (Double) -> Double = { demoMaximum ? 100 : $0 }
        switch server.name {
        case "production-01":
            return DemoServerProfile(online: true, cpu: scale(24), memory: scale(38), disk: scale(62), osSummary: "Ubuntu 24.04", endpoint: "deploy@10.24.0.11:22")
        case "production-02":
            return DemoServerProfile(online: true, cpu: scale(18), memory: scale(44), disk: scale(51), osSummary: "Debian 12", endpoint: "deploy@47.93.118.20:22")
        case "mysql-01":
            return DemoServerProfile(online: true, cpu: scale(89), memory: scale(78), disk: scale(68), osSummary: "Rocky 9.4", endpoint: "dba@10.24.0.30:22")
        case "cache-01":
            return DemoServerProfile(online: true, cpu: scale(6), memory: scale(29), disk: scale(19), osSummary: "Alpine 3.20", endpoint: "redis-prod-host:22")
        case "worker-01":
            return DemoServerProfile(online: false, cpu: nil, memory: nil, disk: nil, osSummary: "Ubuntu 24.04", endpoint: "root@10.88.1.9:22")
        case "staging":
            return DemoServerProfile(online: true, cpu: scale(91), memory: scale(82), disk: scale(74), osSummary: "Ubuntu 22.04", endpoint: "ubuntu@192.168.31.88:22")
        default:
            return DemoServerProfile(online: true, cpu: scale(24), memory: scale(38), disk: scale(62), osSummary: "Ubuntu 24.04", endpoint: "deploy@demo.invalid:22")
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @State private var draft: ServerDefinition
    @State private var validation: String?
    @State private var confirmForgetCredentials = false
    @State private var confirmResetHostTrust = false
    @State private var pendingForgetServer: ServerDefinition?
    @State private var pendingTrustResetServer: ServerDefinition?
    @State private var password = ""
    @State private var rememberPassword = false
    @State private var serverQuery = ""
    @State private var fleetFilter: FleetFilter = .all
    @State private var inspectorVisible = true
    @State private var connectionSubTab: ConnectionSubTab = .auth
    @State private var invalidInput: ConnectionInput?
    @State private var saveFeedback: ConnectionSaveFeedback = .idle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel) {
        self.model = model
        if let existing = model.selectedServer {
            _draft = State(initialValue: existing)
        } else {
            var fresh = ServerDefinition(authentication: .password, usesSSHConfig: false)
            if let peerID = model.pendingPeerNodeIDForNewServer {
                fresh.peerNodeID = peerID
                fresh.isPeerSelfHost = false
                fresh.usesSSHConfig = false
            }
            _draft = State(initialValue: fresh)
        }
    }

    private var editingExisting: Bool { model.selectedServer != nil }
    private var busy: Bool { model.connecting || model.isShuttingDown || model.isManagingCredentials }

    private func isServerOnline(_ server: ServerDefinition) -> Bool {
        let state = model.states[server.id]
        if state?.isMonitoring == true { return true }
        if model.isDemo, state?.snapshot == nil, state?.connecting != true, state?.hostKeyChanged != true,
           let demo = DemoServerProfile.resolve(for: server, demoMaximum: model.demoMaximum) {
            return demo.online
        }
        return false
    }

    private func isServerAttention(_ server: ServerDefinition) -> Bool {
        let state = model.states[server.id]
        return state?.hostKeyChanged == true || !(state?.alertMessage.isEmpty ?? true)
    }

    private func isServerOffline(_ server: ServerDefinition) -> Bool {
        !isServerOnline(server) && model.states[server.id]?.connecting != true
    }

    private var onlineCount: Int { model.servers.filter { isServerOnline($0) }.count }
    private var attentionCount: Int { model.servers.filter { isServerAttention($0) }.count }
    private var offlineCount: Int { model.servers.filter { isServerOffline($0) }.count }

    private var isSelectedServerOnline: Bool {
        if model.isMonitoring { return true }
        if let selected = model.selectedServer { return isServerOnline(selected) }
        return false
    }

    private var preparedDraft: ServerDefinition {
        var value = draft
        value.host = value.host.trimmingCharacters(in: .whitespacesAndNewlines)
        value.username = value.username.trimmingCharacters(in: .whitespacesAndNewlines)
        return value
    }

    private var isDraftDirty: Bool {
        if !password.isEmpty { return true }
        guard let selected = model.selectedServer else { return false }
        return preparedDraft != selected
    }

    private var activeInspectorTab: InspectorTab {
        guard editingExisting else { return .connection }
        if model.settingsRoute == .hostPanel { return .panel }
        return connectionSubTab == .security ? .security : .connection
    }

    private var inspectorTabBinding: Binding<InspectorTab> {
        Binding(
            get: { activeInspectorTab },
            set: { next in
                switch next {
                case .connection:
                    connectionSubTab = .auth
                    model.settingsRoute = .connection
                case .panel:
                    model.settingsRoute = .hostPanel
                case .security:
                    connectionSubTab = .security
                    model.settingsRoute = .connection
                }
            }
        )
    }

    private var filteredServers: [ServerDefinition] {
        model.servers.filter { server in
            let matchesFilter: Bool
            switch fleetFilter {
            case .all: matchesFilter = true
            case .online: matchesFilter = isServerOnline(server)
            case .attention: matchesFilter = isServerAttention(server)
            case .offline: matchesFilter = isServerOffline(server)
            }
            guard matchesFilter else { return false }
            let trimmedQuery = serverQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedQuery.isEmpty else { return true }
            if server.displayName.localizedCaseInsensitiveContains(trimmedQuery)
                || server.host.localizedCaseInsensitiveContains(trimmedQuery)
                || server.username.localizedCaseInsensitiveContains(trimmedQuery) {
                return true
            }
            if let jump = model.jumpChannel(for: server),
               jump.displayName.localizedCaseInsensitiveContains(trimmedQuery) || jump.host.localizedCaseInsensitiveContains(trimmedQuery) {
                return true
            }
            if let peerID = server.peerNodeID {
                let peerName = model.meshController.peer(for: peerID)?.node.displayName ?? peerID
                if peerName.localizedCaseInsensitiveContains(trimmedQuery) { return true }
            }
            if let os = model.states[server.id]?.snapshot?.host?.operatingSystem,
               os.localizedCaseInsensitiveContains(trimmedQuery) {
                return true
            }
            if model.isDemo, let demo = DemoServerProfile.resolve(for: server, demoMaximum: model.demoMaximum),
               demo.osSummary.localizedCaseInsensitiveContains(trimmedQuery) || demo.endpoint.localizedCaseInsensitiveContains(trimmedQuery) {
                return true
            }
            return false
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(SettingsPalette.divider).frame(width: 1)
            Group {
                if model.settingsRoute == .mesh {
                    MeshNetworkView(model: model, mesh: model.meshController)
                } else if model.settingsRoute == .channels {
                    SSHJumpChannelsView(model: model)
                } else if model.settingsRoute == .global {
                    GlobalSettingsView(model: model)
                } else {
                    fleetMasterInspectorConsole
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(SettingsPalette.canvas)
        }
        .frame(minWidth: 940, minHeight: 620)
        .foregroundStyle(MonitorColor.text)
        .tint(MonitorColor.mint)
        .onAppear {
            loadDraft()
            if model.pendingPeerNodeIDForNewServer != nil || model.settingsRoute == .hostPanel {
                inspectorVisible = true
            }
        }
        .onChange(of: model.selectedID) { _, _ in
            inspectorVisible = true
            loadDraft()
        }
        .onChange(of: model.pendingPeerNodeIDForNewServer) { _, peerID in
            if peerID != nil {
                inspectorVisible = true
                connectionSubTab = .auth
                if model.selectedServer == nil { loadDraft() }
            }
        }
        .onChange(of: draft.authentication) { _, _ in clearPassword() }
        .onChange(of: draft.host) { _, _ in clearPassword() }
        .onChange(of: draft.username) { _, _ in clearPassword() }
        .onChange(of: draft.port) { _, _ in clearPassword() }
        .onChange(of: draft.jumpChannelID) { _, value in
            clearPassword()
            if value != nil { draft.usesSSHConfig = false }
        }
        .onChange(of: draft.peerNodeID) { _, value in
            clearPassword()
            if value != nil { draft.usesSSHConfig = false }
        }
        .onChange(of: draft) { _, _ in
            validation = nil; invalidInput = nil
            if case .saved = saveFeedback, preparedDraft != model.selectedServer { saveFeedback = .idle }
        }
        .onChange(of: password) { _, value in
            if invalidInput == .password { validation = nil; invalidInput = nil }
            if !value.isEmpty, case .saved = saveFeedback { saveFeedback = .idle }
        }
        .onChange(of: model.isUpdatingServers) { _, updating in
            guard !updating, case .saving(let id) = saveFeedback else { return }
            if let server = model.selectedServer, server.id == id, server == preparedDraft {
                draft = server; saveFeedback = .saved(id)
            } else { saveFeedback = .idle }
        }
        .onChange(of: model.settingsRoute) { _, newRoute in
            clearPassword()
            if newRoute == .hostPanel {
                inspectorVisible = true
            }
        }
        .task(id: saveFeedback) {
            guard case .saved = saveFeedback else { return }
            do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
            saveFeedback = .idle
        }
        .onDisappear { clearPassword() }
        .alert("清除此连接保存的凭据？", isPresented: $confirmForgetCredentials) {
            Button("取消", role: .cancel) { pendingForgetServer = nil }
            Button("清除", role: .destructive) {
                let target = pendingForgetServer ?? draft
                pendingForgetServer = nil
                model.forgetCredentials?(target)
            }
        } message: {
            Text("将断开此连接并删除 App 为它保存的钥匙串凭据。下次连接需要重新认证。")
        }
        .alert("清除旧主机指纹并重新核对？", isPresented: $confirmResetHostTrust) {
            Button("取消", role: .cancel) { pendingTrustResetServer = nil }
            Button("清除旧指纹", role: .destructive) {
                let target = pendingTrustResetServer ?? draft
                pendingTrustResetServer = nil
                model.resetHostTrust(for: target)
            }
        } message: {
            Text("仅在你确认服务器已重装系统或正常更换了 SSH 主机密钥时执行。清除后下次连接会弹出新 SHA256 指纹供你核对确认。")
        }
    }

    // MARK: - Column 1: Clean Fixed 6-Item Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 44pt traffic-light aligned top clearance header
            HStack(spacing: 6) {
                Spacer(minLength: 76)
                Text(model.isDemo ? "SSH Mon · DEMO" : "SSH Mon")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(model.isDemo ? MonitorColor.copper : MonitorColor.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(SettingsPalette.subtleFill, in: Capsule())
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 12)
            .frame(height: SettingsMetrics.toolbarHeight)
            .overlay(alignment: .bottom) {
                Rectangle().fill(SettingsPalette.divider).frame(height: 1)
            }

            // Section 1: Infrastructure
            SettingsSidebarSectionHeader("基础设施")
            VStack(alignment: .leading, spacing: 2) {
                let fleetActive = model.settingsRoute == .connection || model.settingsRoute == .hostPanel
                SettingsSidebarButton(selected: fleetActive, action: {
                    connectionSubTab = .auth
                    if let targetID = model.selectedID ?? model.servers.first?.id {
                        model.selectServer(targetID)
                    } else {
                        model.settingsRoute = .connection
                    }
                }) {
                    HStack(spacing: 6) {
                        SettingsNavIcon(symbol: "server.rack", tint: MonitorColor.mint, active: fleetActive, size: 20)
                        Text("服务器集群")
                            .font(.system(size: 12, weight: fleetActive ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.92)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        SettingsTagPill(
                            text: "\(onlineCount)/\(model.servers.count)",
                            tint: onlineCount > 0 ? MonitorColor.mint : MonitorColor.secondary
                        )
                    }
                }

                let meshActive = model.settingsRoute == .mesh
                SettingsSidebarButton(selected: meshActive, action: { model.settingsRoute = .mesh }) {
                    HStack(spacing: 6) {
                        SettingsNavIcon(symbol: "network.badge.shield.half.filled", tint: MonitorColor.mint, active: meshActive, size: 20)
                        Text("组网与设备中心")
                            .font(.system(size: 12, weight: meshActive ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.92)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if model.meshController.status.loggedIn {
                            let onlinePeers = model.meshController.onlinePeerCount
                            SettingsTagPill(
                                text: onlinePeers > 0 ? "\(onlinePeers) 在线" : "已登录",
                                tint: MonitorColor.mint
                            )
                        }
                    }
                }

                let channelsActive = model.settingsRoute == .channels
                SettingsSidebarButton(selected: channelsActive, action: { model.settingsRoute = .channels }) {
                    HStack(spacing: 6) {
                        SettingsNavIcon(symbol: "point.3.connected.trianglepath.dotted", tint: MonitorColor.blue, active: channelsActive, size: 20)
                        Text("SSH 跳板通道")
                            .font(.system(size: 12, weight: channelsActive ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.92)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if !model.jumpChannels.isEmpty {
                            SettingsTagPill(text: "\(model.jumpChannels.count)", tint: MonitorColor.secondary)
                        }
                    }
                }
            }
            .padding(.horizontal, 8)

            // Section 2: Workspace & Policies
            SettingsSidebarSectionHeader("工作台与策略")
            VStack(alignment: .leading, spacing: 2) {
                let workspaceActive = model.settingsRoute == .global && (model.globalSettingsPage == .panels || model.globalSettingsPage == .strip)
                SettingsSidebarButton(selected: workspaceActive, action: {
                    model.showGlobalSettings(page: model.globalSettingsPage == .strip ? .strip : .panels)
                }) {
                    HStack(spacing: 6) {
                        SettingsNavIcon(symbol: "macwindow.on.rectangle", tint: MonitorColor.mint, active: workspaceActive, size: 20)
                        Text("监控坞与面板")
                            .font(.system(size: 12, weight: workspaceActive ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.92)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                let alertsActive = model.settingsRoute == .global && model.globalSettingsPage == .monitoring
                SettingsSidebarButton(selected: alertsActive, action: {
                    model.showGlobalSettings(page: .monitoring)
                }) {
                    HStack(spacing: 6) {
                        SettingsNavIcon(symbol: "bell.badge", tint: MonitorColor.copper, active: alertsActive, size: 20)
                        Text("告警与历史")
                            .font(.system(size: 12, weight: alertsActive ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.92)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if attentionCount > 0 {
                            SettingsTagPill(text: "\(attentionCount)", tint: MonitorColor.copper)
                        }
                    }
                }

                let systemActive = model.settingsRoute == .global && model.globalSettingsPage == .watch
                SettingsSidebarButton(selected: systemActive, action: {
                    model.showGlobalSettings(page: .watch)
                }) {
                    HStack(spacing: 6) {
                        SettingsNavIcon(symbol: "applewatch.radiowaves.left.and.right", tint: MonitorColor.blue, active: systemActive, size: 20)
                        Text("系统与跨端")
                            .font(.system(size: 12, weight: systemActive ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.92)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if model.watchBridge.enabled {
                            SettingsTagPill(text: "LAN", tint: MonitorColor.mint)
                        }
                    }
                }
            }
            .padding(.horizontal, 8)

            Spacer(minLength: 12)

            // Quiet non-interactive daemon status footer (48pt aligned)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(model.isDemo ? MonitorColor.copper : MonitorColor.mint)
                        .frame(width: 6, height: 6)
                    Text(model.isDemo ? "演示环境 · 样例集群" : "OpenSSH 复用池就绪")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(MonitorColor.text.opacity(0.9))
                        .lineLimit(1)
                }
                Text("钥匙串保护 · 快捷键 ⌥⌘M")
                    .font(.system(size: 10))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 48, maxHeight: 48, alignment: .leading)
            .overlay(alignment: .top) {
                Rectangle().fill(SettingsPalette.divider).frame(height: 1)
            }
            .accessibilityElement(children: .combine)
        }
        .frame(width: SettingsMetrics.sidebarWidth)
        .background(SettingsPalette.sidebar.ignoresSafeArea())
        .disabled(model.isUpdatingServers || model.isShuttingDown)
    }

    // MARK: - Column 2 & 3: Server Fleet Master-Inspector Console

    private var fleetMasterInspectorConsole: some View {
        HStack(spacing: 0) {
            fleetMasterColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(SettingsPalette.canvas)

            if inspectorVisible {
                Rectangle().fill(SettingsPalette.divider).frame(width: 1)
                serverInspectorColumn
                    .frame(width: SettingsMetrics.inspectorWidth)
                    .frame(maxHeight: .infinity)
                    .background(SettingsPalette.inspector)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: inspectorVisible)
    }

    private var fleetMasterColumn: some View {
        VStack(spacing: 0) {
            SettingsUnifiedToolbar(title: "服务器集群", trailing: {
                HStack(spacing: 8) {
                    SettingsSearchInput(text: $serverQuery, placeholder: "搜索主机、IP 或通道")
                        .frame(minWidth: 136, idealWidth: 196, maxWidth: 196)

                    Button(action: addServer) {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .bold))
                            Text("添加")
                        }
                    }
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .fixedSize()
                    .keyboardShortcut("n", modifiers: .command)
                    .disabled(model.isUpdatingServers || model.isShuttingDown)
                    .help("添加新服务器（⌘N）")

                    SettingsIconActionButton(
                        symbol: "sidebar.right",
                        helpText: "显示/隐藏检视器（⌘I）",
                        active: inspectorVisible
                    ) {
                        inspectorVisible.toggle()
                    }
                    .keyboardShortcut("i", modifiers: .command)
                }
            })

            // Sub-toolbar filter bar
            HStack(spacing: 6) {
                SettingsFilterChip(title: "全部 \(model.servers.count)", active: fleetFilter == .all) {
                    fleetFilter = .all
                }
                SettingsFilterChip(title: "监控中 \(onlineCount)", active: fleetFilter == .online, dotColor: MonitorColor.mint) {
                    fleetFilter = .online
                }
                SettingsFilterChip(title: "需关注 \(attentionCount)", active: fleetFilter == .attention, dotColor: MonitorColor.copper) {
                    fleetFilter = .attention
                }
                SettingsFilterChip(title: "未连接 \(offlineCount)", active: fleetFilter == .offline) {
                    fleetFilter = .offline
                }

                Spacer(minLength: 6)

                if !model.detachedHostIDs.isEmpty {
                    Button {
                        model.collectPanels()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "rectangle.compress.vertical")
                                .font(.system(size: 10, weight: .medium))
                            Text("收纳独立浮窗 (\(model.detachedHostIDs.count))")
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(MonitorColor.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(SettingsPalette.subtleFill, in: Capsule())
                        .overlay { Capsule().strokeBorder(SettingsPalette.divider, lineWidth: 1) }
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("将全部桌面独立浮窗收纳回监控坞")
                }
            }
            .padding(.horizontal, 13)
            .padding(.top, 11)
            .padding(.bottom, 8)

            // Scrollable Fleet Card & Host-Key Callout
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if model.servers.isEmpty {
                        emptyFleetCard
                    } else if filteredServers.isEmpty {
                        filteredEmptyCard
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(filteredServers.enumerated()), id: \.element.id) { index, server in
                                if let state = model.states[server.id] {
                                    FleetServerRowView(
                                        model: model,
                                        state: state,
                                        server: server,
                                        selected: editingExisting && model.selectedID == server.id,
                                        onSelect: { selectFleetServer(server.id) },
                                        onRequestResetTrust: {
                                            selectFleetServer(server.id)
                                            pendingTrustResetServer = server
                                            confirmResetHostTrust = true
                                        },
                                        onRequestForgetCredentials: {
                                            selectFleetServer(server.id)
                                            pendingForgetServer = server
                                            confirmForgetCredentials = true
                                        }
                                    )
                                }
                                if index < filteredServers.count - 1 {
                                    Rectangle()
                                        .fill(SettingsPalette.divider)
                                        .frame(height: 1)
                                        .padding(.leading, 26)
                                        .padding(.trailing, 8)
                                }
                            }
                        }
                        .padding(3)
                        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                        }
                    }

                    if let flaggedServer = model.servers.first(where: { model.states[$0.id]?.hostKeyChanged == true }) {
                        hostKeyAttentionBanner(for: flaggedServer)
                    }
                }
                .padding(.horizontal, 13)
                .padding(.top, 4)
                .padding(.bottom, 16)
            }

            // Quiet 48pt bottom hint strip
            HStack(spacing: 8) {
                Text("⏎ 检视配置 · 右键更多运维操作")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("与桌面监控坞共享同一采集连接")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 13)
            .frame(height: 48)
            .background(SettingsPalette.toolbar)
            .overlay(alignment: .top) {
                Rectangle().fill(SettingsPalette.divider).frame(height: 1)
            }
        }
    }

    private var emptyFleetCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                SettingsNavIcon(symbol: "server.rack", tint: MonitorColor.mint, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text("尚未添加任何服务器")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("通过系统标准 OpenSSH 或组网通道只读采集实时指标，远端服务器零 Agent 侵入。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(MonitorColor.secondary)
                }
            }
            Button(action: addServer) {
                Label("添加第一台服务器", systemImage: "plus")
            }
            .buttonStyle(SettingsPrimaryButtonStyle())
            .fixedSize()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
        }
    }

    private var filteredEmptyCard: some View {
        HStack(spacing: 12) {
            SettingsNavIcon(symbol: "magnifyingglass", tint: MonitorColor.secondary, size: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text("没有匹配的服务器")
                    .font(.system(size: 13, weight: .medium))
                Text("请尝试调整筛选胶囊或搜索主机名、IP 与通道名称。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MonitorColor.secondary)
            }
            Spacer(minLength: 8)
            Button("重置筛选") {
                serverQuery = ""
                fleetFilter = .all
            }
            .controlSize(.small)
            .fixedSize()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
        }
    }

    private func hostKeyAttentionBanner(for server: ServerDefinition) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(MonitorColor.copper)
            Text("\(cleanLabel(server.displayName)) 远端指纹已变化，已暂停自动重连以防中间人风险")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(MonitorColor.text.opacity(0.92))
                .lineLimit(2)
            Spacer(minLength: 8)
            Button {
                connectionSubTab = .auth
                selectFleetServer(server.id)
            } label: {
                Text("核对新指纹 →")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.copper)
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(MonitorColor.copper.opacity(0.09), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(MonitorColor.copper.opacity(0.26), lineWidth: 1)
        }
    }

    private func selectFleetServer(_ id: UUID) {
        inspectorVisible = true
        model.selectServer(id)
    }

    // MARK: - Column 3: Trailing Contextual Inspector

    private var serverInspectorColumn: some View {
        VStack(spacing: 0) {
            inspectorHeader

            if editingExisting {
                SettingsSegmentedBar(
                    options: [
                        (label: "连接与认证", value: InspectorTab.connection),
                        (label: "单机面板", value: InspectorTab.panel),
                        (label: "安全与诊断", value: InspectorTab.security)
                    ],
                    selection: inspectorTabBinding
                )
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 6)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch activeInspectorTab {
                    case .connection:
                        inspectorConnectionTab
                    case .panel:
                        inspectorPanelTab
                    case .security:
                        inspectorSecurityTab
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, editingExisting ? 6 : 12)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }

            inspectorStickyFooter
        }
    }

    private var inspectorHeader: some View {
        HStack(spacing: 8) {
            Text(editingExisting ? cleanLabel(model.selectedServer?.displayName ?? draft.displayName) : "新建服务器")
                .font(.system(size: 13.5, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(editingExisting ? (model.selectedServer?.displayName ?? draft.displayName) : "新建服务器")

            if editingExisting {
                SettingsConnectionBadge(connected: isSelectedServerOnline, connecting: model.connecting)
            } else {
                SettingsTagPill(text: draft.peerNodeID != nil ? "组网草稿" : "新建草稿", tint: MonitorColor.mint)
            }

            Spacer(minLength: 4)

            if editingExisting {
                Menu {
                    Button("独立显示悬浮面板") {
                        if let id = model.selectedID { model.showPanel(for: id) }
                    }
                    Button("重置面板位置") {
                        model.resetPosition?()
                    }
                    Divider()
                    Button("删除此服务器", role: .destructive) {
                        model.delete(server: draft)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MonitorColor.secondary)
                        .frame(width: 26, height: 25)
                        .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(SettingsPalette.divider, lineWidth: 1)
                        }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(busy)
                .accessibilityLabel("服务器更多操作")
                .help("更多操作")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: SettingsMetrics.toolbarHeight)
        .background(SettingsPalette.toolbar)
        .overlay(alignment: .bottom) {
            Rectangle().fill(SettingsPalette.divider).frame(height: 1)
        }
    }

    // MARK: - Inspector Tabs

    @ViewBuilder
    private var hostKeyChangedInspectorCard: some View {
        if editingExisting && model.hostKeyChanged && !(draft.isPeerSelfHost && draft.peerNodeID != nil) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MonitorColor.copper)
                    Text("主机密钥已变化（安全拦截）")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MonitorColor.copper)
                    Spacer(minLength: 4)
                    SettingsTagPill(text: "需核对", tint: MonitorColor.copper)
                }
                Text("远端 SSH 指纹与历史记录不一致。确认重装无误后，请清除旧指纹并重连核对新 SHA256 指纹。")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer(minLength: 0)
                    Button("清除旧指纹并重新核对…", role: .destructive) {
                        pendingTrustResetServer = draft
                        confirmResetHostTrust = true
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(busy)
                }
            }
            .padding(12)
            .background(MonitorColor.copper.opacity(0.09), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(MonitorColor.copper.opacity(0.26), lineWidth: 1)
            }
        }
    }

    private var inspectorConnectionTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            hostKeyChangedInspectorCard

            if draft.isPeerSelfHost, let peerID = draft.peerNodeID {
                inspectorPeerSelfSection(peerID: peerID)
            } else {
                inspectorNetworkRouteGroup
                inspectorAuthenticationGroup
            }

            inspectorSessionRecoveryGroup

            if !model.credentialMessage.isEmpty {
                SettingsCallout(text: model.credentialMessage, icon: "key.fill", tint: MonitorColor.mint)
            }

            if !model.diagnostic.isEmpty {
                SettingsDiagnosticView(title: model.connectionMessage, detail: model.diagnostic)
            }
        }
    }

    private func inspectorPeerSelfSection(peerID: String) -> some View {
        let peerStatus = model.meshController.peer(for: peerID)
        let peerLabel = peerStatus?.node.displayName ?? peerID

        return SettingsInspectorGroup("组网本机直连配置", badge: "免 sshd") {
            SettingsCallout(
                text: "通过 SSH Mon 加密 QUIC 通道直连对端电脑本机，无需开启系统 sshd 或配置 SSH 密码。",
                icon: "network.badge.shield.half.filled",
                tint: MonitorColor.mint
            )

            SettingsInspectorRow("绑定节点", subtitle: peerStatus.map { MeshDaemonController.linkBadgeText(for: $0) } ?? peerID) {
                HStack(spacing: 6) {
                    SettingsTagPill(
                        text: peerStatus?.node.online == true ? "\(cleanLabel(peerLabel)) · 在线" : cleanLabel(peerLabel),
                        tint: peerStatus?.node.online == true ? MonitorColor.mint : MonitorColor.secondary
                    )
                    Button("组网…") { model.settingsRoute = .mesh }
                        .controlSize(.small)
                        .fixedSize()
                }
            }

            SettingsCardDivider()

            SettingsInspectorRow("显示名称") {
                SettingsTextInput(title: "例如：办公室 Mac mini", text: $draft.name)
                    .frame(width: 192)
            }
        }
    }

    private var routeSelection: Binding<RouteSelection> {
        Binding(
            get: {
                if let jumpID = draft.jumpChannelID { return .jump(jumpID) }
                if let peerID = draft.peerNodeID { return .meshPeer(peerID) }
                return .direct
            },
            set: { selection in
                switch selection {
                case .direct:
                    draft.jumpChannelID = nil
                    draft.peerNodeID = nil
                    draft.isPeerSelfHost = false
                case .jump(let jumpID):
                    draft.jumpChannelID = jumpID
                    draft.peerNodeID = nil
                    draft.isPeerSelfHost = false
                    draft.usesSSHConfig = false
                case .meshPeer(let peerID):
                    draft.jumpChannelID = nil
                    draft.peerNodeID = peerID
                    draft.isPeerSelfHost = false
                    draft.usesSSHConfig = false
                }
            }
        )
    }

    private var eligibleMeshPeers: [MeshPeerRuntimeStatus] {
        model.meshController.status.peers.filter {
            $0.node.canActAsSubnetEntry || $0.node.id == draft.peerNodeID
        }
    }

    private var routeBadgeText: String {
        if draft.peerNodeID != nil { return "组网入口" }
        if draft.jumpChannelID != nil { return "SSH 跳板" }
        return draft.usesSSHConfig ? "SSH Config" : "直连"
    }

    private var inspectorNetworkRouteGroup: some View {
        SettingsInspectorGroup("网络路由与目标端点", badge: routeBadgeText) {
            SettingsInspectorRow("访问通道") {
                Picker("服务器访问通道", selection: routeSelection) {
                    Text("直接连接").tag(RouteSelection.direct)
                    if !model.jumpChannels.isEmpty {
                        Divider()
                        ForEach(model.jumpChannels) { channel in
                            Text("跳板 · \(cleanLabel(channel.displayName))").tag(RouteSelection.jump(channel.id))
                        }
                    }
                    if let missingJump = draft.jumpChannelID, !model.jumpChannels.contains(where: { $0.id == missingJump }) {
                        Text("跳板不可用（请重选）").tag(RouteSelection.jump(missingJump))
                    }
                    if !eligibleMeshPeers.isEmpty {
                        Divider()
                        ForEach(eligibleMeshPeers) { peer in
                            let stateNote = peer.node.online ? "在线" : "离线"
                            Text("组网 · \(cleanLabel(peer.node.displayName)) (\(stateNote))")
                                .tag(RouteSelection.meshPeer(peer.node.id))
                        }
                    }
                    if let missingPeer = draft.peerNodeID, !eligibleMeshPeers.contains(where: { $0.node.id == missingPeer }) {
                        Text("组网 · \(missingPeer)").tag(RouteSelection.meshPeer(missingPeer))
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 192)
            }

            if let jumpID = draft.jumpChannelID {
                if let jump = model.jumpChannels.first(where: { $0.id == jumpID }) {
                    routeChainBanner(
                        hopName: cleanLabel(jump.displayName),
                        tint: MonitorColor.blue,
                        manageTitle: "跳板…"
                    ) {
                        model.settingsRoute = .channels
                    }
                } else {
                    SettingsCallout(
                        text: "所选跳板通道已不存在，请重选有效通道或改回直接连接。",
                        icon: "exclamationmark.triangle.fill",
                        tint: MonitorColor.copper
                    )
                }
            } else if let peerID = draft.peerNodeID {
                if let peer = model.meshController.peer(for: peerID) {
                    routeChainBanner(
                        hopName: cleanLabel(peer.node.displayName),
                        tint: MonitorColor.mint,
                        manageTitle: "组网…"
                    ) {
                        model.settingsRoute = .mesh
                    }
                } else {
                    SettingsCallout(
                        text: "绑定的组网节点（\(peerID)）暂未在线，连接时将通过本地守护进程安全校验。",
                        icon: "network.badge.shield.half.filled",
                        tint: MonitorColor.copper
                    )
                }
            } else {
                SettingsCardDivider()
                SettingsInspectorRow("复用 ~/.ssh/config", subtitle: "自动匹配 Host 别名与端口") {
                    HStack(spacing: 6) {
                        Button(model.jumpChannels.isEmpty ? "新建跳板…" : "跳板…") {
                            model.settingsRoute = .channels
                        }
                        .controlSize(.mini)
                        .fixedSize()

                        Toggle("复用 ~/.ssh/config", isOn: $draft.usesSSHConfig)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
            }

            SettingsCardDivider()

            SettingsInspectorRow("显示名称") {
                SettingsTextInput(title: "选填，如 prod-01", text: $draft.name)
                    .frame(width: 192)
            }

            SettingsCardDivider()

            let isAliasMode = draft.usesSSHConfig && draft.jumpChannelID == nil && draft.peerNodeID == nil
            SettingsInspectorRow(isAliasMode ? "Host / 端口" : "内网地址 / 端口") {
                HStack(spacing: 6) {
                    SettingsTextInput(
                        title: isAliasMode ? "SSH Host 别名" : "IP 或域名",
                        text: $draft.host,
                        monospaced: true,
                        invalid: invalidInput == .host
                    )
                    .frame(width: 132)

                    SettingsPortInput(value: $draft.port, invalid: invalidInput == .port)
                        .frame(width: 54)
                }
            }
        }
    }

    private func routeChainBanner(hopName: String, tint: Color, manageTitle: String, action: @escaping () -> Void) -> some View {
        let targetText = draft.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "目标内网"
            : "\(draft.host.trimmingCharacters(in: .whitespacesAndNewlines)):\(String(draft.port))"
        return HStack(spacing: 5) {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 10.5))
                .foregroundStyle(MonitorColor.secondary)
            Text("Mac")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
            Text("──▶")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(tint)
            Text(hopName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .lineLimit(1)
            Text("──▶")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(tint)
            Text(targetText)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(MonitorColor.text.opacity(0.9))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Button(manageTitle, action: action)
                .buttonStyle(.link)
                .font(.system(size: 10.5, weight: .medium))
                .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: SettingsMetrics.fieldRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SettingsMetrics.fieldRadius, style: .continuous)
                .strokeBorder(tint.opacity(0.24), lineWidth: 1)
        }
    }

    private var inspectorAuthenticationGroup: some View {
        let optionalInConfig = draft.usesSSHConfig && draft.jumpChannelID == nil && draft.peerNodeID == nil
        return SettingsInspectorGroup("身份认证 (OpenSSH)") {
            SettingsSegmentedBar(
                options: [
                    (label: "账号密码", value: AuthenticationMethod.password),
                    (label: "SSH 私钥", value: AuthenticationMethod.privateKey),
                    (label: "Agent", value: AuthenticationMethod.agent)
                ],
                selection: $draft.authentication
            )

            SettingsCardDivider()

            SettingsInspectorRow("登录账号") {
                SettingsTextInput(
                    title: optionalInConfig ? "留空则沿用配置" : "例如 ubuntu / root",
                    text: $draft.username,
                    monospaced: true,
                    invalid: invalidInput == .username
                )
                .frame(width: 192)
            }

            if draft.authentication == .password {
                SettingsCardDivider()

                SettingsInspectorRow("登录密码") {
                    SettingsPasswordInput(text: $password, invalid: invalidInput == .password)
                        .frame(width: 192)
                        .disabled(model.isDemo)
                }

                SettingsCardDivider()

                SettingsInspectorRow(
                    "记住密码到钥匙串",
                    subtitle: password.isEmpty
                        ? (model.hasPendingPassword ? "内存已暂存密码" : "留空时优先读取钥匙串")
                        : "认证通过后存入钥匙串"
                ) {
                    Toggle("认证成功后记住密码", isOn: $rememberPassword)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(password.isEmpty || model.isDemo)
                }
            } else if draft.authentication == .privateKey {
                SettingsCardDivider()

                SettingsInspectorRow("私钥路径") {
                    HStack(spacing: 6) {
                        SettingsTextInput(
                            title: "~/.ssh/id_ed25519",
                            text: $draft.privateKeyPath,
                            monospaced: true,
                            invalid: invalidInput == .privateKey
                        )
                        .frame(width: 130)

                        Button("选择…") { choosePrivateKey() }
                            .controlSize(.small)
                            .fixedSize()
                    }
                }

                SettingsNote(text: "原地引用私钥；加密口令首次连接时可选择存入钥匙串。", icon: "lock.shield")
            } else {
                SettingsNote(text: "自动使用当前会话 ssh-agent 密钥或 ~/.ssh/config IdentityFile。", icon: "lock.shield")
            }
        }
    }

    private var inspectorSessionRecoveryGroup: some View {
        SettingsInspectorGroup("会话恢复与握手策略") {
            SettingsInspectorRow(
                "启动 App 时自动静默恢复",
                subtitle: editingExisting ? "需人工交互时自动暂停" : "保存服务器后可启用"
            ) {
                Toggle("启动时恢复监控", isOn: Binding(
                    get: { model.selectedID.map { model.restoreHostIDs.contains($0) } ?? false },
                    set: { enabled in if let id = model.selectedID { model.setRestoreAtLaunch(hostID: id, enabled: enabled) } }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!editingExisting || model.isDemo)
            }

            SettingsCardDivider()

            SettingsInspectorRow("建连与首帧超时") {
                HStack(spacing: 6) {
                    SettingsPortInput(value: $draft.connectionTimeoutSeconds, invalid: invalidInput == .timeout, title: "超时秒数")
                        .frame(width: 58)
                    Text("秒")
                        .font(.system(size: 11.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .fixedSize()
                }
            }
        }
    }

    @ViewBuilder
    private var inspectorPanelTab: some View {
        if editingExisting {
            VStack(alignment: .leading, spacing: 12) {
                SettingsInspectorGroup("面板样式继承") {
                    SettingsInspectorRow(
                        "跟随全局默认面板样式",
                        subtitle: model.selectedPanelUsesDefaults ? "继承全局外观与模块编排" : "已启用此主机独立样式"
                    ) {
                        Toggle(
                            "使用默认面板",
                            isOn: Binding(
                                get: { model.selectedPanelUsesDefaults },
                                set: { model.setSelectedPanelUsesDefaults($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    }

                    SettingsCardDivider()

                    SettingsInspectorRow("全局面板工作台") {
                        Button("打开全局默认面板 →") {
                            model.showGlobalSettings(page: .panels)
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }
                }

                PanelPreferencesEditor(preferences: model.preferences, showPreviewStage: false) { update in
                    model.updatePreferences(update)
                }
                .disabled(model.selectedPanelUsesDefaults)
                .opacity(model.selectedPanelUsesDefaults ? 0.62 : 1)

                SettingsInspectorGroup("桌面浮窗坐标") {
                    SettingsInspectorRow("独立浮窗屏幕位置", subtitle: "更换显示器后可复位到主屏边缘") {
                        Button("重置此面板位置") {
                            model.resetPosition?()
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }
                }
            }
        }
    }

    private var inspectorSecurityTab: some View {
        let isPeerSelf = draft.isPeerSelfHost && draft.peerNodeID != nil
        return VStack(alignment: .leading, spacing: 12) {
            hostKeyChangedInspectorCard

            if !model.credentialMessage.isEmpty {
                SettingsCallout(text: model.credentialMessage, icon: "key.fill", tint: MonitorColor.mint)
            }

            if !isPeerSelf {
                SettingsInspectorGroup("钥匙串与主机指纹") {
                    SettingsInspectorRow("使用已保存的钥匙串凭据", subtitle: "临时关闭可重新输入密码") {
                        Toggle("使用已保存的凭据", isOn: $model.useSavedCredentials)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(!password.isEmpty)
                    }

                    SettingsCardDivider()

                    SettingsInspectorRow("主机指纹信任记录", subtitle: "重装系统后移除旧密钥") {
                        Button("重置信任的主机指纹…") {
                            pendingTrustResetServer = draft
                            confirmResetHostTrust = true
                        }
                        .controlSize(.small)
                        .fixedSize()
                        .disabled(model.servers.first(where: { $0.id == draft.id }) != draft || model.isShuttingDown || model.isManagingCredentials)
                    }

                    SettingsCardDivider()

                    SettingsInspectorRow("已保存凭据清理", subtitle: "断开并删除钥匙串密码/口令") {
                        Button("清除已保存凭据…", role: .destructive) {
                            pendingForgetServer = draft
                            confirmForgetCredentials = true
                        }
                        .controlSize(.small)
                        .fixedSize()
                        .disabled(model.servers.first(where: { $0.id == draft.id }) != draft || model.isShuttingDown || model.isManagingCredentials)
                    }
                }
            }

            if !model.diagnostic.isEmpty {
                SettingsDiagnosticView(title: model.connectionMessage, detail: model.diagnostic)
            } else {
                SettingsInspectorGroup("连接诊断日志") {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(MonitorColor.mint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("当前无异常连接日志")
                                .font(.system(size: 12, weight: .medium))
                            Text("SSH 握手与采集异常将自动脱敏记录于此。")
                                .font(.system(size: 11))
                                .foregroundStyle(MonitorColor.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 2)
                }
            }

            if editingExisting {
                SettingsInspectorGroup("危险操作") {
                    SettingsInspectorRow("移除服务器实例", subtitle: "同时清理关联凭据与脱敏快照") {
                        Button("删除此服务器…", role: .destructive) {
                            model.delete(server: draft)
                        }
                        .controlSize(.small)
                        .fixedSize()
                        .disabled(busy)
                    }
                }
            }
        }
    }

    // MARK: - Sticky Inspector Footer

    private var inspectorStickyFooter: some View {
        VStack(spacing: 0) {
            if let validation {
                HStack(spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(MonitorColor.copper)
                    Text(validation)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(MonitorColor.copper)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(MonitorColor.copper.opacity(0.09))
                .overlay(alignment: .top) {
                    Rectangle().fill(MonitorColor.copper.opacity(0.25)).frame(height: 1)
                }
            }

            HStack(spacing: 6) {
                inspectorStatusIndicator
                    .frame(maxWidth: .infinity, alignment: .leading)

                if model.connecting || model.isMonitoring {
                    Button(model.isMonitoring ? "断开" : "取消") {
                        model.disconnect()
                    }
                    .controlSize(.regular)
                    .fixedSize()
                }

                Button("保存") {
                    save(connect: false)
                }
                .controlSize(.regular)
                .keyboardShortcut("s", modifiers: .command)
                .fixedSize()
                .disabled(busy)

                Button(primarySaveCTATitle) {
                    save(connect: true)
                }
                .buttonStyle(SettingsPrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .fixedSize()
                .disabled(busy)
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            .background(SettingsPalette.toolbar)
            .overlay(alignment: .top) {
                Rectangle().fill(SettingsPalette.divider).frame(height: 1)
            }
        }
    }

    private var primarySaveCTATitle: String {
        if isSelectedServerOnline { return "保存并重连" }
        return editingExisting ? "保存并监控" : "添加并监控"
    }

    @ViewBuilder
    private var inspectorStatusIndicator: some View {
        HStack(spacing: 6) {
            if editingExisting && isDraftDirty {
                Circle()
                    .fill(MonitorColor.copper)
                    .frame(width: 6, height: 6)
                Text("未保存更改")
                    .foregroundStyle(MonitorColor.copper)
            } else if model.connecting {
                ProgressView().controlSize(.small)
                Text("正在建立会话…")
                    .foregroundStyle(MonitorColor.secondary)
            } else if case .saving = saveFeedback {
                ProgressView().controlSize(.small)
                Text("正在保存…")
                    .foregroundStyle(MonitorColor.secondary)
            } else if case .saved = saveFeedback {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(MonitorColor.mint)
                Text("配置已保存")
                    .foregroundStyle(MonitorColor.mint)
            } else {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(MonitorColor.mint)
                Text(editingExisting ? "钥匙串已保护" : "只读免 Agent")
                    .foregroundStyle(MonitorColor.secondary)
            }
        }
        .font(.system(size: 11, weight: .medium))
        .lineLimit(1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: saveFeedback)
    }

    // MARK: - Actions

    private func addServer() {
        clearPassword()
        serverQuery = ""
        fleetFilter = .all
        connectionSubTab = .auth
        inspectorVisible = true
        model.selectServer(nil)
        draft = ServerDefinition(authentication: .password, usesSSHConfig: false)
        validation = nil
        invalidInput = nil
        saveFeedback = .idle
    }

    private func loadDraft() {
        clearPassword()
        validation = nil
        invalidInput = nil
        switch saveFeedback { case .saving: break; default: saveFeedback = .idle }
        if let existing = model.selectedServer {
            draft = existing
        } else {
            var fresh = ServerDefinition(authentication: .password, usesSSHConfig: false)
            if let peerID = model.pendingPeerNodeIDForNewServer {
                fresh.peerNodeID = peerID
                fresh.isPeerSelfHost = false
                fresh.usesSSHConfig = false
            }
            draft = fresh
        }
    }

    private func save(connect: Bool) {
        let server = preparedDraft
        validation = server.validationMessage
        invalidInput = nil
        guard validation == nil else {
            connectionSubTab = .auth
            if model.settingsRoute == .hostPanel { model.settingsRoute = .connection }
            if (!server.isPeerSelfHost && server.host.isEmpty) || server.host.hasPrefix("-") || server.host.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "\0" }) { invalidInput = .host }
            else if !(1...65535).contains(server.port) { invalidInput = .port }
            else if !(5...300).contains(server.connectionTimeoutSeconds) { invalidInput = .timeout }
            else if (!server.usesSSHConfig || server.jumpChannelID != nil || server.peerNodeID != nil) && !server.isPeerSelfHost && server.username.isEmpty { invalidInput = .username }
            else { invalidInput = .privateKey }
            return
        }
        guard password.utf8.count <= 1_023, !password.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" }) else {
            connectionSubTab = .auth
            if model.settingsRoute == .hostPanel { model.settingsRoute = .connection }
            validation = "密码过长或包含 SSH 密码输入不支持的换行字符。"
            invalidInput = .password
            return
        }
        let submission = (!server.isPeerSelfHost && draft.authentication == .password && !password.isEmpty)
            ? PasswordSubmission(host: server.host, username: server.username, password: password, remember: rememberPassword) : nil
        clearPassword()
        saveFeedback = .saving(server.id)
        model.save(server: server, connect: connect, password: submission)
    }

    private func clearPassword() {
        password = ""
        rememberPassword = false
    }

    private func choosePrivateKey() {
        let picker = NSOpenPanel()
        picker.title = "选择 SSH 私钥"
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.showsHiddenFiles = true
        picker.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if picker.runModal() == .OK, let url = picker.url {
            draft.privateKeyPath = url.path
        }
    }
}

// MARK: - Fleet Server Row (Observes HostState directly without invalidating AppModel on 1Hz ticks)

private struct FleetServerRowView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var state: HostState
    let server: ServerDefinition
    let selected: Bool
    let onSelect: () -> Void
    let onRequestResetTrust: () -> Void
    let onRequestForgetCredentials: () -> Void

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
    private var hasAttention: Bool { state.hostKeyChanged || !state.alertMessage.isEmpty || state.connecting }

    private var statusDotColor: Color {
        if hasAttention { return MonitorColor.copper }
        if online { return MonitorColor.mint }
        return MonitorColor.secondary.opacity(0.45)
    }

    private var cpuPercent: Double? { state.snapshot?.cpu?.overallPercent ?? demoProfile?.cpu }
    private var memPercent: Double? { state.snapshot?.memory?.usedPercent ?? demoProfile?.memory }
    private var diskPercent: Double? { (state.highestVolume ?? state.selectedVolume)?.capacityPercent ?? demoProfile?.disk }

    private var endpointText: String {
        if isPeerSelf {
            return "组网对端本机 · 免 sshd"
        } else if let demo = demoProfile {
            return demo.endpoint
        } else if server.username.isEmpty {
            return server.usesSSHConfig && server.port == 22 ? server.host : "\(server.host):\(String(server.port))"
        } else {
            return "\(server.username)@\(server.host):\(String(server.port))"
        }
    }

    private var osSummaryText: String? {
        if let os = state.snapshot?.host?.operatingSystem.trimmingCharacters(in: .whitespacesAndNewlines), !os.isEmpty {
            return cleanLabel(os)
        }
        if let demoOS = demoProfile?.osSummary, !demoOS.isEmpty {
            return demoOS
        }
        return nil
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onSelect) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 7.5, height: 7.5)
                        .accessibilityLabel(state.hostKeyChanged ? "指纹变更" : (state.connecting ? "连接中" : (online ? "监控中" : "未连接")))

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Text(cleanLabel(server.displayName))
                                .font(.system(size: 13, weight: selected ? .semibold : .medium))
                                .foregroundStyle(MonitorColor.text)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)

                            if starred {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(MonitorColor.copper)
                                    .accessibilityLabel("已星标")
                            }

                            routePill
                        }

                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 4) {
                                Text(endpointText)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(MonitorColor.secondary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                if let osSummaryText {
                                    Text("· \(osSummaryText)")
                                        .font(.system(size: 10))
                                        .foregroundStyle(MonitorColor.secondary)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                            }
                            HStack(spacing: 4) {
                                Text(endpointText)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(MonitorColor.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if let osSummaryText {
                                    Text("· \(osSummaryText)")
                                        .font(.system(size: 10))
                                        .foregroundStyle(MonitorColor.secondary)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    telemetryCell
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])

            quickActionButtons
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 56)
        .background(
            selected ? SettingsPalette.selectedRow : (hovered ? SettingsPalette.hover : .clear),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(selected ? SettingsPalette.selectedRowBorder : .clear, lineWidth: 1)
        }
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .contextMenu { rowContextMenu }
    }

    @ViewBuilder
    private var routePill: some View {
        if let jump = model.jumpChannel(for: server) {
            SettingsTagPill(text: "跳板 · \(cleanLabel(jump.displayName))", tint: MonitorColor.blue)
        } else if server.jumpChannelID != nil {
            SettingsTagPill(text: "跳板缺失", tint: MonitorColor.copper)
        } else if isPeerSelf {
            SettingsTagPill(text: "组网直连", tint: MonitorColor.mint)
        } else if let peerID = server.peerNodeID {
            let peerName = model.meshController.peer(for: peerID)?.node.displayName ?? peerID
            SettingsTagPill(text: "组网 · \(cleanLabel(peerName))", tint: MonitorColor.blue)
        } else if server.usesSSHConfig && server.host != "demo.invalid" {
            SettingsTagPill(text: "SSH Config", tint: MonitorColor.secondary)
        }
    }

    @ViewBuilder
    private var telemetryCell: some View {
        if state.hostKeyChanged {
            SettingsTagPill(text: "⚠ 指纹变更", tint: MonitorColor.copper)
        } else if state.connecting {
            Text("连接中…")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(MonitorColor.copper)
                .fixedSize()
        } else if online {
            let opts = model.services.options
            let hasAlert = !state.alertMessage.isEmpty
            let cpuWarn = (cpuPercent ?? 0) >= opts.cpuThreshold || (hasAlert && (state.alertMessage.contains("CPU") || !state.alertMessage.contains("内存") && !state.alertMessage.contains("磁盘")))
            let memWarn = (memPercent ?? 0) >= opts.memoryThreshold || (hasAlert && state.alertMessage.contains("内存"))
            let diskWarn = (diskPercent ?? 0) >= opts.diskThreshold || (hasAlert && state.alertMessage.contains("磁盘"))

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) {
                    SettingsMiniMetricBar(label: "C", percent: cpuPercent, warning: cpuWarn, accent: MonitorColor.mint)
                    SettingsMiniMetricBar(label: "M", percent: memPercent, warning: memWarn, accent: MonitorColor.blue)
                    SettingsMiniMetricBar(label: "D", percent: diskPercent, warning: diskWarn, accent: MonitorColor.mint)
                }
                HStack(spacing: 4) {
                    SettingsMiniMetricBar(label: "C", percent: cpuPercent, warning: cpuWarn, accent: MonitorColor.mint)
                    SettingsMiniMetricBar(label: "M", percent: memPercent, warning: memWarn, accent: MonitorColor.blue)
                }
            }
        } else {
            Text("未连接")
                .font(.system(size: 11))
                .foregroundStyle(MonitorColor.secondary.opacity(0.75))
                .fixedSize()
        }
    }

    private var quickActionButtons: some View {
        let running = state.isMonitoring || state.connecting
        return HStack(spacing: 3) {
            SettingsIconActionButton(
                symbol: "terminal",
                helpText: "打开交互式终端",
                disabled: model.isUpdatingServers || model.isShuttingDown
            ) {
                model.openTerminal(for: server.id)
            }

            SettingsIconActionButton(
                symbol: "macwindow.on.rectangle",
                helpText: detached ? "收纳独立浮窗" : "独立显示浮窗",
                active: detached
            ) {
                if detached {
                    model.hidePanel(for: server.id)
                } else {
                    model.showPanel(for: server.id)
                }
            }

            if !model.isDemo {
                SettingsIconActionButton(
                    symbol: running ? "stop.fill" : "play.fill",
                    helpText: running ? "断开监控" : "开始监控",
                    active: running,
                    tint: running ? MonitorColor.copper : MonitorColor.mint,
                    disabled: model.isUpdatingServers || model.isShuttingDown
                ) {
                    if running {
                        model.stop(server.id)
                    } else {
                        model.start(server.id)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var rowContextMenu: some View {
        let running = state.isMonitoring || state.connecting
        Button(running ? "断开监控连接" : "开始实时监控") {
            if running { model.stop(server.id) } else { model.start(server.id) }
        }
        .disabled(model.isDemo || model.isUpdatingServers || model.isShuttingDown)

        Button("打开交互式终端") {
            model.openTerminal(for: server.id)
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
            model.delete(server: server)
        }
        .disabled(model.isUpdatingServers || model.isShuttingDown)
    }
}

// MARK: - SSH Jump Channels Master-Inspector Console

private struct SSHJumpChannelsView: View {
    @ObservedObject var model: AppModel
    @State private var draft: SSHJumpChannel
    @State private var validation: String?
    @State private var deleting: SSHJumpChannel?
    @State private var forgettingCredentials: SSHJumpChannel?
    @State private var resettingHostTrust: SSHJumpChannel?
    @State private var testing = false
    @State private var testResult = ""
    @State private var testSucceeded = false
    @State private var testTask: Task<Void, Never>?
    @State private var testConnection: SSHInteractiveConnection?
    @State private var testScope = UUID()
    @State private var hoveredID: UUID?

    init(model: AppModel) {
        self.model = model
        _draft = State(initialValue: model.jumpChannels.first ?? SSHJumpChannel())
    }

    private var busy: Bool { model.isUpdatingServers || model.isShuttingDown || testing }
    private var existing: Bool { model.jumpChannels.contains { $0.id == draft.id } }
    private var totalBoundCount: Int {
        model.jumpChannels.reduce(0) { $0 + model.channelUseCount($1.id) }
    }
    private var prepared: SSHJumpChannel {
        var value = draft
        value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.host = value.host.trimmingCharacters(in: .whitespacesAndNewlines)
        value.username = value.username.trimmingCharacters(in: .whitespacesAndNewlines)
        return value
    }

    var body: some View {
        HStack(spacing: 0) {
            channelsMasterColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(SettingsPalette.canvas)

            Rectangle().fill(SettingsPalette.divider).frame(width: 1)

            channelInspectorColumn
                .frame(width: SettingsMetrics.inspectorWidth)
                .frame(maxHeight: .infinity)
                .background(SettingsPalette.inspector)
        }
        .onAppear {
            if draft.host.isEmpty, let first = model.jumpChannels.first { draft = first }
        }
        .onChange(of: draft) { _, _ in
            validation = nil
            testResult = ""
            testSucceeded = false
        }
        .onDisappear { stopTest() }
        .alert("删除此跳板通道？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("取消", role: .cancel) { deleting = nil }
            Button("删除", role: .destructive) {
                if let value = deleting {
                    model.deleteJumpChannel(value)
                    draft = model.jumpChannels.first { $0.id != value.id } ?? SSHJumpChannel()
                }
                deleting = nil
            }
        } message: {
            Text("将永久移除该通道配置，并清理保存在钥匙串中的跳板凭据。")
        }
        .alert("清除此通道保存的凭据？", isPresented: Binding(get: { forgettingCredentials != nil }, set: { if !$0 { forgettingCredentials = nil } })) {
            Button("取消", role: .cancel) { forgettingCredentials = nil }
            Button("清除", role: .destructive) {
                if let value = forgettingCredentials { model.forgetJumpChannelCredentials(value) }
                forgettingCredentials = nil
            }
        } message: {
            Text("将断开关联会话并删除钥匙串中的跳板密码或私钥口令，通道配置与服务器绑定关系保留。")
        }
        .alert("重置此跳板的主机指纹？", isPresented: Binding(get: { resettingHostTrust != nil }, set: { if !$0 { resettingHostTrust = nil } })) {
            Button("取消", role: .cancel) { resettingHostTrust = nil }
            Button("清除旧指纹", role: .destructive) {
                if let value = resettingHostTrust { model.resetJumpChannelHostTrust(value) }
                resettingHostTrust = nil
            }
        } message: {
            Text("仅在跳板机重装或正常更换 SSH 主机密钥后使用。下次连接将重新提示核对 SHA256 指纹。")
        }
    }

    // MARK: - Left Master Column

    private var channelsMasterColumn: some View {
        VStack(spacing: 0) {
            SettingsUnifiedToolbar(title: "SSH 跳板通道", trailing: {
                Button {
                    draft = SSHJumpChannel()
                    validation = nil
                    testResult = ""
                    model.channelMessage = ""
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .bold))
                        Text("新建通道")
                    }
                }
                .buttonStyle(SettingsPrimaryButtonStyle())
                .fixedSize()
                .disabled(busy)
            })

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !model.channelMessage.isEmpty {
                        SettingsCallout(text: model.channelMessage, icon: "info.circle.fill", tint: MonitorColor.mint)
                    }

                    if model.jumpChannels.isEmpty {
                        emptyChannelsCard
                    } else {
                        HStack(spacing: 8) {
                            SettingsTagPill(text: "已注册 \(model.jumpChannels.count) 条", tint: MonitorColor.blue)
                            if totalBoundCount > 0 {
                                SettingsTagPill(text: "承载 \(totalBoundCount) 台内网主机", tint: MonitorColor.mint)
                            }
                            Spacer(minLength: 0)
                        }

                        VStack(spacing: 0) {
                            ForEach(Array(model.jumpChannels.enumerated()), id: \.element.id) { index, channel in
                                channelRow(channel)
                                if index < model.jumpChannels.count - 1 {
                                    Rectangle()
                                        .fill(SettingsPalette.divider)
                                        .frame(height: 1)
                                        .padding(.leading, 46)
                                        .padding(.trailing, 10)
                                }
                            }
                        }
                        .padding(4)
                        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                        }
                    }
                }
                .padding(16)
            }

            HStack(spacing: 8) {
                Text("监控与终端各自建立独立跳板 ControlMaster")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("凭据与指纹按通道隔离")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .frame(height: 48)
            .background(SettingsPalette.toolbar)
            .overlay(alignment: .top) {
                Rectangle().fill(SettingsPalette.divider).frame(height: 1)
            }
        }
    }

    private var emptyChannelsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                SettingsNavIcon(symbol: "point.3.connected.trianglepath.dotted", tint: MonitorColor.blue, size: 28)
                VStack(alignment: .leading, spacing: 3) {
                    Text("尚未创建 SSH 跳板通道")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("在右侧检视器填写企业堡垒机或公网跳板机，保存后即可在多台内网服务器中复用。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 6) {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
                Text("本机 Mac")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                Text("──SSH──▶")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(MonitorColor.blue)
                Text("公网跳板 / 堡垒机")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MonitorColor.blue)
                Text("──TCP──▶")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(MonitorColor.mint)
                Text("内网目标服务器")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MonitorColor.mint)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(SettingsPalette.divider, lineWidth: 1)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
        }
    }

    private func channelRow(_ channel: SSHJumpChannel) -> some View {
        let isSelected = channel.id == draft.id
        let isHovered = hoveredID == channel.id
        let count = model.channelUseCount(channel.id)

        return Button {
            draft = channel
            validation = nil
            testResult = ""
            model.channelMessage = ""
        } label: {
            HStack(spacing: 10) {
                SettingsNavIcon(symbol: "point.3.connected.trianglepath.dotted", tint: MonitorColor.blue, active: isSelected, size: 24)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(cleanLabel(channel.displayName))
                            .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(MonitorColor.text)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        SettingsTagPill(text: authLabel(channel.authentication), tint: MonitorColor.blue)
                    }
                    Text("\(channel.username)@\(channel.host):\(String(channel.port))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                SettingsTagPill(
                    text: count > 0 ? "\(count) 台关联" : "未关联",
                    tint: count > 0 ? MonitorColor.mint : MonitorColor.secondary
                )
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 54)
            .background(
                isSelected ? SettingsPalette.selectedRow : (isHovered ? SettingsPalette.hover : .clear),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isSelected ? SettingsPalette.selectedRowBorder : .clear, lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .onHover { hoveredID = $0 ? channel.id : (hoveredID == channel.id ? nil : hoveredID) }
    }

    // MARK: - Right Inspector Column

    private var channelInspectorColumn: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(existing ? cleanLabel(draft.displayName) : "新建跳板通道")
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                SettingsTagPill(
                    text: existing ? "编辑通道" : "新建草稿",
                    tint: existing ? MonitorColor.blue : MonitorColor.mint
                )
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .frame(height: SettingsMetrics.toolbarHeight)
            .background(SettingsPalette.toolbar)
            .overlay(alignment: .bottom) {
                Rectangle().fill(SettingsPalette.divider).frame(height: 1)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    SettingsInspectorGroup("跳板端点参数") {
                        SettingsInspectorRow("通道名称") {
                            SettingsTextInput(title: "如 北京生产堡垒", text: $draft.name)
                                .frame(width: 192)
                        }

                        SettingsCardDivider()

                        SettingsInspectorRow("跳板地址 / 端口") {
                            HStack(spacing: 6) {
                                SettingsTextInput(title: "公网 IP 或域名", text: $draft.host, monospaced: true)
                                    .frame(width: 132)
                                SettingsPortInput(value: $draft.port)
                                    .frame(width: 54)
                            }
                        }
                    }
                    .disabled(busy)

                    SettingsInspectorGroup("认证方式 (OpenSSH)") {
                        SettingsSegmentedBar(
                            options: [
                                (label: "账号密码", value: SSHAuthenticationMethod.password),
                                (label: "SSH 私钥", value: SSHAuthenticationMethod.privateKey),
                                (label: "Agent", value: SSHAuthenticationMethod.automatic)
                            ],
                            selection: $draft.authentication
                        )

                        SettingsCardDivider()

                        SettingsInspectorRow("用户名") {
                            SettingsTextInput(title: "例如 relay / ops", text: $draft.username, monospaced: true)
                                .frame(width: 192)
                        }

                        if draft.authentication == .privateKey {
                            SettingsCardDivider()

                            SettingsInspectorRow("私钥路径") {
                                HStack(spacing: 6) {
                                    SettingsTextInput(title: "~/.ssh/id_ed25519", text: $draft.identityFile, monospaced: true)
                                        .frame(width: 130)
                                    Button("选择…") { chooseKey() }
                                        .controlSize(.small)
                                        .fixedSize()
                                }
                            }
                        }

                        SettingsNote(
                            text: "密码或口令在测试或首次连接时安全弹出并可存入钥匙串；绝不把目标主机密码发给跳板。",
                            icon: "key.horizontal"
                        )
                    }
                    .disabled(busy)

                    if model.channelUseCount(draft.id) > 0 {
                        SettingsCallout(
                            text: "当前有 \(model.channelUseCount(draft.id)) 台服务器绑定此通道。保存修改会自动断开已关联会话，重连后生效。",
                            icon: "arrow.triangle.2.circlepath",
                            tint: MonitorColor.copper
                        )
                    }

                    if !testResult.isEmpty {
                        SettingsCallout(
                            text: testResult,
                            icon: testing ? "network" : (testSucceeded ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"),
                            tint: testing ? MonitorColor.blue : (testSucceeded ? MonitorColor.mint : MonitorColor.copper)
                        )
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }

            // Sticky 48pt Inspector Footer
            VStack(spacing: 0) {
                if let validation {
                    HStack(spacing: 7) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(MonitorColor.copper)
                        Text(validation)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(MonitorColor.copper)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(MonitorColor.copper.opacity(0.09))
                    .overlay(alignment: .top) {
                        Rectangle().fill(MonitorColor.copper.opacity(0.25)).frame(height: 1)
                    }
                }

                HStack(spacing: 6) {
                    if existing {
                        Menu {
                            Button("重置跳板主机指纹…") { resettingHostTrust = draft }
                                .disabled(model.isDemo || !model.jumpChannels.contains(prepared))
                            Button("清除保存的凭据…", role: .destructive) { forgettingCredentials = draft }
                                .disabled(model.isDemo || !model.jumpChannels.contains(prepared))
                            Divider()
                            Button("删除此通道…", role: .destructive) { deleting = draft }
                                .disabled(model.channelUseCount(draft.id) > 0)
                        } label: {
                            Text("维护")
                                .font(.system(size: 12))
                        }
                        .menuStyle(.borderedButton)
                        .controlSize(.regular)
                        .fixedSize()
                        .disabled(busy)
                    } else {
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark.shield.fill")
                                .foregroundStyle(MonitorColor.mint)
                            Text("独立指纹隔离")
                                .foregroundStyle(MonitorColor.secondary)
                        }
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if testing {
                        ProgressView().controlSize(.small)
                        Button("取消") { stopTest() }
                            .controlSize(.regular)
                            .fixedSize()
                    } else {
                        Button("测试认证") { test() }
                            .controlSize(.regular)
                            .fixedSize()
                            .disabled(busy || model.isDemo || !model.jumpChannels.contains(prepared))
                            .help("先保存通道配置，再验证跳板 SSH 登录")
                    }

                    Button(model.isUpdatingServers ? "保存中…" : (existing ? "保存修改" : "创建通道")) {
                        validation = prepared.validationMessage
                        if validation == nil {
                            draft = prepared
                            model.saveJumpChannel(prepared)
                        }
                    }
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .fixedSize()
                    .disabled(busy)
                }
                .padding(.horizontal, 14)
                .frame(height: 48)
                .background(SettingsPalette.toolbar)
                .overlay(alignment: .top) {
                    Rectangle().fill(SettingsPalette.divider).frame(height: 1)
                }
            }
        }
    }

    private func authLabel(_ method: SSHAuthenticationMethod) -> String {
        switch method {
        case .password: return "密码"
        case .privateKey: return "私钥"
        case .automatic: return "Agent"
        }
    }

    private func chooseKey() {
        let picker = NSOpenPanel()
        picker.title = "选择跳板 SSH 私钥"
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.showsHiddenFiles = true
        picker.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if picker.runModal() == .OK, let url = picker.url {
            draft.identityFile = url.path
        }
    }

    private func test() {
        validation = prepared.validationMessage
        guard validation == nil else { return }
        testing = true
        testSucceeded = false
        testResult = "正在连接并验证跳板机 SSH 身份…"
        let channel = prepared
        let scope = UUID()
        testScope = scope
        testTask = Task {
            defer { if testScope == scope { testing = false; testConnection = nil } }
            do {
                guard let helper = SSHAppSupport.helperURL() else { throw SSHError.helperUnavailable }
                let transport = try SSHInteractiveConnection(configuration: channel.configuration(), helperURL: helper) { request in
                    await model.presenter.respond(to: request, hostID: scope)
                }
                testConnection = transport
                let result = try await transport.connect()
                transport.cancel()
                guard !Task.isCancelled, testScope == scope else { return }
                testSucceeded = true
                testResult = result.credentialWarning
                    ? "跳板 SSH 认证通过（凭据未能写入钥匙串）。内网目标可达性将在连接具体服务器时验证。"
                    : "跳板 SSH 认证通过。现在可在「服务器集群」中将内网主机绑定到此通道。"
            } catch {
                guard !Task.isCancelled, testScope == scope else { return }
                testConnection?.cancel()
                testSucceeded = false
                testResult = SSHOutputSanitizer.clean(error.localizedDescription)
            }
        }
    }

    private func stopTest() {
        testTask?.cancel()
        testTask = nil
        testConnection?.cancel()
        testConnection = nil
        model.presenter.cancel(hostID: testScope)
        testScope = UUID()
        testing = false
    }
}
