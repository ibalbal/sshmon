import SwiftUI
import SSHMonCore
import SSHMonSSHMac

extension EnvironmentValues {
    @Entry var sshKeyWriteEditor: SSHKeyWriteEditor?
    @Entry var serverEditorBinding: AirTTYMacEditorBinding?
}

struct ServerEditorSheet: View {
    @State private var editor: AirTTYMacEditorBinding?
    private struct NestedJumpSheetItem: Identifiable {
        let id = UUID()
        let channel: SSHJumpChannel
    }

    var model: AppModel
    @Binding var connectionSubTab: ConnectionSubTab
    let addServerResetRevision: Int
    var embeddedInSystemSheet: Bool = true
    let onClose: () -> Void
    let onSaved: () -> Void
    let onOpenTrustList: () -> Void
    let onRequestForgetCredentials: (ServerDefinition) -> Void
    let onRequestDeleteServer: (ServerDefinition) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draft: ServerDefinition
    @State private var password = ""
    @State private var passphrase = ""
    @State private var rememberPassword = false
    @State private var saveAsIdentity = false
    @State private var newIdentityName = ""
    @State private var restoreAtLaunch: Bool
    @State private var advancedExpanded = false
    @State private var creationStep = SettingsCreationStep.setup
    @State private var nestedJumpSheet: NestedJumpSheetItem?
    @State private var pendingSavedJumpChannel: SSHJumpChannel?
    @State private var validation: String?
    @State private var invalidInput: ConnectionInput?
    @State private var invalidSelectorField: IdentitySelectorInvalidField?
    @State private var saveFeedback: ConnectionSaveFeedback = .idle

    init(
        model: AppModel, connectionSubTab: Binding<ConnectionSubTab>, addServerResetRevision: Int,
        embeddedInSystemSheet: Bool = true,
        onClose: @escaping () -> Void, onSaved: @escaping () -> Void,
        onOpenTrustList: @escaping () -> Void,
        onRequestForgetCredentials: @escaping (ServerDefinition) -> Void,
        onRequestDeleteServer: @escaping (ServerDefinition) -> Void
    ) {
        self.model = model; self._connectionSubTab = connectionSubTab
        self.addServerResetRevision = addServerResetRevision
        self.embeddedInSystemSheet = embeddedInSystemSheet
        self.onClose = onClose; self.onSaved = onSaved
        self.onOpenTrustList = onOpenTrustList
        self.onRequestForgetCredentials = onRequestForgetCredentials
        self.onRequestDeleteServer = onRequestDeleteServer
        self._draft = State(initialValue: Self.makeInitialDraft(for: model))
        self._restoreAtLaunch = State(initialValue: model.selectedServer.map { model.restoreHostIDs.contains($0.id) } ?? false)
    }

    var editingExisting: Bool { model.selectedServer != nil }
    private var busy: Bool { model.connecting || model.isShuttingDown || model.isManagingCredentials }
    private var isSelectedServerOnline: Bool { ServerFleetStatus.isSelectedServerOnline(in: model) }
    private var isPeerSelf: Bool { draft.isPeerSelfHost && draft.peerNodeID != nil }
    private var persistedRestoreAtLaunch: Bool {
        model.selectedServer.map { model.restoreHostIDs.contains($0.id) } ?? false
    }

    private var preparedDraft: ServerDefinition {
        Self.prepareDraft(draft, for: model)
    }

    private var isDraftDirty: Bool {
        if !password.isEmpty || !passphrase.isEmpty || saveAsIdentity { return true }
        if restoreAtLaunch != persistedRestoreAtLaunch { return true }
        guard let selected = model.selectedServer else { return false }
        return preparedDraft != selected
    }

