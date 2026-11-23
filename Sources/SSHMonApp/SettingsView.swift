import SwiftUI
import AppKit
import SSHMonCore

enum ConnectionInput { case host, port, timeout, username, privateKey, password }
enum ConnectionSaveFeedback: Equatable { case idle, saving(UUID), saved(UUID) }
enum RouteSelection: Hashable {
    case direct
    case jump(UUID)
    case meshPeer(String)
}
enum FleetFilter: Hashable {
    case all, online, attention, offline
}
enum ConnectionSubTab: Hashable {
    case auth, security
}
enum InspectorTab: Hashable {
    case connection, panel, security
}

struct DemoServerProfile {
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
    @State var draft: ServerDefinition
    @State var validation: String?
    @State var confirmForgetCredentials = false
    @State var confirmResetHostTrust = false
    @State var pendingForgetServer: ServerDefinition?
    @State var pendingTrustResetServer: ServerDefinition?
    @State var password = ""
    @State var rememberPassword = false
    @State var serverQuery = ""
    @State var fleetFilter: FleetFilter = .all
    @State var editorPresented: Bool
    @State var accountSheetPresented = false
    @State var connectionSubTab: ConnectionSubTab = .auth
    @State var invalidInput: ConnectionInput?
    @State var saveFeedback: ConnectionSaveFeedback = .idle
    @Environment(\.accessibilityReduceMotion) var reduceMotion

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

    var editingExisting: Bool { model.selectedServer != nil }
    var busy: Bool { model.connecting || model.isShuttingDown || model.isManagingCredentials }

    func isServerOnline(_ server: ServerDefinition) -> Bool {
        let state = model.states[server.id]
        if state?.isMonitoring == true { return true }
        if model.isDemo, state?.snapshot == nil, state?.connecting != true, state?.hostKeyChanged != true,
           let demo = DemoServerProfile.resolve(for: server, demoMaximum: model.demoMaximum) {
            return demo.online
        }
        return false
    }

    func isServerAttention(_ server: ServerDefinition) -> Bool {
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

    func isServerOffline(_ server: ServerDefinition) -> Bool {
        !isServerOnline(server) && model.states[server.id]?.connecting != true
    }

    var onlineCount: Int { model.servers.filter { isServerOnline($0) }.count }
    var attentionCount: Int { model.servers.filter { isServerAttention($0) }.count }
    var offlineCount: Int { model.servers.filter { isServerOffline($0) }.count }

    var isSelectedServerOnline: Bool {
        if model.isMonitoring { return true }
        if let selected = model.selectedServer { return isServerOnline(selected) }
        return false
    }

    var preparedDraft: ServerDefinition {
        var value = draft
        value.host = value.host.trimmingCharacters(in: .whitespacesAndNewlines)
        value.username = value.username.trimmingCharacters(in: .whitespacesAndNewlines)
        return value
    }

    var isDraftDirty: Bool {
        if !password.isEmpty { return true }
        guard let selected = model.selectedServer else { return false }
        return preparedDraft != selected
    }

    var activeInspectorTab: InspectorTab {
        guard editingExisting else { return .connection }
        if model.settingsRoute == .hostPanel { return .panel }
        return connectionSubTab == .security ? .security : .connection
    }

    var inspectorTabBinding: Binding<InspectorTab> {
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

    func openServerEditor(_ id: UUID) {
        model.selectServer(id)
        editorPresented = true
    }

    func closeServerEditor() {
        clearPassword()
        validation = nil
        invalidInput = nil
        editorPresented = false
        if model.selectedID == nil, let first = model.servers.first?.id {
            model.selectServer(first)
            editorPresented = false
        }
    }

    func addServer() {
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

    func loadDraft() {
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

    func clearPassword() {
        password = ""
        rememberPassword = false
    }
}
