import SwiftUI
import AppKit
import SSHMonCore

extension SettingsView {
    // MARK: - On-Demand Server Configuration Sheet

    var serverEditorSheet: some View {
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
    var hostKeyChangedInspectorCard: some View {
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

    var inspectorConnectionTab: some View {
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

    func inspectorPeerSelfSection(peerID: String) -> some View {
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

    var routeSelection: Binding<RouteSelection> {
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

    var eligibleMeshPeers: [MeshPeerRuntimeStatus] {
        model.meshController.status.peers.filter {
            $0.node.canActAsSubnetEntry || $0.node.id == draft.peerNodeID
        }
    }

    var routeBadgeText: String {
        if draft.peerNodeID != nil { return "组网入口" }
        if draft.jumpChannelID != nil { return "SSH 跳板" }
        return draft.usesSSHConfig ? "SSH Config" : "直连"
    }

    var inspectorNetworkRouteGroup: some View {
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

    func routeChainBanner(hopName: String, tint: Color, manageTitle: String, action: @escaping () -> Void) -> some View {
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

    var inspectorAuthenticationGroup: some View {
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

    var inspectorSessionRecoveryGroup: some View {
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

            SettingsCardDivider()

            if draft.peerNodeID == nil {
                VStack(alignment: .leading, spacing: 8) {
                    Text("建立 SSH 连接 TUN 策略")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(MonitorColor.text)
                    Text("仅作用于本机建立外层 SSH 通道（跳板机模式下仅影响第一跳），绝不干预连上后远端终端内部的网络与 TUN 配置")
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.secondary)
                    SettingsSegmentedBar(
                        options: [
                            (label: "跟随全局", value: SSHTUNBypassPolicy.inherit),
                            (label: "绕过 TUN", value: SSHTUNBypassPolicy.bypass),
                            (label: "允许走 TUN", value: SSHTUNBypassPolicy.allowTUN)
                        ],
                        selection: $draft.tunBypassPolicy
                    )
                }
            } else {
                SettingsNote(
                    text: "组网节点外层链路遵循「组网与设备中心」中的 TUN 绕过开关；连上后对端终端网络按对端本机配置运行，不干预。",
                    icon: "network"
                )
            }
        }
    }

    @ViewBuilder
    var inspectorPanelTab: some View {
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

    var inspectorSecurityTab: some View {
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

    var inspectorStickyFooter: some View {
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

    var primarySaveCTATitle: String {
        if isSelectedServerOnline { return "保存并重连" }
        return editingExisting ? "保存并监控" : "添加并监控"
    }

    @ViewBuilder
    var inspectorStatusIndicator: some View {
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

    func save(connect: Bool) {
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

    func choosePrivateKey() {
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