    var body: some View {
        // Swap inline instead of stacking a second native macOS `.sheet` (`sheets.md › Best practices`).
        Group {
            if let item = nestedJumpSheet {
                SSHJumpChannelEditorSheet(
                    model: model, initialChannel: item.channel, embeddedInSystemSheet: embeddedInSystemSheet,
                    onClose: { nestedJumpSheet = nil }, onSaved: { nestedJumpSheet = nil },
                    onSavedChannel: applySavedJumpChannel, onOpenTrustList: onOpenTrustList
                )
            } else {
                SettingsModalSheet(
                    title: editingExisting ? cleanLabel(model.selectedServer?.displayName ?? draft.displayName) : "添加服务器",
                    creationIcon: editingExisting ? nil : "server.rack",
                    creationStep: editingExisting ? nil : creationStep,
                    embeddedInSystemSheet: embeddedInSystemSheet,
                    onClose: { clearSecrets(); onClose() }
                ) {
                    if editingExisting {
                        Text(isSelectedServerOnline ? "运行中" : (model.connecting ? "连接中" : "未连接"))
                            .font(.system(size: 11.5)).foregroundStyle(MonitorColor.secondary)
                    }
                } content: {
                    if editingExisting {
                        ServerEditorInspectorPage(
                            model: model, tab: inspectorTabBinding, draft: preparedDraft,
                            busy: busy, hasTypedPassword: !password.isEmpty, onOpenTrustList: onOpenTrustList,
                            onRequestForgetCredentials: { if currentEditor() { onRequestForgetCredentials($0) } },
                            onRequestDeleteServer: { if currentEditor() { onRequestDeleteServer($0) } }
                        ) { connectionTabContent }
                    } else {
                        SettingsCreationProgress(first: "连接目标", second: "认证与保存", step: creationStep)
                        connectionTabContent
                    }
                } footer: { footerBar }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: nestedJumpSheet?.id)
        .interactiveDismissDisabled(nestedJumpSheet != nil || busy)
        .environment(\.serverEditorBinding, editor)
        .environment(\.sshKeyWriteEditor, editor.map { original in
            SSHKeyWriteEditor(original: original, current: { editor }, renew: { editor = $0 })
        })
        .onAppear { loadDraft() }
        .onDisappear { clearSecrets() }
        .onChange(of: model.selectedID) { _, _ in loadDraft() }
        .onChange(of: addServerResetRevision) { _, _ in loadDraft() }
        .onChange(of: model.pendingPeerNodeIDForNewServer) { _, peerID in
            if peerID != nil && model.selectedServer == nil { loadDraft() }
        }
        .onChange(of: draft.jumpChannelID) { _, value in if value != nil { draft.usesSSHConfig = false } }
        .onChange(of: draft.peerNodeID) { _, value in if value != nil { draft.usesSSHConfig = false } }
        .onChange(of: draft) { _, _ in
            validation = nil; invalidInput = nil
            if invalidSelectorField != .newIdentityName { invalidSelectorField = nil }
            if case .saved = saveFeedback, preparedDraft != model.selectedServer { saveFeedback = .idle }
        }
        .onChange(of: newIdentityName) { _, _ in
            if invalidSelectorField == .newIdentityName { validation = nil; invalidSelectorField = nil }
        }
        .onChange(of: password) { _, value in
            if invalidInput == .password || invalidSelectorField == .password {
                validation = nil; invalidInput = nil; invalidSelectorField = nil
            }
            if !value.isEmpty, case .saved = saveFeedback { saveFeedback = .idle }
        }
        .onChange(of: model.isUpdatingServers) { _, updating in
            guard !updating, case .saving(let id) = saveFeedback else { return }
            if let server = model.selectedServer, server.id == id, server.matchesConfiguration(preparedDraft) {
                editor = AirTTYMacEditorBinding(.server(id), in: model.credentialBindingRegistry)
                draft = server; saveFeedback = .saved(id)
            } else { saveFeedback = .idle }
        }
        .task(id: saveFeedback) {
            guard case .saved = saveFeedback else { return }
            do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
            saveFeedback = .idle
        }
    }

    @ViewBuilder private var connectionTabContent: some View {
        if editingExisting && model.hostKeyChanged && !isPeerSelf {
            ServerHostKeyChangedBannerCard(busy: busy, onOpenTrustList: onOpenTrustList)
        }
        if isPeerSelf, let peerID = draft.peerNodeID {
            ServerPeerSelfInspectorCard(model: model, peerID: peerID, draft: $draft)
        } else if editingExisting || creationStep == .setup {
            ServerInspectorRouteSection(
                model: model, draft: $draft, password: password, invalidInput: invalidInput, pendingJumpChannel: pendingSavedJumpChannel,
                onCreateJumpChannel: { openJumpEditor(SSHJumpChannel()) }, onEditJumpChannel: openJumpEditor
            )
        }
        if !editingExisting && creationStep == .finish {
            let server = preparedDraft
            let jump = model.jumpChannel(for: draft) ?? pendingSavedJumpChannel.flatMap { $0.id == draft.jumpChannelID ? $0 : nil }
            let peer = server.peerNodeID.flatMap { model.meshController.peer(for: $0)?.node.displayName }
            let hop = [peer, jump?.displayName].compactMap { $0 }.joined(separator: " → ")
            SettingsConnectionReceipt(host: server.usesPeerHostSSH || isPeerSelf ? (peer ?? server.host) : server.host,
                                      port: server.port, hop: hop.isEmpty || server.usesPeerHostSSH || isPeerSelf ? nil : hop, symbol: "server.rack")
            if !isPeerSelf {
                authentication
                ServerCreationDiagnostics(model: model, draft: server, password: password, passphrase: passphrase,
                                          onEditMiddleHop: jump.map { channel in { openJumpEditor(channel) } })
            }
            if !model.diagnostic.isEmpty {
                SettingsDiagnosticView(title: model.connectionMessage, detail: model.diagnostic)
            }
        }
        if editingExisting && !isPeerSelf { authentication }
        if editingExisting || creationStep == .setup {
            ServerInspectorAdvancedSection(
                model: model, draft: $draft, restoreAtLaunch: $restoreAtLaunch,
                isExpanded: $advancedExpanded, editingExisting: editingExisting, invalidInput: invalidInput
            )
        }
        if !model.credentialMessage.isEmpty {
            SettingsCallout(text: model.credentialMessage, icon: "key.fill", tint: MonitorColor.mint)
        }
    }

    private var authentication: some View {
        ServerInspectorAuthSection(
            model: model, draft: $draft, password: $password, passphrase: $passphrase,
            rememberPassword: $rememberPassword, saveAsIdentity: $saveAsIdentity,
            newIdentityName: $newIdentityName, editingExisting: editingExisting, invalidField: invalidSelectorField,
            onDeployPublicKey: { publicKey in
                try await model.deploySSHPublicKey(draft: preparedDraft, publicKey: publicKey, password: password.isEmpty ? nil : password, editor: editor)
            }
        )
    }

    private var footerBar: some View {
        ServerEditorFooterBar(
            model: model, editingExisting: editingExisting, isDraftDirty: isDraftDirty, busy: busy,
            validation: validation, saveFeedback: saveFeedback, creationStep: creationStep,
            canContinue: isPeerSelf || !preparedDraft.host.isEmpty,
            onCancel: { clearSecrets(); onClose() },
            onStepChange: { step in if step == .setup { validation = nil; creationStep = .setup } else { advanceCreation() } },
            onSaveOnly: { save(openTerminal: false) }, onSaveAndOpenTerminal: { save(openTerminal: true) }
        )
    }

    private func advanceCreation() {
        let server = preparedDraft
        if let issue = SettingsConnectionEndpointIssue(host: server.host, port: server.port, requiresHost: !isPeerSelf && !server.usesPeerHostSSH) {
            validation = issue.message; invalidInput = issue == .host ? .host : .port; return
        }
        validation = nil; invalidInput = nil; creationStep = .finish
    }

    private func openJumpEditor(_ channel: SSHJumpChannel) { nestedJumpSheet = NestedJumpSheetItem(channel: channel) }

    private func applySavedJumpChannel(_ saved: SSHJumpChannel) {
        pendingSavedJumpChannel = saved
        if draft.usesPeerHostSSH && draft.host == ServerDefinition.hostSSHPlaceholderHost { draft.host = "" }
        draft.jumpChannelID = saved.id; draft.peerNodeID = nil
        draft.isPeerSelfHost = false; draft.peerRouteMode = .subnet; draft.usesSSHConfig = false
        nestedJumpSheet = nil
    }

    private func loadDraft() {
        clearSecrets()
        saveAsIdentity = false; newIdentityName = ""; pendingSavedJumpChannel = nil
        validation = nil; invalidInput = nil; invalidSelectorField = nil; advancedExpanded = false; creationStep = .setup
        switch saveFeedback { case .saving: break; default: saveFeedback = .idle }
        draft = Self.makeInitialDraft(for: model)
        editor = AirTTYMacEditorBinding(.server(draft.id), in: model.credentialBindingRegistry)
        restoreAtLaunch = model.selectedServer.map { model.restoreHostIDs.contains($0.id) } ?? false
    }

    private func clearSecrets() { password = ""; passphrase = ""; rememberPassword = false }

    private func currentEditor() -> Bool {
        do {
            try editor?.validate(in: model.credentialBindingRegistry)
            return true
        } catch {
            validation = error.localizedDescription
            return false
        }
    }

    private func save(openTerminal: Bool) {
        guard currentEditor() else { return }
        validation = nil; invalidInput = nil; invalidSelectorField = nil
        if !isPeerSelf,
           let syncErr = IdentityCredentialSelectorSection.validateManualSync(
               identityID: draft.identityID, saveAsIdentity: saveAsIdentity, newIdentityName: newIdentityName
           ) {
            ensureConnectionTab(); validation = syncErr.message; invalidSelectorField = syncErr.field; return
        }

        var server = preparedDraft
        if let err = server.validationMessage {
            ensureConnectionTab(); validation = err
            if (!server.isPeerSelfHost && !server.usesPeerHostSSH && server.host.isEmpty) || server.host.hasPrefix("-")
                || server.host.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "\0" }) {
                invalidInput = .host; creationStep = .setup
            } else if !(1...65535).contains(server.port) {
                invalidInput = .port; creationStep = .setup
            } else if !(5...300).contains(server.connectionTimeoutSeconds) {
                invalidInput = .timeout; advancedExpanded = true; creationStep = .setup
            } else if err.contains("用户名") {
                invalidInput = .username; invalidSelectorField = .username
            } else {
                invalidInput = .privateKey; invalidSelectorField = .privateKey
            }
            return
        }

