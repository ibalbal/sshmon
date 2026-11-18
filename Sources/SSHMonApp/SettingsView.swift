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

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @State private var draft = ServerDefinition(authentication: .password, usesSSHConfig: false)
    @State private var validation: String?
    @State private var confirmForgetCredentials = false
    @State private var confirmResetHostTrust = false
    @State private var password = ""
    @State private var rememberPassword = false
    @State private var serverQuery = ""
    @State private var invalidInput: ConnectionInput?
    @State private var saveFeedback: ConnectionSaveFeedback = .idle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var editingExisting: Bool { model.selectedServer != nil }
    private var busy: Bool { model.connecting || model.isShuttingDown || model.isManagingCredentials }
    private var onlineCount: Int { model.servers.filter { model.states[$0.id]?.isMonitoring == true }.count }
    private var preparedDraft: ServerDefinition {
        var value = draft
        value.host = value.host.trimmingCharacters(in: .whitespacesAndNewlines)
        value.username = value.username.trimmingCharacters(in: .whitespacesAndNewlines)
        return value
    }
    private var filteredServers: [ServerDefinition] {
        model.servers.filter {
            serverQuery.isEmpty
                || $0.displayName.localizedCaseInsensitiveContains(serverQuery)
                || $0.host.localizedCaseInsensitiveContains(serverQuery)
                || $0.username.localizedCaseInsensitiveContains(serverQuery)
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
                    VStack(spacing: 0) {
                        serverHeader
                        ScrollView {
                            Group {
                                if model.settingsRoute == .hostPanel { hostPanelPage }
                                else { connectionPage }
                            }
                            .frame(maxWidth: SettingsMetrics.maxContentWidth, alignment: .leading)
                            .padding(.horizontal, 32)
                            .padding(.vertical, 24)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                        }
                        if model.settingsRoute == .connection { connectionActions }
                        else { panelActions }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(SettingsPalette.canvas)
        }
        .frame(minWidth: 940, minHeight: 640)
        .foregroundStyle(MonitorColor.text)
        .tint(MonitorColor.mint)
        .onAppear { loadDraft() }
        .onChange(of: model.selectedID) { _, _ in loadDraft() }
        .onChange(of: model.pendingPeerNodeIDForNewServer) { _, peerID in
            if peerID != nil && model.selectedServer == nil { loadDraft() }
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
        .onChange(of: model.settingsRoute) { _, _ in clearPassword() }
        .task(id: saveFeedback) {
            guard case .saved = saveFeedback else { return }
            do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
            saveFeedback = .idle
        }
        .onDisappear { clearPassword() }
        .alert("清除此连接保存的凭据？", isPresented: $confirmForgetCredentials) {
            Button("取消", role: .cancel) {}
            Button("清除", role: .destructive) { model.forgetCredentials?(draft) }
        } message: {
            Text("将断开此连接并删除 App 为它保存的钥匙串凭据。下次连接需要重新认证。")
        }
        .alert("清除旧主机指纹并重新核对？", isPresented: $confirmResetHostTrust) {
            Button("取消", role: .cancel) {}
            Button("清除旧指纹", role: .destructive) { model.resetHostTrust(for: draft) }
        } message: {
            Text("仅在你确认服务器已重装系统或正常更换了 SSH 主机密钥时执行。清除后下次连接会弹出新 SHA256 指纹供你核对确认。")
        }
    }

    // MARK: - Enterprise Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Leave clearance for macOS unified window traffic lights.
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(MonitorColor.mint.opacity(0.16))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(MonitorColor.mint.opacity(0.28), lineWidth: 1)
                        }
                    Image(systemName: "waveform.path.ecg.rectangle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(MonitorColor.mint)
                }
                .frame(width: 30, height: 30)

                VStack(alignment: .leading, spacing: 2) {
                    Text("SSH Mon")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(model.isDemo ? "演示环境 · 样例集群" : "企业级服务器监控控制台")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if !model.servers.isEmpty {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(onlineCount > 0 ? MonitorColor.mint : MonitorColor.secondary.opacity(0.5))
                            .frame(width: 5, height: 5)
                        Text("\(onlineCount)/\(model.servers.count)")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(onlineCount > 0 ? MonitorColor.mint : MonitorColor.secondary)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(SettingsPalette.subtleFill, in: Capsule())
                    .help("当前监控中 \(onlineCount) 台，共 \(model.servers.count) 台服务器")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 38)
            .padding(.bottom, 14)

            SettingsSearchInput(text: $serverQuery)
                .padding(.horizontal, 14)
                .padding(.bottom, 6)

            SettingsSidebarSectionHeader("服务器资产") {
                Button(action: addServer) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MonitorColor.mint)
                        .frame(width: 20, height: 20)
                        .background(MonitorColor.mint.opacity(0.12), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("添加新服务器")
                .accessibilityLabel("添加新服务器")
            }

            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(filteredServers) { server in serverRow(server) }
                    if filteredServers.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(serverQuery.isEmpty ? "尚未添加服务器" : "无匹配服务器",
                                  systemImage: serverQuery.isEmpty ? "server.rack" : "magnifyingglass")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(MonitorColor.text)
                            Text(serverQuery.isEmpty ? "配置 SSH 地址与凭据即可开始实时监控。" : "请尝试其他主机名、IP 或账号关键字。")
                                .font(.system(size: 11))
                                .foregroundStyle(MonitorColor.secondary)
                                .lineSpacing(1.5)
                            if !serverQuery.isEmpty {
                                Button("清除筛选条件") { serverQuery = "" }
                                    .buttonStyle(.link)
                                    .font(.system(size: 11))
                                    .padding(.top, 2)
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .padding(.vertical, 4)
                    }
                    let addingSelected = !editingExisting && model.settingsRoute == .connection
                    SettingsSidebarButton(selected: addingSelected, action: addServer) {
                        HStack(spacing: 10) {
                            SettingsNavIcon(symbol: "plus", tint: MonitorColor.mint, active: addingSelected)
                            Text("添加服务器…")
                                .font(.system(size: 12.5, weight: addingSelected ? .semibold : .medium))
                                .foregroundStyle(addingSelected ? MonitorColor.text : MonitorColor.mint)
                            Spacer(minLength: 0)
                        }
                    }
                    .padding(.top, 2)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }

            Rectangle().fill(SettingsPalette.divider).frame(height: 1).padding(.horizontal, 14)

            // Network & Topology section
            SettingsSidebarSectionHeader("网络与拓扑")
            VStack(spacing: 2) {
                let meshActive = model.settingsRoute == .mesh
                SettingsSidebarButton(selected: meshActive, action: { model.settingsRoute = .mesh }) {
                    HStack(spacing: 10) {
                        SettingsNavIcon(symbol: "network.badge.shield.half.filled", tint: MonitorColor.mint, active: meshActive)
                        Text("组网与设备中心")
                            .font(.system(size: 12.5, weight: meshActive ? .semibold : .regular))
                            .lineLimit(1)
                        Spacer(minLength: 4)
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
                    HStack(spacing: 10) {
                        SettingsNavIcon(symbol: "point.3.connected.trianglepath.dotted", tint: MonitorColor.blue, active: channelsActive)
                        Text("SSH 跳板通道")
                            .font(.system(size: 12.5, weight: channelsActive ? .semibold : .regular))
                        Spacer(minLength: 4)
                        if !model.jumpChannels.isEmpty {
                            Text("\(model.jumpChannels.count)")
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(MonitorColor.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(SettingsPalette.subtleFill, in: Capsule())
                        }
                    }
                }
            }
            .padding(.horizontal, 10)

            // Global Workspace Preferences section
            SettingsSidebarSectionHeader("系统与工作台")
            VStack(spacing: 2) {
                globalSidebarRow(page: .panels, title: "默认悬浮面板", symbol: "macwindow.on.rectangle", tint: MonitorColor.mint)
                globalSidebarRow(page: .strip, title: "统一监控坞", symbol: "rectangle.stack", tint: MonitorColor.blue)
                globalSidebarRow(page: .monitoring, title: "历史与告警策略", symbol: "bell.badge", tint: MonitorColor.copper)
                globalSidebarRow(page: .watch, title: "Apple Watch 共享", symbol: "applewatch", tint: MonitorColor.mint,
                                 badge: model.watchBridge.enabled ? "已开启" : nil)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 14)
        }
        .frame(width: SettingsMetrics.sidebarWidth)
        .background(SettingsPalette.sidebar.ignoresSafeArea())
        .disabled(model.isUpdatingServers || model.isShuttingDown)
    }

    private func globalSidebarRow(page: GlobalSettingsPage, title: String, symbol: String, tint: Color, badge: String? = nil) -> some View {
        let active = model.settingsRoute == .global && model.globalSettingsPage == page
        return SettingsSidebarButton(selected: active, action: { model.showGlobalSettings(page: page) }) {
            HStack(spacing: 10) {
                SettingsNavIcon(symbol: symbol, tint: tint, active: active)
                Text(title)
                    .font(.system(size: 12.5, weight: active ? .semibold : .regular))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let badge {
                    SettingsTagPill(text: badge, tint: MonitorColor.mint)
                }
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

    private func serverRow(_ server: ServerDefinition) -> some View {
        let state = model.states[server.id]
        let selected = model.selectedID == server.id && (model.settingsRoute == .connection || model.settingsRoute == .hostPanel)
        let monitoring = state?.isMonitoring == true
        let connecting = state?.connecting == true
        let status = connecting ? "连接中" : (monitoring ? "监控中" : "未连接")
        let isPeerSelf = server.isPeerSelfHost && server.peerNodeID != nil
        let endpoint = isPeerSelf
            ? "组网对端本机 · 免 sshd"
            : (server.username.isEmpty ? server.host : "\(server.username)@\(server.host)")
        let hasJump = server.jumpChannelID != nil
        let hasMesh = server.peerNodeID != nil

        return SettingsSidebarButton(selected: selected, action: { model.selectServer(server.id) }) {
            HStack(spacing: 10) {
                SettingsNavIcon(
                    symbol: isPeerSelf ? "desktopcomputer" : "server.rack",
                    tint: connecting ? MonitorColor.copper : (monitoring ? MonitorColor.mint : MonitorColor.secondary),
                    active: selected
                )
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(server.displayName)
                            .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                            .lineLimit(1)
                        if hasJump {
                            SettingsTagPill(text: "跳板", tint: MonitorColor.blue)
                        } else if isPeerSelf {
                            SettingsTagPill(text: "直连本机", tint: MonitorColor.mint)
                        } else if hasMesh {
                            SettingsTagPill(text: "组网", tint: MonitorColor.blue)
                        }
                    }
                    Text(endpoint)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Circle()
                    .fill(connecting ? MonitorColor.copper : (monitoring ? MonitorColor.mint : MonitorColor.secondary.opacity(0.4)))
                    .frame(width: 6, height: 6)
                    .accessibilityLabel(status)
            }
        }
        .help("\(server.displayName) · \(endpoint) · \(status)")
    }

    // MARK: - Server Header & Pages

    private var serverHeaderSubtitle: String {
        guard let server = model.selectedServer else {
            if let peerID = draft.peerNodeID {
                let peerName = model.meshController.peer(for: peerID)?.node.displayName ?? peerID
                return "通过组网设备「\(peerName)」安全穿透连接其内网 Linux 服务器。"
            }
            return "通过系统标准 OpenSSH 建立只读采集连接，目标服务器无需部署任何 Agent。"
        }
        if server.isPeerSelfHost, let peerID = server.peerNodeID {
            let peerName = model.meshController.peer(for: peerID)?.node.displayName ?? peerID
            return "组网直连对端本机「\(peerName)」  ·  免开启系统 sshd"
        }
        let userPrefix = server.username.isEmpty ? "" : "\(server.username)@"
        let endpoint = "\(userPrefix)\(server.host):\(server.port)"
        if let jump = model.jumpChannel(for: server) {
            return "\(endpoint)  ·  经由跳板「\(jump.displayName)」"
        }
        if let peerID = server.peerNodeID {
            let peerName = model.meshController.peer(for: peerID)?.node.displayName ?? peerID
            return "\(endpoint)  ·  经由组网入口「\(peerName)」"
        }
        return server.usesSSHConfig ? "\(endpoint)  ·  遵循 ~/.ssh/config" : "\(endpoint)  ·  直接连接"
    }

    private var serverHeader: some View {
        SettingsPageHeader(
            eyebrow: editingExisting ? "服务器资产 / 实例配置" : "服务器资产 / 新建连接",
            title: model.selectedServer?.displayName ?? "添加 Linux 服务器",
            subtitle: serverHeaderSubtitle
        ) {
            HStack(spacing: 12) {
                if editingExisting {
                    Picker("服务器设置页面", selection: $model.settingsRoute) {
                        Text("连接与认证").tag(SettingsRoute.connection)
                        Text("单机面板").tag(SettingsRoute.hostPanel)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 196)
                    .accessibilityLabel("服务器设置页面")

                    SettingsConnectionBadge(connected: model.isMonitoring, connecting: model.connecting)
                } else {
                    SettingsTagPill(text: draft.peerNodeID != nil ? "组网穿透 · 免 Agent" : "OpenSSH · 免 Agent", tint: MonitorColor.mint)
                }
            }
        } navigation: {
            EmptyView()
        }
    }

    private var connectionPage: some View {
        VStack(alignment: .leading, spacing: 22) {
            if editingExisting && model.hostKeyChanged && !(draft.isPeerSelfHost && draft.peerNodeID != nil) {
                SettingsSection(
                    title: "服务器主机密钥已变化（安全拦截）",
                    subtitle: "远端返回的 SSH 主机身份与历史记录不一致。若你刚重装了该服务器系统，请清除旧指纹后重新连接并核对新指纹。",
                    badge: "需人工确认"
                ) {
                    HStack(spacing: 12) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(MonitorColor.copper)
                        Text("为防止中间人攻击，SSH Mon 不会自动覆盖已知主机密钥。确认服务器重装无误后，可安全移除旧记录。")
                            .font(.system(size: 12))
                            .foregroundStyle(MonitorColor.secondary)
                        Spacer(minLength: 8)
                        Button("清除旧指纹并重新核对…", role: .destructive) { confirmResetHostTrust = true }
                            .controlSize(.regular)
                            .disabled(busy)
                    }
                }
            }

            if draft.isPeerSelfHost, let peerID = draft.peerNodeID {
                peerSelfHostSection(peerID: peerID)
            } else {
                standardNetworkRouteSection
                identityAndCredentialsSection
            }

            sessionPolicySection

            if !model.credentialMessage.isEmpty {
                SettingsCallout(text: model.credentialMessage, icon: "key.fill", tint: MonitorColor.mint)
            }

            if !model.diagnostic.isEmpty {
                SettingsDiagnosticView(title: model.connectionMessage, detail: model.diagnostic)
            }
        }
    }

    private func peerSelfHostSection(peerID: String) -> some View {
        let peerStatus = model.meshController.peer(for: peerID)
        let peerLabel = peerStatus?.node.displayName ?? peerID

        return SettingsSection(
            title: "组网本机直连配置",
            subtitle: "通过 SSH Mon 端到端加密 QUIC 通道直接采集对端指标与交互终端。",
            badge: "组网直连本机"
        ) {
            SettingsCallout(
                text: "此条目通过 SSH Mon 组网直连对端电脑本机，无需开启系统 sshd 或输入 SSH 密码。",
                icon: "network.badge.shield.half.filled",
                tint: MonitorColor.mint
            )

            SettingsRow(
                title: "绑定组网节点",
                subtitle: peerStatus.map { "链路状态：\(MeshDaemonController.linkBadgeText(for: $0))  ·  节点 ID：\(peerID)" } ?? "节点 ID：\(peerID)",
                icon: "desktopcomputer"
            ) {
                HStack(spacing: 8) {
                    SettingsTagPill(
                        text: peerStatus?.node.online == true ? "\(peerLabel) · 在线" : "\(peerLabel)",
                        tint: peerStatus?.node.online == true ? MonitorColor.mint : MonitorColor.secondary
                    )
                    Button("前往组网中心…") {
                        model.settingsRoute = .mesh
                    }
                    .controlSize(.regular)
                }
            }

            SettingsCardDivider()

            SettingsField(title: "监控坞显示名称", hint: "可自由修改在桌面监控坞和悬浮窗展示的名称") {
                SettingsTextInput(title: "例如：办公室 Mac mini", text: $draft.name)
            }
        }
    }

    private var standardNetworkRouteSection: some View {
        SettingsSection(
            title: "网络路由与目标端点",
            subtitle: "指定访问该服务器的网络通道、地址与 SSH 端口。",
            badge: draft.peerNodeID != nil ? "组网设备入口" : (draft.jumpChannelID != nil ? "SSH 跳板模式" : (draft.usesSSHConfig ? "SSH Config" : "直连模式"))
        ) {
            SettingsRow(title: "访问通道", subtitle: "内网服务器可绑定 SSH 跳板或组网设备入口，通道异常时严格阻断，绝不静默回退本机局域网。", icon: "point.3.connected.trianglepath.dotted") {
                HStack(spacing: 8) {
                    Picker("服务器访问通道", selection: routeSelection) {
                        Text("直接连接").tag(RouteSelection.direct)
                        if !model.jumpChannels.isEmpty {
                            Divider()
                            ForEach(model.jumpChannels) { channel in
                                Text("SSH 跳板 · \(channel.displayName)").tag(RouteSelection.jump(channel.id))
                            }
                        }
                        if let missingJump = draft.jumpChannelID, !model.jumpChannels.contains(where: { $0.id == missingJump }) {
                            Text("跳板通道不可用，请重新选择").tag(RouteSelection.jump(missingJump))
                        }
                        if !eligibleMeshPeers.isEmpty {
                            Divider()
                            ForEach(eligibleMeshPeers) { peer in
                                let ownerNote = peer.node.isSharedWithMe ? "@\(peer.node.ownerUsername)" : "我的设备"
                                let stateNote = peer.node.online ? "在线" : "离线"
                                Text("组网入口 · \(peer.node.displayName)（\(stateNote) · \(ownerNote)）")
                                    .tag(RouteSelection.meshPeer(peer.node.id))
                            }
                        }
                        if let missingPeer = draft.peerNodeID, !eligibleMeshPeers.contains(where: { $0.node.id == missingPeer }) {
                            Text("组网入口 · \(missingPeer)").tag(RouteSelection.meshPeer(missingPeer))
                        }
                    }
                    .labelsHidden()
                    .frame(width: 248)

                    if draft.peerNodeID != nil {
                        Button("组网中心…") { model.settingsRoute = .mesh }
                            .controlSize(.regular)
                    } else {
                        Button(model.jumpChannels.isEmpty ? "新建跳板…" : "跳板管理…") {
                            model.settingsRoute = .channels
                        }
                        .controlSize(.regular)
                    }
                }
            }

            if let jumpID = draft.jumpChannelID {
                if let jump = model.jumpChannels.first(where: { $0.id == jumpID }) {
                    SettingsCallout(
                        text: "链路拓扑：本机 Mac  ──SSH──▶  \(jump.displayName) (\(jump.username)@\(jump.host):\(jump.port))  ──TCP 转发──▶  目标内网主机。监控与终端各自独立认证并隔离主机指纹。",
                        icon: "arrow.triangle.branch",
                        tint: MonitorColor.blue
                    )
                } else {
                    SettingsCallout(
                        text: "所选跳板通道已不存在，请重新选择有效通道或改回直接连接。",
                        icon: "exclamationmark.triangle.fill",
                        tint: MonitorColor.copper
                    )
                }
            } else if let peerID = draft.peerNodeID {
                if let peer = model.meshController.peer(for: peerID) {
                    SettingsCallout(
                        text: "链路拓扑：本机 Mac  ──组网 (\(MeshDaemonController.linkBadgeText(for: peer)))──▶  \(peer.node.displayName)  ──内网转发──▶  目标服务器。主机指纹与钥匙串凭据按该对端节点独立隔离，且严格阻断直连回退。",
                        icon: "network.badge.shield.half.filled",
                        tint: MonitorColor.mint
                    )
                } else {
                    SettingsCallout(
                        text: "当前绑定的组网设备（\(peerID)）尚未在线或尚未登录组网账号，连接时将通过本地守护进程安全校验。",
                        icon: "network.badge.shield.half.filled",
                        tint: MonitorColor.copper
                    )
                }
            } else {
                SettingsCardDivider()
                SettingsRow(title: "连接解析方式", subtitle: "直接填写 IP/域名，或复用本机 ~/.ssh/config 中的 Host 别名定义。", icon: "doc.text.magnifyingglass") {
                    Picker("连接方式", selection: $draft.usesSSHConfig) {
                        Text("手动指定地址").tag(false)
                        Text("SSH 配置别名").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                }
            }

            SettingsCardDivider()

            HStack(alignment: .top, spacing: 14) {
                SettingsField(title: "显示名称", hint: "选填，用于监控坞展示") {
                    SettingsTextInput(title: "例如：prod-api-01", text: $draft.name)
                }
                .frame(maxWidth: 230)

                SettingsField(title: draft.usesSSHConfig ? "SSH Host 别名" : "目标服务器地址") {
                    SettingsTextInput(
                        title: draft.usesSSHConfig ? "~/.ssh/config 中的 Host" : "IPv4 / IPv6 或域名",
                        text: $draft.host,
                        monospaced: true,
                        invalid: invalidInput == .host
                    )
                }

                SettingsField(title: "SSH 端口") {
                    SettingsPortInput(value: $draft.port, invalid: invalidInput == .port)
                }
                .frame(width: 96)
            }

            if draft.usesSSHConfig && draft.jumpChannelID == nil && draft.peerNodeID == nil {
                SettingsNote(text: "复用 ~/.ssh/config 时，若下方用户名留空且端口保持 22，将自动采用配置文件中的 User 与 Port。")
            }
        }
    }

    private var identityAndCredentialsSection: some View {
        SettingsSection(
            title: "身份认证与凭据保护",
            subtitle: "密码与私钥口令仅通过本地安全管道提交给系统 OpenSSH，可按需存入 macOS 钥匙串。"
        ) {
            SettingsRow(title: "认证方式", icon: "person.badge.key") {
                Picker("认证方式", selection: $draft.authentication) {
                    Text("账号密码").tag(AuthenticationMethod.password)
                    Text("SSH 私钥").tag(AuthenticationMethod.privateKey)
                    Text("SSH Agent").tag(AuthenticationMethod.agent)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 280)
            }

            SettingsCardDivider()

            if draft.authentication == .password {
                HStack(alignment: .top, spacing: 14) {
                    usernameField
                    SettingsField(title: "登录密码", hint: "留空则使用钥匙串或在连接时弹窗") {
                        SettingsPasswordInput(text: $password, invalid: invalidInput == .password)
                            .disabled(model.isDemo)
                    }
                }
                SettingsRow(
                    title: "认证成功后记住密码",
                    subtitle: password.isEmpty
                        ? (model.hasPendingPassword ? "已在内存暂存密码，下次手动开始监控时使用。" : "未填写新密码时，将优先读取已授权的钥匙串凭据。")
                        : "登录验证通过后写入本机钥匙串；未勾选则仅在本次会话有效。",
                    icon: "key.horizontal"
                ) {
                    Toggle("认证成功后记住密码", isOn: $rememberPassword)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(password.isEmpty || model.isDemo)
                }
            } else if draft.authentication == .privateKey {
                HStack(alignment: .top, spacing: 14) {
                    usernameField.frame(maxWidth: 230)
                    SettingsField(title: "本地私钥文件路径", hint: "原地引用，不复制私钥") {
                        HStack(spacing: 8) {
                            SettingsTextInput(title: "~/.ssh/id_ed25519", text: $draft.privateKeyPath, monospaced: true, invalid: invalidInput == .privateKey)
                            Button("选择…") { choosePrivateKey() }
                                .controlSize(.regular)
                        }
                    }
                }
                SettingsNote(text: "加密私钥首次连接时会弹出安全口令窗口，口令可选择保存到本机钥匙串。", icon: "lock.shield")
            } else {
                usernameField
                SettingsNote(text: "自动使用当前 macOS 会话 ssh-agent 已加载的密钥，或遵循 ~/.ssh/config 的 IdentityFile 配置。", icon: "lock.shield")
            }
        }
    }

    private var sessionPolicySection: some View {
        let isPeerSelf = draft.isPeerSelfHost && draft.peerNodeID != nil
        return SettingsSection(
            title: isPeerSelf ? "会话策略" : "会话策略与凭据维护",
            subtitle: isPeerSelf ? "控制组网直连采集首帧超时与 App 启动时自动恢复策略。" : "控制单机连接超时、自动恢复策略与本机钥匙串记录。"
        ) {
            SettingsRow(title: isPeerSelf ? "连接超时阈值" : "SSH 超时阈值", subtitle: "建连握手与首帧监控数据等待上限（5–300 秒，默认 30 秒）。", icon: "timer") {
                HStack(spacing: 8) {
                    SettingsPortInput(value: $draft.connectionTimeoutSeconds, invalid: invalidInput == .timeout, title: "超时秒数")
                        .frame(width: 76)
                    Text("秒")
                        .font(.system(size: 12))
                        .foregroundStyle(MonitorColor.secondary)
                }
            }

            if !isPeerSelf {
                SettingsCardDivider()

                SettingsRow(title: "使用已保存的钥匙串凭据", subtitle: "凭据轮换或过期时可临时关闭以重新输入密码，不会删除原记录。", icon: "key.viewfinder") {
                    Toggle("使用已保存的凭据", isOn: $model.useSavedCredentials)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(!password.isEmpty)
                }
            }

            SettingsCardDivider()

            SettingsRow(
                title: "App 启动时自动恢复监控",
                subtitle: editingExisting ? "启动后自动恢复采集连接；需要人工交互时安全暂停。" : "保存此服务器配置后即可启用自动恢复。",
                icon: "arrow.clockwise.circle"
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

            if editingExisting && !isPeerSelf {
                SettingsCardDivider()
                SettingsRow(title: "主机指纹信任重置", subtitle: "服务器重装系统或更换 SSH 密钥后，移除本地 known_hosts 中的旧身份记录。", icon: "checkmark.shield") {
                    Button("重置信任的主机指纹…") { confirmResetHostTrust = true }
                        .controlSize(.regular)
                        .disabled(model.servers.first(where: { $0.id == draft.id }) != draft || model.isShuttingDown || model.isManagingCredentials)
                }
                SettingsCardDivider()
                SettingsRow(title: "钥匙串凭据清理", subtitle: "断开当前服务器并移除 App 为其保存的密码或私钥口令。", icon: "trash") {
                    Button("清除已保存凭据…", role: .destructive) { confirmForgetCredentials = true }
                        .controlSize(.regular)
                        .disabled(model.servers.first(where: { $0.id == draft.id }) != draft || model.isShuttingDown || model.isManagingCredentials)
                }
            }
        }
    }

    private var usernameField: some View {
        let optionalInConfig = draft.usesSSHConfig && draft.jumpChannelID == nil && draft.peerNodeID == nil
        return SettingsField(title: "登录用户名", hint: optionalInConfig ? "可留空" : nil) {
            SettingsTextInput(
                title: optionalInConfig ? "沿用 SSH 配置" : "例如：ubuntu / root",
                text: $draft.username,
                monospaced: true,
                invalid: invalidInput == .username
            )
        }
    }

    private var connectionActions: some View {
        VStack(spacing: 0) {
            if let validation {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(MonitorColor.copper)
                    Text(validation)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(MonitorColor.copper)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 32)
                .padding(.vertical, 9)
                .background(MonitorColor.copper.opacity(0.09))
                .overlay(alignment: .top) { Rectangle().fill(MonitorColor.copper.opacity(0.25)).frame(height: 1) }
            }
            SettingsFooterBar {
                if editingExisting {
                    Menu {
                        Button("独立显示悬浮面板") { if let id = model.selectedID { model.showPanel(for: id) } }
                        Divider()
                        Button("删除此服务器", role: .destructive) { model.delete(server: draft) }
                    } label: {
                        Label("操作", systemImage: "ellipsis.circle")
                            .font(.system(size: 12))
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.large)
                    .fixedSize()
                    .disabled(busy)
                    .accessibilityLabel("服务器操作")
                }

                connectionFeedback
                    .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)

                if model.connecting || model.isMonitoring {
                    Button(model.isMonitoring ? "断开连接" : "取消连接") { model.disconnect() }
                        .controlSize(.large)
                }
                Button("保存配置") { save(connect: false) }
                    .controlSize(.large)
                    .disabled(busy)
                Button(model.isMonitoring ? "保存并重连" : (editingExisting ? "保存并监控" : "添加并监控")) { save(connect: true) }
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy)
            }
        }
    }

    @ViewBuilder private var connectionFeedback: some View {
        HStack(spacing: 7) {
            if model.connecting {
                ProgressView().controlSize(.small)
                Text("正在建立 SSH 会话…").foregroundStyle(MonitorColor.secondary)
            } else if case .saving = saveFeedback {
                ProgressView().controlSize(.small)
                Text("正在应用配置…").foregroundStyle(MonitorColor.secondary)
            } else if case .saved = saveFeedback {
                Label("配置已保存", systemImage: "checkmark.circle.fill").foregroundStyle(MonitorColor.mint)
            } else {
                Label(editingExisting ? "凭据受 macOS 钥匙串保护" : "纯 SSH 只读采集 · 远端零依赖", systemImage: "checkmark.shield")
                    .foregroundStyle(MonitorColor.secondary)
            }
        }
        .font(.system(size: 11.5))
        .lineLimit(1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: saveFeedback)
    }

    @ViewBuilder private var hostPanelPage: some View {
        if editingExisting {
            VStack(alignment: .leading, spacing: 22) {
                SettingsSection(title: "面板样式策略", subtitle: "可跟随全局默认样式，或为此服务器单独定制布局与模块。") {
                    SettingsRow(
                        title: "跟随全局默认面板样式",
                        subtitle: model.selectedPanelUsesDefaults ? "当前继承全局默认外观与模块顺序。" : "已启用单机独立样式；开启此开关将恢复为全局默认。",
                        icon: "square.on.square"
                    ) {
                        Toggle("使用默认面板", isOn: Binding(get: { model.selectedPanelUsesDefaults }, set: { model.setSelectedPanelUsesDefaults($0) }))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    if model.selectedPanelUsesDefaults {
                        SettingsCardDivider()
                        HStack {
                            Text("如需统一修改所有默认服务器的展示风格，请前往全局面板设置。")
                                .font(.system(size: 11.5))
                                .foregroundStyle(MonitorColor.secondary)
                            Spacer()
                            Button("打开全局默认面板 →") { model.showGlobalSettings(page: .panels) }
                                .controlSize(.small)
                        }
                    }
                }

                PanelPreferencesEditor(preferences: model.preferences) { update in model.updatePreferences(update) }
                    .disabled(model.selectedPanelUsesDefaults)
                    .opacity(model.selectedPanelUsesDefaults ? 0.65 : 1)

                SettingsSection(title: "桌面坐标维护", subtitle: "浮窗坐标按服务器独立记忆，不随默认样式覆盖。") {
                    SettingsRow(title: "独立浮窗屏幕位置", subtitle: "浮窗移出屏幕或更换显示器布局后，可一键复位到主屏边缘。", icon: "scope") {
                        Button("重置此面板位置") { model.resetPosition?() }
                            .controlSize(.regular)
                    }
                }
            }
        }
    }

    private var panelActions: some View {
        SettingsFooterBar {
            SettingsSaveNote(text: model.selectedPanelUsesDefaults ? "当前继承全局默认设置" : "单机面板样式已自动保存")
            Spacer()
            Button("在桌面独立显示此服务器") { if let id = model.selectedID { model.showPanel(for: id) } }
                .buttonStyle(SettingsPrimaryButtonStyle())
        }
    }

    // MARK: - Actions

    private func addServer() {
        clearPassword(); serverQuery = ""; model.selectServer(nil)
        draft = ServerDefinition(authentication: .password, usesSSHConfig: false)
        validation = nil; invalidInput = nil; saveFeedback = .idle
    }
    private func loadDraft() {
        clearPassword(); validation = nil; invalidInput = nil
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
            if (!server.isPeerSelfHost && server.host.isEmpty) || server.host.hasPrefix("-") || server.host.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "\0" }) { invalidInput = .host }
            else if !(1...65535).contains(server.port) { invalidInput = .port }
            else if !(5...300).contains(server.connectionTimeoutSeconds) { invalidInput = .timeout }
            else if (!server.usesSSHConfig || server.jumpChannelID != nil || server.peerNodeID != nil) && !server.isPeerSelfHost && server.username.isEmpty { invalidInput = .username }
            else { invalidInput = .privateKey }
            return
        }
        guard password.utf8.count <= 1_023, !password.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" }) else {
            validation = "密码过长或包含 SSH 密码输入不支持的换行字符。"; invalidInput = .password; return
        }
        let submission = (!server.isPeerSelfHost && draft.authentication == .password && !password.isEmpty)
            ? PasswordSubmission(host: server.host, username: server.username, password: password, remember: rememberPassword) : nil
        clearPassword(); saveFeedback = .saving(server.id)
        model.save(server: server, connect: connect, password: submission)
    }
    private func clearPassword() { password = ""; rememberPassword = false }
    private func choosePrivateKey() {
        let picker = NSOpenPanel()
        picker.title = "选择 SSH 私钥"; picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false; picker.showsHiddenFiles = true
        picker.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if picker.runModal() == .OK, let url = picker.url { draft.privateKeyPath = url.path }
    }
}

