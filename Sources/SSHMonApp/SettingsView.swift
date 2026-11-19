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
    @State private var editorPresented: Bool
    @State private var accountSheetPresented = false
    @State private var connectionSubTab: ConnectionSubTab = .auth
    @State private var invalidInput: ConnectionInput?
    @State private var saveFeedback: ConnectionSaveFeedback = .idle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel) {
        self.model = model
        let shouldOpenInitially = (
            model.settingsRoute == .connection
            && model.selectedServer == nil
            && (!model.servers.isEmpty || model.pendingPeerNodeIDForNewServer != nil)
        ) || model.settingsRoute == .hostPanel
        _editorPresented = State(initialValue: shouldOpenInitially)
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
        if state?.hostKeyChanged == true || !(state?.alertMessage.isEmpty ?? true) {
            return true
        }
        let cpu = state?.snapshot?.cpu?.overallPercent
            ?? (model.isDemo ? DemoServerProfile.resolve(for: server, demoMaximum: model.demoMaximum)?.cpu : nil)
        if let cpu, cpu >= model.services.options.cpuThreshold {
            return true
        }
        return false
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
        .sorted { lhs, rhs in
            let lWarn = isServerAttention(lhs)
            let rWarn = isServerAttention(rhs)
            if lWarn != rWarn { return lWarn && !rWarn }
            let lOnline = isServerOnline(lhs)
            let rOnline = isServerOnline(rhs)
            if lOnline != rOnline { return lOnline && !rOnline }
            return false
        }
    }

    var body: some View {
        ZStack {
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
                        fleetCalmWorkspace
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(SettingsPalette.canvas)
            }

            if accountSheetPresented {
                SidebarAccountModalSheet(
                    model: model,
                    mesh: model.meshController,
                    onClose: { accountSheetPresented = false }
                )
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: accountSheetPresented)
        .frame(minWidth: 780, minHeight: 560)
        .foregroundStyle(MonitorColor.text)
        .tint(MonitorColor.mint)
        .preferredColorScheme(model.appAppearance.colorScheme)
        .onAppear {
            loadDraft()
            if model.pendingPeerNodeIDForNewServer != nil || model.settingsRoute == .hostPanel || (model.selectedID == nil && !model.servers.isEmpty) {
                editorPresented = true
            }
        }
        .onChange(of: model.selectedID) { _, newID in
            loadDraft()
            if newID == nil {
                editorPresented = true
            }
        }
        .onChange(of: model.pendingPeerNodeIDForNewServer) { _, peerID in
            if peerID != nil {
                editorPresented = true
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
                editorPresented = true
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

    // MARK: - Column 1: Monochrome Minimalist Sidebar (Direction A)

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Serene 48pt traffic-light clearance
            Color.clear
                .frame(height: 48)

            VStack(alignment: .leading, spacing: 2) {
                let fleetActive = model.settingsRoute == .connection || model.settingsRoute == .hostPanel
                sidebarRow(
                    symbol: "server.rack",
                    title: "服务器",
                    count: model.servers.isEmpty ? nil : "\(model.servers.count)",
                    selected: fleetActive,
                    hasAlert: attentionCount > 0
                ) {
                    connectionSubTab = .auth
                    editorPresented = false
                    if let targetID = model.selectedID ?? model.servers.first?.id {
                        model.selectServer(targetID)
                    } else {
                        model.settingsRoute = .connection
                    }
                }

                let meshActive = model.settingsRoute == .mesh
                let peerCount = model.meshController.status.peers.count
                sidebarRow(
                    symbol: "network.badge.shield.half.filled",
                    title: "组网与协作",
                    count: peerCount > 0 ? "\(peerCount)" : nil,
                    selected: meshActive,
                    hasAlert: false
                ) {
                    editorPresented = false
                    model.settingsRoute = .mesh
                }

                let channelsActive = model.settingsRoute == .channels
                sidebarRow(
                    symbol: "point.3.connected.trianglepath.dotted",
                    title: "跳板通道",
                    count: model.jumpChannels.isEmpty ? nil : "\(model.jumpChannels.count)",
                    selected: channelsActive,
                    hasAlert: false
                ) {
                    editorPresented = false
                    model.settingsRoute = .channels
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)

            Text("偏好设置")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(SettingsPalette.tertiaryText)
                .padding(.horizontal, 20)
                .padding(.top, 22)
                .padding(.bottom, 6)

            VStack(alignment: .leading, spacing: 2) {
                let workspaceActive = model.settingsRoute == .global && (model.globalSettingsPage == .panels || model.globalSettingsPage == .strip)
                sidebarRow(
                    symbol: "macwindow.on.rectangle",
                    title: "悬浮外观",
                    count: nil,
                    selected: workspaceActive,
                    hasAlert: false
                ) {
                    editorPresented = false
                    model.showGlobalSettings(page: model.globalSettingsPage == .strip ? .strip : .panels)
                }

                let alertsActive = model.settingsRoute == .global && model.globalSettingsPage == .monitoring
                sidebarRow(
                    symbol: "bell",
                    title: "告警与历史",
                    count: nil,
                    selected: alertsActive,
                    hasAlert: false
                ) {
                    editorPresented = false
                    model.showGlobalSettings(page: .monitoring)
                }

                let systemActive = model.settingsRoute == .global && model.globalSettingsPage == .watch
                sidebarRow(
                    symbol: "gearshape",
                    title: "通用与跨端",
                    count: nil,
                    selected: systemActive,
                    hasAlert: false
                ) {
                    editorPresented = false
                    model.showGlobalSettings(page: .watch)
                }
            }
            .padding(.horizontal, 10)

            Spacer(minLength: 12)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(onlineCount > 0 ? MonitorColor.mint.opacity(0.85) : SettingsPalette.tertiaryText.opacity(0.6))
                        .frame(width: 5.5, height: 5.5)
                    Text("\(onlineCount) 台采集中 · ⌥⌘M")
                        .font(.system(size: 10.5))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    SidebarThemeQuickToggle(model: model)
                }
                .padding(.horizontal, 14)

                Rectangle()
                    .fill(SettingsPalette.divider)
                    .frame(height: 1)
                    .padding(.horizontal, 12)

                SidebarAccountFooter(
                    mesh: model.meshController,
                    onOpenAccount: { accountSheetPresented = true }
                )
                .padding(.horizontal, 10)
            }
            .padding(.bottom, 12)
        }
        .frame(width: SettingsMetrics.sidebarWidth)
        .background(SettingsPalette.sidebar.ignoresSafeArea())
        .disabled(model.isUpdatingServers || model.isShuttingDown)
    }

    private func sidebarRow(
        symbol: String,
        title: String,
        count: String?,
        selected: Bool,
        hasAlert: Bool,
        action: @escaping () -> Void
    ) -> some View {
        SettingsSidebarButton(selected: selected, action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? MonitorColor.text : MonitorColor.secondary)
                    .frame(width: 18)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? MonitorColor.text : MonitorColor.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if hasAlert {
                    Circle()
                        .fill(MonitorColor.copper)
                        .frame(width: 5.5, height: 5.5)
                }

                if let count {
                    Text(count)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                }
            }
        }
    }

    // MARK: - Direction A: Spacious Calm Fleet List + On-Demand Sheet Editor

    private var fleetCalmWorkspace: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 0) {
                SettingsCalmHeader(title: "服务器") {
                    HStack(spacing: 6) {
                        Text("\(onlineCount) 台监控中")
                            .foregroundStyle(MonitorColor.secondary)
                        if attentionCount > 0 {
                            Text("·")
                                .foregroundStyle(SettingsPalette.tertiaryText)
                            Text("\(attentionCount) 台负载或状态异常")
                                .foregroundStyle(MonitorColor.copper)
                        } else if !model.servers.isEmpty {
                            Text("· 共 \(model.servers.count) 台")
                                .foregroundStyle(SettingsPalette.tertiaryText)
                        }
                    }
                    .font(.system(size: 12.5))
                } actions: {
                    HStack(spacing: 8) {
                        SettingsSearchInput(text: $serverQuery, placeholder: "搜索…")
                            .frame(width: 152)

                        Button(action: addServer) {
                            HStack(spacing: 5) {
                                Image(systemName: "plus")
                                    .font(.system(size: 11, weight: .semibold))
                                Text("添加服务器")
                            }
                        }
                        .buttonStyle(SettingsNeutralButtonStyle())
                        .fixedSize()
                        .keyboardShortcut("n", modifiers: .command)
                        .disabled(model.isUpdatingServers || model.isShuttingDown)
                        .help("添加新服务器（⌘N）")
                    }
                }

                // Quiet underline filter tabs — zero pill borders, zero colored dots
                HStack(spacing: 18) {
                    SettingsUnderlineTab(title: "全部 \(model.servers.count)", active: fleetFilter == .all) {
                        fleetFilter = .all
                    }
                    SettingsUnderlineTab(title: "运行中 \(onlineCount)", active: fleetFilter == .online) {
                        fleetFilter = .online
                    }
                    SettingsUnderlineTab(title: "异常 \(attentionCount)", active: fleetFilter == .attention) {
                        fleetFilter = .attention
                    }
                    SettingsUnderlineTab(title: "未连接 \(offlineCount)", active: fleetFilter == .offline) {
                        fleetFilter = .offline
                    }

                    Spacer(minLength: 8)

                    if !model.detachedHostIDs.isEmpty {
                        Button("收纳浮窗 (\(model.detachedHostIDs.count))") {
                            model.collectPanels()
                        }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                        .fixedSize()
                    }
                }
                .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                .padding(.bottom, 12)

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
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
                                            onEdit: { openServerEditor(server.id) },
                                            onRequestResetTrust: {
                                                model.selectServer(server.id)
                                                pendingTrustResetServer = server
                                                confirmResetHostTrust = true
                                            },
                                            onRequestForgetCredentials: {
                                                model.selectServer(server.id)
                                                pendingForgetServer = server
                                                confirmForgetCredentials = true
                                            }
                                        )
                                    }
                                    if index < filteredServers.count - 1 {
                                        Rectangle()
                                            .fill(SettingsPalette.divider)
                                            .frame(height: 1)
                                            .padding(.leading, 36)
                                    }
                                }
                            }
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
                    .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                    .padding(.bottom, 24)
                }
            }

            if editorPresented {
                serverEditorSheet
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: editorPresented)
    }

    private var emptyFleetCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("尚未添加任何服务器")
                .font(.system(size: 14, weight: .semibold))
            Text("通过系统标准 OpenSSH 或组网通道只读采集实时指标，远端服务器无需安装 Agent。")
                .font(.system(size: 12))
                .foregroundStyle(MonitorColor.secondary)
            Button(action: addServer) {
                Label("添加第一台服务器", systemImage: "plus")
            }
            .buttonStyle(SettingsPrimaryButtonStyle())
            .fixedSize()
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
        }
    }

    private var filteredEmptyCard: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("没有匹配的服务器")
                    .font(.system(size: 13.5, weight: .medium))
                Text("请尝试调整筛选标签或搜索关键字。")
                    .font(.system(size: 12))
                    .foregroundStyle(MonitorColor.secondary)
            }
            Spacer(minLength: 8)
            Button("清除筛选") {
                serverQuery = ""
                fleetFilter = .all
            }
            .buttonStyle(SettingsNeutralButtonStyle(compact: true))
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

    private func hostKeyAttentionBanner(for server: ServerDefinition) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(MonitorColor.copper)
            Text("\(cleanLabel(server.displayName)) 远端指纹已变化，已暂停自动重连以防中间人风险")
                .font(.system(size: 12))
                .foregroundStyle(MonitorColor.secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button("核对新指纹 →") {
                connectionSubTab = .auth
                openServerEditor(server.id)
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(MonitorColor.copper)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(MonitorColor.copper.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(MonitorColor.copper.opacity(0.24), lineWidth: 1)
        }
    }

    private func openServerEditor(_ id: UUID) {
        model.selectServer(id)
        editorPresented = true
    }

    private func closeServerEditor() {
        clearPassword()
        validation = nil
        invalidInput = nil
        editorPresented = false
        if model.selectedID == nil, let first = model.servers.first?.id {
            model.selectServer(first)
            editorPresented = false
        }
    }

    // MARK: - On-Demand Server Configuration Sheet

    private var serverEditorSheet: some View {
        SettingsModalSheet(
            title: editingExisting ? cleanLabel(model.selectedServer?.displayName ?? draft.displayName) : "添加服务器",
            width: 540,
            onClose: closeServerEditor
        ) {
            if editingExisting {
                Text(isSelectedServerOnline ? "运行中" : (model.connecting ? "连接中" : "未连接"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(MonitorColor.secondary)
            }
        } content: {
            if editingExisting {
                SettingsSegmentedBar(
                    options: [
                        (label: "连接与认证", value: InspectorTab.connection),
                        (label: "单机面板", value: InspectorTab.panel),
                        (label: "安全与诊断", value: InspectorTab.security)
                    ],
                    selection: inspectorTabBinding
                )
            }

            switch activeInspectorTab {
            case .connection:
                inspectorConnectionTab
            case .panel:
                inspectorPanelTab
            case .security:
                inspectorSecurityTab
            }
        } footer: {
            inspectorStickyFooter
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
        model.selectServer(nil)
        draft = ServerDefinition(authentication: .password, usesSSHConfig: false)
        validation = nil
        invalidInput = nil
        saveFeedback = .idle
        editorPresented = true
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
        editorPresented = false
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

// MARK: - Direction A: Calm Fleet Server Row (Anomaly-Only Color, Hover-Only Actions)

private struct FleetServerRowView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var state: HostState
    let server: ServerDefinition
    let onEdit: () -> Void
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
                symbol: "macwindow.on.rectangle",
                tint: MonitorColor.mint,
                active: detached,
                help: detached ? "收纳独立浮窗" : "独立显示悬浮面板"
            ) {
                if detached { model.hidePanel(for: server.id) } else { model.showPanel(for: server.id) }
            }

            SettingsInlineIconButton(
                symbol: "slider.horizontal.3",
                help: "编辑服务器配置…"
            ) {
                onEdit()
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

// MARK: - Direction A: Calm SSH Jump Channels Console + Modal Sheet Editor

private struct SSHJumpChannelsView: View {
    @ObservedObject var model: AppModel
    @State private var draft = SSHJumpChannel()
    @State private var editorPresented = false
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
        ZStack {
            VStack(alignment: .leading, spacing: 0) {
                SettingsCalmHeader(title: "跳板通道") {
                    Text(
                        model.jumpChannels.isEmpty
                            ? "复用企业堡垒机或公网跳板安全连接内网主机"
                            : "\(model.jumpChannels.count) 条通道  ·  关联 \(totalBoundCount) 台内网主机"
                    )
                    .font(.system(size: 12.5))
                    .foregroundStyle(MonitorColor.secondary)
                } actions: {
                    Button {
                        draft = SSHJumpChannel()
                        validation = nil
                        testResult = ""
                        model.channelMessage = ""
                        editorPresented = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .semibold))
                            Text("新建通道")
                        }
                    }
                    .buttonStyle(SettingsNeutralButtonStyle())
                    .fixedSize()
                    .disabled(busy)
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !model.channelMessage.isEmpty {
                            SettingsCallout(text: model.channelMessage, icon: "info.circle", tint: MonitorColor.secondary)
                        }

                        if model.jumpChannels.isEmpty {
                            emptyChannelsCard
                        } else {
                            VStack(spacing: 0) {
                                ForEach(Array(model.jumpChannels.enumerated()), id: \.element.id) { index, channel in
                                    channelRow(channel)
                                    if index < model.jumpChannels.count - 1 {
                                        Rectangle()
                                            .fill(SettingsPalette.divider)
                                            .frame(height: 1)
                                            .padding(.leading, 42)
                                    }
                                }
                            }
                            .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                                    .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                            }
                        }
                    }
                    .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                    .padding(.bottom, 24)
                }
            }

            if editorPresented {
                channelEditorSheet
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: editorPresented)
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
                    editorPresented = false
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

    private var emptyChannelsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("尚未创建 SSH 跳板通道")
                .font(.system(size: 14, weight: .semibold))
            Text("配置一台本机可达的企业堡垒机或公网跳板机，保存后即可在多台内网服务器中直接复用，凭据与主机指纹严格隔离。")
                .font(.system(size: 12))
                .foregroundStyle(MonitorColor.secondary)
                .lineSpacing(1.5)

            Button {
                draft = SSHJumpChannel()
                validation = nil
                testResult = ""
                editorPresented = true
            } label: {
                Label("创建第一条跳板通道", systemImage: "plus")
            }
            .buttonStyle(SettingsNeutralButtonStyle())
            .fixedSize()
            .padding(.top, 2)
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
        }
    }

    private func channelRow(_ channel: SSHJumpChannel) -> some View {
        let isHovered = hoveredID == channel.id
        let count = model.channelUseCount(channel.id)

        return HStack(spacing: 14) {
            Button {
                draft = channel
                validation = nil
                testResult = ""
                model.channelMessage = ""
                editorPresented = true
            } label: {
                HStack(spacing: 14) {
                    Circle()
                        .fill(count > 0 ? MonitorColor.mint.opacity(0.85) : SettingsPalette.tertiaryText.opacity(0.5))
                        .frame(width: 7, height: 7)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(cleanLabel(channel.displayName))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(MonitorColor.text)
                            .lineLimit(1)

                        Text("\(channel.username)@\(channel.host):\(String(channel.port))  ·  \(authLabel(channel.authentication))")
                            .font(.system(size: 11.5))
                            .foregroundStyle(SettingsPalette.tertiaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if !isHovered {
                        Text(count > 0 ? "关联 \(count) 台" : "未关联")
                            .font(.system(size: 12))
                            .foregroundStyle(count > 0 ? MonitorColor.secondary : SettingsPalette.tertiaryText)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isHovered {
                Button("编辑…") {
                    draft = channel
                    validation = nil
                    testResult = ""
                    editorPresented = true
                }
                .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                .fixedSize()
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 60)
        .background(isHovered ? SettingsPalette.hover : .clear)
        .onHover { hoveredID = $0 ? channel.id : (hoveredID == channel.id ? nil : hoveredID) }
    }

    private var channelEditorSheet: some View {
        SettingsModalSheet(
            title: existing ? cleanLabel(draft.displayName) : "新建跳板通道",
            width: 520,
            onClose: {
                stopTest()
                editorPresented = false
            }
        ) {
            EmptyView()
        } content: {
            SettingsInspectorGroup("跳板端点参数") {
                SettingsInspectorRow("通道名称") {
                    SettingsTextInput(title: "如 北京生产堡垒", text: $draft.name)
                        .frame(width: 210)
                }

                SettingsCardDivider()

                SettingsInspectorRow("跳板地址 / 端口") {
                    HStack(spacing: 6) {
                        SettingsTextInput(title: "公网 IP 或域名", text: $draft.host, monospaced: true)
                            .frame(width: 150)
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
                        .frame(width: 210)
                }

                if draft.authentication == .privateKey {
                    SettingsCardDivider()

                    SettingsInspectorRow("私钥路径") {
                        HStack(spacing: 6) {
                            SettingsTextInput(title: "~/.ssh/id_ed25519", text: $draft.identityFile, monospaced: true)
                                .frame(width: 148)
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
                    tint: testing ? MonitorColor.secondary : (testSucceeded ? MonitorColor.mint : MonitorColor.copper)
                )
            }
        } footer: {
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
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(MonitorColor.copper.opacity(0.09))
                    .overlay(alignment: .top) {
                        Rectangle().fill(MonitorColor.copper.opacity(0.25)).frame(height: 1)
                    }
                }

                HStack(spacing: 8) {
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
                    }

                    Spacer(minLength: 8)

                    if testing {
                        ProgressView().controlSize(.small)
                        Button("取消") { stopTest() }
                            .controlSize(.regular)
                            .fixedSize()
                    } else if existing {
                        Button("测试认证") { test() }
                            .controlSize(.regular)
                            .fixedSize()
                            .disabled(busy || model.isDemo || !model.jumpChannels.contains(prepared))
                    }

                    Button(model.isUpdatingServers ? "保存中…" : (existing ? "保存修改" : "创建通道")) {
                        validation = prepared.validationMessage
                        if validation == nil {
                            draft = prepared
                            model.saveJumpChannel(prepared)
                            editorPresented = false
                        }
                    }
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .fixedSize()
                    .disabled(busy)
                }
                .padding(.horizontal, 18)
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
        case .password: return "账号密码"
        case .privateKey: return "SSH 私钥"
        case .automatic: return "SSH Agent"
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

// MARK: - Sidebar Theme Quick Toggle & Bottom-Left Account / Login Card

private struct SidebarThemeQuickToggle: View {
    @ObservedObject var model: AppModel
    @State private var hovered = false

    private var iconName: String {
        switch model.appAppearance {
        case .system: return "circle.lefthalf.filled"
        case .dark: return "moon.fill"
        case .light: return "sun.max.fill"
        }
    }

    private var nextAppearance: PanelAppearance {
        switch model.appAppearance {
        case .dark: return .light
        case .light: return .system
        case .system: return .dark
        }
    }

    var body: some View {
        Button {
            model.updateAppAppearance(nextAppearance)
        } label: {
            Image(systemName: iconName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hovered ? MonitorColor.text : MonitorColor.secondary)
                .frame(width: 22, height: 22)
                .background(hovered ? SettingsPalette.hover : .clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("外观主题：\(model.appAppearance.title)（点击切换为\(nextAppearance.title)，全局同步至面板、监控坞与终端）")
        .accessibilityLabel("切换全局外观主题，当前为\(model.appAppearance.title)")
    }
}

private struct SidebarAccountFooter: View {
    @ObservedObject var mesh: MeshDaemonController
    let onOpenAccount: () -> Void
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var displayName: String {
        let raw = cleanLabel(mesh.status.user?.username ?? "")
        return raw.isEmpty ? "已登录账号" : raw
    }

    private var initialLetter: String {
        String(displayName.prefix(1)).uppercased()
    }

    var body: some View {
        Button(action: onOpenAccount) {
            HStack(spacing: 9) {
                ZStack(alignment: .bottomTrailing) {
                    if mesh.status.loggedIn {
                        Circle()
                            .fill(MonitorColor.mint.opacity(0.16))
                            .frame(width: 28, height: 28)
                            .overlay {
                                Text(initialLetter)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(MonitorColor.mint)
                            }
                            .overlay {
                                Circle()
                                    .strokeBorder(MonitorColor.mint.opacity(0.32), lineWidth: 0.75)
                            }
                        Circle()
                            .fill(mesh.status.signalConnected ? MonitorColor.mint : MonitorColor.copper)
                            .frame(width: 7.5, height: 7.5)
                            .overlay {
                                Circle().strokeBorder(SettingsPalette.sidebar, lineWidth: 1.5)
                            }
                            .offset(x: 1, y: 1)
                    } else {
                        Circle()
                            .fill(SettingsPalette.subtleFill)
                            .frame(width: 28, height: 28)
                            .overlay {
                                Image(systemName: "person.crop.circle.badge.plus")
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(MonitorColor.secondary)
                            }
                    }
                }

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(mesh.status.loggedIn ? displayName : "登录 / 注册账号")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)

                    Text(
                        mesh.status.loggedIn
                            ? (mesh.status.signalConnected ? "组网在线 · \(mesh.onlinePeerCount) 节点" : "重连服务器中…")
                            : "组网互联与跨端同步"
                    )
                    .font(.system(size: 10))
                    .foregroundStyle(
                        mesh.status.loggedIn
                            ? (mesh.status.signalConnected ? MonitorColor.secondary : MonitorColor.copper)
                            : SettingsPalette.tertiaryText
                    )
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: mesh.status.loggedIn ? "chevron.up.chevron.down" : "arrow.right")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(SettingsPalette.tertiaryText)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(
                hovered ? SettingsPalette.selectedSidebar : SettingsPalette.subtleFill,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(hovered ? SettingsPalette.fieldBorder : SettingsPalette.cardBorder, lineWidth: 0.75)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .help(mesh.status.loggedIn ? "查看账号状态、切换或退出登录" : "点击登录或注册 SSH Mon 组网与云同步账号")
        .accessibilityLabel(mesh.status.loggedIn ? "当前已登录账号 \(displayName)" : "登录或注册账号")
    }
}

private struct SidebarAccountModalSheet: View {
    @ObservedObject var model: AppModel
    @ObservedObject var mesh: MeshDaemonController
    let onClose: () -> Void

    @State private var isRegisterMode = false
    @State private var username = ""
    @State private var password = ""
    @State private var deviceName = MeshDaemonController.defaultDeviceName()

    var body: some View {
        SettingsModalSheet(
            title: mesh.status.loggedIn ? "账号与云同步" : (isRegisterMode ? "注册 SSH Mon 账号" : "登录 SSH Mon 账号"),
            width: 480,
            onClose: onClose
        ) {
            if !mesh.bannerMessage.isEmpty {
                SettingsCallout(
                    text: mesh.bannerMessage,
                    icon: mesh.bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle",
                    tint: mesh.bannerIsError ? MonitorColor.copper : MonitorColor.mint
                )
            }

            if mesh.status.loggedIn {
                loggedInContent
            } else {
                loginFormContent
            }
        } footer: {
            HStack(spacing: 10) {
                if mesh.status.loggedIn {
                    Button("退出当前账号", role: .destructive) {
                        Task { await mesh.logout() }
                    }
                    .buttonStyle(SettingsNeutralButtonStyle())
                    .disabled(mesh.isBusy)

                    Spacer()

                    Button("打开组网中心") {
                        model.settingsRoute = .mesh
                        onClose()
                    }
                    .buttonStyle(SettingsPrimaryButtonStyle())
                } else {
                    Text("自动生成本机 Ed25519 密钥对，仅注册公钥指纹")
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .lineLimit(1)
                    Spacer()
                    Button("取消", action: onClose)
                        .buttonStyle(SettingsNeutralButtonStyle())
                    Button(mesh.isBusy ? "正在连接…" : (isRegisterMode ? "注册并接入" : "登录并接入")) {
                        submitLogin()
                    }
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .disabled(mesh.isBusy)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(SettingsPalette.toolbar)
            .overlay(alignment: .top) {
                Rectangle().fill(SettingsPalette.divider).frame(height: 1)
            }
        }
        .onChange(of: mesh.status.loggedIn) { wasLoggedIn, isLoggedIn in
            if !wasLoggedIn && isLoggedIn {
                password = ""
                onClose()
            }
        }
        .onDisappear { password = "" }
    }

    private var loggedInContent: some View {
        SettingsInspectorGroup("当前登录身份") {
            SettingsInspectorRow("账号") {
                Text(cleanLabel(mesh.status.user?.username ?? "已登录"))
                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(MonitorColor.text)
            }
            SettingsCardDivider()
            SettingsInspectorRow("连线状态") {
                HStack(spacing: 6) {
                    Circle()
                        .fill(mesh.status.signalConnected ? MonitorColor.mint : MonitorColor.copper)
                        .frame(width: 6.5, height: 6.5)
                    Text(mesh.status.signalConnected ? "已连接 · \(mesh.onlinePeerCount) 台在线节点" : "重连中…")
                        .font(.system(size: 12))
                        .foregroundStyle(mesh.status.signalConnected ? MonitorColor.text : MonitorColor.copper)
                }
            }
            SettingsCardDivider()
            SettingsInspectorRow("本机节点") {
                Text(mesh.status.selfNodeId.isEmpty ? "—" : mesh.status.selfNodeId)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            SettingsCardDivider()
            SettingsInspectorRow("协调服务器") {
                Text(mesh.status.serverUrl.isEmpty ? MeshDaemonController.defaultServerURL : mesh.status.serverUrl)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private var loginFormContent: some View {
        SettingsInspectorGroup("协调服务器与身份认证") {
            SettingsInspectorRow("服务器地址") {
                HStack(spacing: 6) {
                    SettingsTextInput(title: "https://mesh.sshmon.app", text: $mesh.serverURLInput, monospaced: true)
                        .frame(width: 210)
                    Button("默认") { mesh.serverURLInput = MeshDaemonController.defaultServerURL }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    Button("本地") { mesh.serverURLInput = MeshDaemonController.localDevServerURL }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                }
            }
            SettingsCardDivider()
            SettingsInspectorRow("接入方式") {
                SettingsSegmentedBar(
                    options: [
                        (label: "账号登录", value: false),
                        (label: "注册新账号", value: true)
                    ],
                    selection: $isRegisterMode
                )
                .frame(width: 196)
            }
            SettingsCardDivider()
            SettingsField(title: "用户名") {
                SettingsTextInput(title: "admin / ops", text: $username, monospaced: true)
                    .onSubmit { submitLogin() }
            }
            SettingsField(title: "密码") {
                SettingsPasswordInput(text: $password, onSubmit: { submitLogin() })
            }
            SettingsField(title: "本机设备名称") {
                SettingsTextInput(title: "MacBook Pro", text: $deviceName)
                    .onSubmit { submitLogin() }
            }
        }
    }

    private func submitLogin() {
        let user = username
        let pass = password
        let dev = deviceName
        let register = isRegisterMode
        Task {
            await mesh.authenticate(isRegister: register, username: user, password: pass, deviceName: dev)
            if mesh.status.loggedIn {
                password = ""
            }
        }
    }
}