        if let forwardError = server.portForwards.lazy.filter(\.enabled)
            .compactMap({ ServerInspectorPortForwardsSection.validationMessage(for: $0, meshPeer: isPeerSelf) }).first {
            ensureConnectionTab(); advancedExpanded = true; creationStep = .setup
            validation = "端口转发规则无效：\(forwardError)"; return
        }

        if !password.isEmpty, (password.utf8.count > 1_023 || password.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" })) {
            ensureConnectionTab(); validation = "密码过长或包含 SSH 密码输入不支持的换行字符。"
            invalidInput = .password; invalidSelectorField = .password; return
        }
        if !passphrase.isEmpty, (passphrase.utf8.count > 1_023 || passphrase.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" })) {
            ensureConnectionTab(); validation = "私钥口令过长或包含不支持的控制字符。"
            invalidSelectorField = .privateKey; return
        }

        if !isPeerSelf && server.identityID == nil && saveAsIdentity {
            do {
                let created = try model.createIdentityFromManualInput(
                    name: newIdentityName, username: server.username, authentication: server.authentication,
                    privateKeyPath: server.privateKeyPath, privateKeyBookmarkBase64: server.privateKeyBookmarkBase64,
                    password: password.isEmpty ? nil : password, passphrase: passphrase.isEmpty ? nil : passphrase,
                    existingKeychainServerID: server.id
                )
                server.identityID = created.id; server.authentication = created.authentication
                server.privateKeyPath = created.privateKeyPath; server.privateKeyBookmarkBase64 = created.privateKeyBookmarkBase64
            } catch {
                ensureConnectionTab(); validation = SSHOutputSanitizer.clean(error.localizedDescription)
                invalidSelectorField = .newIdentityName; return
            }
        }
        let savedPassphrase = !isPeerSelf && server.identityID == nil && server.authentication == .privateKey && !passphrase.isEmpty
            ? passphrase : nil

        let submission = (!server.isPeerSelfHost && server.identityID == nil && server.authentication == .password && !password.isEmpty)
            ? PasswordSubmission(host: server.host, username: server.passwordSubmissionUser, password: password, remember: rememberPassword && AirTTYCredentials.store.isAvailable)
            : nil
        draft = server
        clearSecrets()
        saveFeedback = .saving(server.id)
        model.applyRestoreAtLaunchPreference(hostID: server.id, enabled: restoreAtLaunch)
        model.save(
            server: server, connect: openTerminal, password: submission, passphrase: savedPassphrase,
            reveal: false, openTerminal: openTerminal, editor: editor
        )
        onSaved()
    }
}