// MARK: - Enterprise SSH Jump Channels Console

private struct SSHJumpChannelsView: View {
    @ObservedObject var model: AppModel
    @State private var draft = SSHJumpChannel()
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

    private var busy: Bool { model.isUpdatingServers || model.isShuttingDown || testing }
    private var existing: Bool { model.jumpChannels.contains { $0.id == draft.id } }
    private var prepared: SSHJumpChannel {
        var value = draft
        value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.host = value.host.trimmingCharacters(in: .whitespacesAndNewlines)
        value.username = value.username.trimmingCharacters(in: .whitespacesAndNewlines)
        return value
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsPageHeader(
                eyebrow: "网络与拓扑 / 访问通道",
                title: "SSH 跳板通道",
                subtitle: "管理可复用的企业堡垒机与公网跳板。同一通道可关联多台内网主机，主机指纹与凭据按通道严格隔离。"
            ) {
                Button {
                    draft = SSHJumpChannel(); validation = nil; testResult = ""; model.channelMessage = ""
                } label: {
                    Label("新建通道", systemImage: "plus")
                }
                .controlSize(.large)
                .disabled(busy)
            } navigation: {
                EmptyView()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    // Directory Card
                    SettingsSection(
                        title: "已注册跳板目录",
                        subtitle: model.jumpChannels.isEmpty ? "尚未创建跳板通道。" : "点击条目即可在下方检视器中编辑或验证连通性。",
                        badge: "\(model.jumpChannels.count) 条通道"
                    ) {
                        if model.jumpChannels.isEmpty {
                            HStack(spacing: 12) {
                                SettingsNavIcon(symbol: "point.3.connected.trianglepath.dotted", tint: MonitorColor.blue, size: 28)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("暂无 SSH 跳板通道")
                                        .font(.system(size: 13, weight: .medium))
                                    Text("填写一台本机可达且能访问目标内网的 SSH 主机，保存后即可在多台服务器中复用。")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(MonitorColor.secondary)
                                }
                            }
                            .padding(.vertical, 4)
                        } else {
                            VStack(spacing: 6) {
                                ForEach(model.jumpChannels) { channel in
                                    let isSelected = channel.id == draft.id
                                    let count = model.channelUseCount(channel.id)
                                    SettingsSidebarButton(selected: isSelected, action: {
                                        draft = channel; validation = nil; testResult = ""; model.channelMessage = ""
                                    }) {
                                        HStack(spacing: 12) {
                                            SettingsNavIcon(symbol: "network", tint: MonitorColor.blue, active: isSelected, size: 26)
                                            VStack(alignment: .leading, spacing: 3) {
                                                HStack(spacing: 8) {
                                                    Text(channel.displayName)
                                                        .font(.system(size: 13, weight: .semibold))
                                                    SettingsTagPill(text: authLabel(channel.authentication), tint: MonitorColor.secondary)
                                                }
                                                Text("\(channel.username)@\(channel.host):\(String(channel.port))")
                                                    .font(.system(size: 11.5, design: .monospaced))
                                                    .foregroundStyle(MonitorColor.secondary)
                                                    .lineLimit(1)
                                                    .truncationMode(.middle)
                                            }
                                            Spacer(minLength: 8)
                                            SettingsTagPill(
                                                text: count > 0 ? "\(count) 台服务器关联" : "未关联",
                                                tint: count > 0 ? MonitorColor.mint : MonitorColor.secondary
                                            )
                                        }
                                        .padding(.vertical, 2)
                                    }
                                    .disabled(busy)
                                }
                            }
                        }
                    }

                    // Inspector Editor Card
                    SettingsSection(
                        title: existing ? "编辑跳板通道 · \(draft.displayName)" : "新建 SSH 跳板通道",
                        subtitle: "监控与交互式终端将分别建立独立的跳板 ControlMaster，互不抢占连接。",
                        badge: existing ? "编辑模式" : "新建草稿"
                    ) {
                        HStack(alignment: .top, spacing: 14) {
                            SettingsField(title: "通道名称", hint: "便于识别不同内网") {
                                SettingsTextInput(title: "例如：北京办公网 / 生产堡垒机", text: $draft.name)
                            }
                            .frame(maxWidth: 240)

                            SettingsField(title: "跳板机地址") {
                                SettingsTextInput(title: "公网 IP 或域名", text: $draft.host, monospaced: true)
                            }

                            SettingsField(title: "SSH 端口") {
                                SettingsPortInput(value: $draft.port)
                            }
                            .frame(width: 96)
                        }

                        SettingsCardDivider()

                        SettingsRow(title: "跳板认证方式", icon: "lock.shield") {
                            Picker("跳板认证方式", selection: $draft.authentication) {
                                Text("账号密码").tag(SSHAuthenticationMethod.password)
                                Text("SSH 私钥").tag(SSHAuthenticationMethod.privateKey)
                                Text("SSH Agent").tag(SSHAuthenticationMethod.automatic)
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .frame(width: 280)
                        }

                        if draft.authentication == .privateKey {
                            HStack(alignment: .top, spacing: 14) {
                                SettingsField(title: "跳板用户名") {
                                    SettingsTextInput(title: "例如：relay / jumpuser", text: $draft.username, monospaced: true)
                                }
                                .frame(maxWidth: 240)

                                SettingsField(title: "私钥文件") {
                                    HStack(spacing: 8) {
                                        SettingsTextInput(title: "~/.ssh/id_ed25519", text: $draft.identityFile, monospaced: true)
                                        Button("选择…") { chooseKey() }.controlSize(.regular)
                                    }
                                }
                            }
                        } else {
                            SettingsField(title: "跳板用户名") {
                                SettingsTextInput(title: "例如：relay / deploy", text: $draft.username, monospaced: true)
                            }
                        }

                        SettingsNote(
                            text: "跳板密码或私钥口令在测试或首次连接时安全弹出输入，可选择记住到本机钥匙串；绝不会把目标服务器密码发给跳板。",
                            icon: "key.horizontal"
                        )

                        if model.channelUseCount(draft.id) > 0 {
                            SettingsCallout(
                                text: "当前有 \(model.channelUseCount(draft.id)) 台服务器绑定此通道。保存修改会自动断开已关联的监控与终端会话，重连时生效。",
                                icon: "arrow.triangle.2.circlepath",
                                tint: MonitorColor.copper
                            )
                        }
                    }
                    .disabled(busy)

                    if !testResult.isEmpty {
                        SettingsCallout(
                            text: testResult,
                            icon: testing ? "network" : (testSucceeded ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"),
                            tint: testing ? MonitorColor.blue : (testSucceeded ? MonitorColor.mint : MonitorColor.copper)
                        )
                    }

                    if !model.channelMessage.isEmpty {
                        SettingsCallout(text: model.channelMessage, icon: "info.circle.fill", tint: MonitorColor.mint)
                    }
                }
                .frame(maxWidth: SettingsMetrics.maxContentWidth, alignment: .leading)
                .padding(.horizontal, 32)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }

            VStack(spacing: 0) {
                if let validation {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(MonitorColor.copper)
                        Text(validation).font(.system(size: 12, weight: .medium)).foregroundStyle(MonitorColor.copper)
                        Spacer()
                    }
                    .padding(.horizontal, 32)
                    .padding(.vertical, 9)
                    .background(MonitorColor.copper.opacity(0.09))
                    .overlay(alignment: .top) { Rectangle().fill(MonitorColor.copper.opacity(0.25)).frame(height: 1) }
                }

                SettingsFooterBar {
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
                            Label("维护", systemImage: "ellipsis.circle")
                                .font(.system(size: 12))
                        }
                        .menuStyle(.borderedButton)
                        .controlSize(.large)
                        .fixedSize()
                        .disabled(busy)
                    }

