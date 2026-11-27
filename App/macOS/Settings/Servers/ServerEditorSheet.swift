import SwiftUI
import SSHMonCore

struct ServerEditorSheet: View {
    var model: AppModel
    @Binding var connectionSubTab: ConnectionSubTab
    let addServerResetRevision: Int
    let onClose: () -> Void
    let onSaved: () -> Void
    let onRequestResetTrust: (ServerDefinition) -> Void
    let onRequestForgetCredentials: (ServerDefinition) -> Void
    let onRequestDeleteServer: (ServerDefinition) -> Void

    @State private var draft: ServerDefinition
    @State private var password = ""
    @State private var rememberPassword = false
    @State private var validation: String?
    @State private var invalidInput: ConnectionInput?
    @State private var saveFeedback: ConnectionSaveFeedback = .idle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        model: AppModel,
        connectionSubTab: Binding<ConnectionSubTab>,
        addServerResetRevision: Int,
        onClose: @escaping () -> Void,
        onSaved: @escaping () -> Void,
        onRequestResetTrust: @escaping (ServerDefinition) -> Void,
        onRequestForgetCredentials: @escaping (ServerDefinition) -> Void,
        onRequestDeleteServer: @escaping (ServerDefinition) -> Void
    ) {
        self.model = model
        self._connectionSubTab = connectionSubTab
        self.addServerResetRevision = addServerResetRevision
        self.onClose = onClose
        self.onSaved = onSaved
        self.onRequestResetTrust = onRequestResetTrust
        self.onRequestForgetCredentials = onRequestForgetCredentials
        self.onRequestDeleteServer = onRequestDeleteServer
        self._draft = State(initialValue: Self.makeInitialDraft(for: model))
    }

    private static func makeInitialDraft(for model: AppModel) -> ServerDefinition {
        if let existing = model.selectedServer { return existing }
        var fresh = ServerDefinition(authentication: .password, usesSSHConfig: false)
        if let peerID = model.pendingPeerNodeIDForNewServer {
            fresh.peerNodeID = peerID
            fresh.isPeerSelfHost = false
            fresh.usesSSHConfig = false
        }
        return fresh
    }

    private var editingExisting: Bool { model.selectedServer != nil }
    private var busy: Bool { model.connecting || model.isShuttingDown || model.isManagingCredentials }
    private var isSelectedServerOnline: Bool { ServerFleetStatus.isSelectedServerOnline(in: model) }
    private var isPeerSelf: Bool { draft.isPeerSelfHost && draft.peerNodeID != nil }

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

    var body: some View {
        SettingsModalSheet(
            title: editingExisting ? cleanLabel(model.selectedServer?.displayName ?? draft.displayName) : "添加服务器",
            width: 560,
            onClose: { clearPassword(); onClose() }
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
                connectionTabContent
            case .panel:
                if editingExisting {
                    ServerInspectorPanelSection(model: model)
                }
            case .security:
                VStack(alignment: .leading, spacing: 12) {
                    hostKeyChangedInspectorCard
                    ServerInspectorSecuritySection(
                        model: model,
                        draft: preparedDraft,
                        editingExisting: editingExisting,
                        busy: busy,
                        hasTypedPassword: !password.isEmpty,
                        password: password,
                        onRequestResetTrust: onRequestResetTrust,
                        onRequestForgetCredentials: onRequestForgetCredentials,
                        onRequestDeleteServer: onRequestDeleteServer
                    )
                }
            }
        } footer: {
            ServerEditorFooterBar(
                model: model,
                editingExisting: editingExisting,
                isSelectedServerOnline: isSelectedServerOnline,
                isDraftDirty: isDraftDirty,
                busy: busy,
                validation: validation,
                saveFeedback: saveFeedback,
                onSaveOnly: { save(connect: false) },
                onSaveAndConnect: { save(connect: true) }
            )
        }
        .onAppear { loadDraft() }
        .onDisappear { clearPassword() }
        .onChange(of: model.selectedID) { _, _ in loadDraft() }
        .onChange(of: addServerResetRevision) { _, _ in loadDraft() }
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
        .task(id: saveFeedback) {
            guard case .saved = saveFeedback else { return }
            do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
            saveFeedback = .idle
        }
    }

    private var connectionTabContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            hostKeyChangedInspectorCard

            if draft.isPeerSelfHost, let peerID = draft.peerNodeID {
                peerSelfSection(peerID: peerID)
            } else {
                ServerInspectorRouteSection(model: model, draft: $draft, invalidInput: invalidInput)
                ServerInspectorEngineSection(draft: $draft)
            }

            ServerInspectorAuthSection(
                model: model,
                draft: $draft,
                password: $password,
                rememberPassword: $rememberPassword,
                editingExisting: editingExisting,
                invalidInput: invalidInput
            )

            if !isPeerSelf {
                ServerInspectorDiagnosticCard(model: model, draft: preparedDraft, password: password)
                ServerInspectorPortForwardsSection(model: model, draft: $draft, editingExisting: editingExisting)
            }

            if !model.credentialMessage.isEmpty {
                SettingsCallout(text: model.credentialMessage, icon: "key.fill", tint: MonitorColor.mint)
            }
            if !model.diagnostic.isEmpty {
                SettingsDiagnosticView(title: model.connectionMessage, detail: model.diagnostic)
            }
        }
    }

    @ViewBuilder
    private var hostKeyChangedInspectorCard: some View {
        if editingExisting && model.hostKeyChanged && !isPeerSelf {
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
                    Button("清除旧指纹并重新核对…", role: .destructive) { onRequestResetTrust(draft) }
                        .controlSize(.small).fixedSize().disabled(busy)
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

    private func peerSelfSection(peerID: String) -> some View {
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
                    Button("组网…") { model.settingsRoute = .mesh }.controlSize(.small).fixedSize()
                }
            }
            SettingsCardDivider()
            SettingsInspectorRow("显示名称") {
                SettingsTextInput(title: "例如：办公室 Mac mini", text: $draft.name).frame(width: 192)
            }
        }
    }

    private func loadDraft() {
        clearPassword()
        validation = nil
        invalidInput = nil
        switch saveFeedback { case .saving: break; default: saveFeedback = .idle }
        draft = Self.makeInitialDraft(for: model)
    }

    private func clearPassword() {
        password = ""
        rememberPassword = false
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
        if let forwardError = server.portForwards.first(where: { $0.enabled && $0.validationMessage != nil })?.validationMessage {
            connectionSubTab = .auth
            if model.settingsRoute == .hostPanel { model.settingsRoute = .connection }
            validation = "端口转发规则无效：\(forwardError)"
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
        onSaved()
    }
}