                    Spacer()

                    if testing {
                        ProgressView().controlSize(.small)
                        Button("取消测试") { stopTest() }.controlSize(.large)
                    } else {
                        Button("测试跳板认证") { test() }
                            .controlSize(.large)
                            .disabled(busy || model.isDemo || !model.jumpChannels.contains(prepared))
                            .help("先保存通道配置，再验证跳板 SSH 登录")
                    }

                    Button(model.isUpdatingServers ? "正在保存…" : (existing ? "保存修改" : "创建通道")) {
                        validation = prepared.validationMessage
                        if validation == nil { draft = prepared; model.saveJumpChannel(prepared) }
                    }
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy)
                }
            }
        }
        .onAppear {
            if draft.host.isEmpty, let first = model.jumpChannels.first { draft = first }
        }
        .onChange(of: draft) { _, _ in validation = nil; testResult = ""; testSucceeded = false }
        .onDisappear { stopTest() }
        .alert("删除此跳板通道？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("取消", role: .cancel) { deleting = nil }
            Button("删除", role: .destructive) {
                if let value = deleting { model.deleteJumpChannel(value); draft = model.jumpChannels.first { $0.id != value.id } ?? SSHJumpChannel() }
                deleting = nil
            }
        } message: { Text("将永久移除该通道配置，并清理保存在钥匙串中的跳板凭据。") }
        .alert("清除此通道保存的凭据？", isPresented: Binding(get: { forgettingCredentials != nil }, set: { if !$0 { forgettingCredentials = nil } })) {
            Button("取消", role: .cancel) { forgettingCredentials = nil }
            Button("清除", role: .destructive) {
                if let value = forgettingCredentials { model.forgetJumpChannelCredentials(value) }
                forgettingCredentials = nil
            }
        } message: { Text("将断开关联会话并删除钥匙串中的跳板密码或私钥口令，通道配置与服务器绑定关系保留。") }
        .alert("重置此跳板的主机指纹？", isPresented: Binding(get: { resettingHostTrust != nil }, set: { if !$0 { resettingHostTrust = nil } })) {
            Button("取消", role: .cancel) { resettingHostTrust = nil }
            Button("清除旧指纹", role: .destructive) {
                if let value = resettingHostTrust { model.resetJumpChannelHostTrust(value) }
                resettingHostTrust = nil
            }
        } message: { Text("仅在跳板机重装或正常更换 SSH 主机密钥后使用。下次连接将重新提示核对 SHA256 指纹。") }
    }

    private func authLabel(_ method: SSHAuthenticationMethod) -> String {
        switch method {
        case .password: return "密码"
        case .privateKey: return "私钥"
        case .automatic: return "Agent"
        }
    }

    private func chooseKey() {
        let picker = NSOpenPanel(); picker.title = "选择跳板 SSH 私钥"
        picker.canChooseDirectories = false; picker.allowsMultipleSelection = false; picker.showsHiddenFiles = true
        picker.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if picker.runModal() == .OK, let url = picker.url { draft.identityFile = url.path }
    }

    private func test() {
        validation = prepared.validationMessage
        guard validation == nil else { return }
        testing = true; testSucceeded = false; testResult = "正在连接并验证跳板机 SSH 身份…"
        let channel = prepared, scope = UUID(); testScope = scope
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
                    : "跳板 SSH 认证通过。现在可在「服务器资产」中将内网主机绑定到此通道。"
            } catch {
                guard !Task.isCancelled, testScope == scope else { return }
                testConnection?.cancel()
                testSucceeded = false
                testResult = SSHOutputSanitizer.clean(error.localizedDescription)
            }
        }
    }

    private func stopTest() {
        testTask?.cancel(); testTask = nil; testConnection?.cancel(); testConnection = nil
        model.presenter.cancel(hostID: testScope); testScope = UUID(); testing = false
    }
}
