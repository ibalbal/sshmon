import AppKit
import SwiftUI
import SSHMonCore
import SSHMonSSHMac

struct SSHJumpChannelEditorSheet: View {
    var model: AppModel
    let initialChannel: SSHJumpChannel
    var embeddedInSystemSheet: Bool = false
    let onClose: () -> Void
    let onSaved: () -> Void
    var onSavedChannel: ((SSHJumpChannel) -> Void)? = nil
    var onRequestDelete: (SSHJumpChannel) -> Void = { _ in }
    var onRequestForgetCredentials: (SSHJumpChannel) -> Void = { _ in }
    var onRequestResetTrust: (SSHJumpChannel) -> Void = { _ in }

    @State private var draft: SSHJumpChannel
    @State private var manualPassword = ""
    @State private var manualPassphrase = ""
    @State private var saveAsIdentity = false
    @State private var newIdentityName = ""
    @State private var parsedEndpointNotice: String?
    @State private var validation: String?
    @State private var invalidSelectorField: IdentitySelectorInvalidField?
    @State private var invalidEndpoint: SettingsConnectionEndpointIssue?
    @State private var creationStep = SettingsCreationStep.setup
    @State private var testing = false
    @State private var probeReport: SSHConnectionProbeReport?
    @State private var probeError: String?
    @State private var testTask: Task<Void, Never>?

    init(
        model: AppModel, initialChannel: SSHJumpChannel = SSHJumpChannel(),
        embeddedInSystemSheet: Bool = false, onClose: @escaping () -> Void,
        onSaved: @escaping () -> Void = {}, onSavedChannel: ((SSHJumpChannel) -> Void)? = nil,
        onRequestDelete: @escaping (SSHJumpChannel) -> Void = { _ in },
        onRequestForgetCredentials: @escaping (SSHJumpChannel) -> Void = { _ in },
        onRequestResetTrust: @escaping (SSHJumpChannel) -> Void = { _ in }
    ) {
        self.model = model; self.initialChannel = initialChannel
        self.embeddedInSystemSheet = embeddedInSystemSheet; self.onClose = onClose
        self.onSaved = onSaved; self.onSavedChannel = onSavedChannel
        self.onRequestDelete = onRequestDelete
        self.onRequestForgetCredentials = onRequestForgetCredentials
        self.onRequestResetTrust = onRequestResetTrust
        self._draft = State(initialValue: initialChannel)
    }

    private var busy: Bool { model.isUpdatingServers || model.isShuttingDown || testing }
    private var existing: Bool { model.jumpChannels.contains { $0.id == draft.id } }
    private var boundCount: Int { model.channelUseCount(draft.id) }
    private var modalTitle: String { existing ? cleanLabel(draft.displayName) : AppLanguageStore.shared.tr("新建跳板通道") }

    private var prepared: SSHJumpChannel {
        var value = draft
        value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.host = value.host.trimmingCharacters(in: .whitespacesAndNewlines)
        value.username = value.username.trimmingCharacters(in: .whitespacesAndNewlines)
        value.identityFile = value.identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
        if let linked = model.identity(for: value.identityID) {
            value.authentication = linked.sshAuthenticationMethod
            value.identityFile = linked.privateKeyPath
            value.privateKeyBookmarkBase64 = linked.privateKeyBookmarkBase64
            if value.username.isEmpty { value.username = linked.username.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        return value
    }

    var body: some View {
        SettingsModalSheet(
            verbatim: modalTitle, width: 548,
            creationIcon: existing ? nil : "point.3.connected.trianglepath.dotted",
            creationStep: existing ? nil : creationStep,
            embeddedInSystemSheet: embeddedInSystemSheet, onClose: closeEditor
        ) {
            EmptyView()
        } content: {
            editorContent
        } footer: {
            if existing { footerBar } else { creationActions }
        }
        .onChange(of: initialChannel) { _, next in resetForChannel(next) }
        .onChange(of: draft.host) { _, next in handleHostSmartParse(next); clearStaleDiagnosis() }
        .onChange(of: draft.port) { _, _ in clearStaleDiagnosis() }
        .onChange(of: draft.authentication) { _, _ in clearStaleDiagnosis() }
        .onChange(of: draft.identityFile) { _, _ in clearStaleDiagnosis() }
        .onChange(of: manualPassword) { _, _ in clearStaleDiagnosis() }
        .onChange(of: manualPassphrase) { _, _ in clearStaleDiagnosis() }
        .onDisappear { stopTest() }
    }

    @ViewBuilder
    private var editorContent: some View {
        if existing {
            endpointFields
            authenticationFields
            topology
        } else {
            SettingsCreationProgress(first: "跳板地址", second: "认证与测试", step: creationStep)
            if creationStep == .setup {
                endpointFields
            } else {
                let parent = model.jumpChannels.first { $0.id == draft.parentJumpChannelID }
                SettingsConnectionReceipt(host: prepared.host, port: draft.port, hop: parent?.displayName,
                                          symbol: "point.3.connected.trianglepath.dotted")
                authenticationFields
                connectionTest
                if testing || probeReport != nil || probeError != nil { topology }
            }
        }
        if boundCount > 0 {
            SettingsCallout(text: "当前有 \(boundCount) 台服务器绑定此通道。保存修改会自动断开已关联会话，重连后生效。", icon: "arrow.triangle.2.circlepath", tint: MonitorColor.copper)
        }
    }
    private var connectionTest: some View {
        HStack(spacing: 10) {
            if testing {
                ProgressView().controlSize(.small)
                Text("正在测试连接…")
            } else {
                let reachable = probeReport.map { $0.ok || $0.authenticated }
                Label(
                    reachable == true ? "可达" : (reachable == false || probeError != nil ? "不可达" : "未测试连接"),
                    systemImage: reachable == true ? "checkmark.circle" : "bolt.horizontal.circle"
                )
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button(testing ? "停止测试" : "测试连接") { if testing { stopTest() } else { test() } }
                .disabled(busy && !testing)
        }
        .font(.body)
    }
    private var creationActions: some View {
        SettingsCreationActions(
            step: creationStep, canContinue: !prepared.host.isEmpty, busy: busy, validation: validation,
            onCancel: closeEditor, onBack: { validation = nil; creationStep = .setup },
            onContinue: { if validateEndpoint(prepared) { creationStep = .finish } }
        ) {
            Button("创建通道", action: saveChannel)
                .buttonStyle(SettingsPrimaryButtonStyle()).keyboardShortcut(.defaultAction).disabled(busy)
        }
    }
    private var topology: some View {
        let graph = model.buildJumpEditorTopology(draft: prepared, boundCount: boundCount, report: probeReport, isTesting: testing)
        let runProbe: (() -> Void)? = existing ? { test() } : nil
        let cancelProbe: (() -> Void)? = existing ? { stopTest() } : nil
        return LinkTopologyView(mode: .inlineRoute(
            nodes: graph.nodes, edges: graph.edges, isTesting: testing,
            liveRTTMillis: model.probeState(forJumpChannel: draft.id).rttMilliseconds,
            report: probeReport, errorMessage: probeError,
            onRunProbe: runProbe, onCancelProbe: cancelProbe, onEditMiddleHop: nil
        ))
    }

    private var endpointFields: some View {
        SettingsInspectorGroup("跳板端点参数", badge: parsedEndpointNotice) {
            SettingsInspectorRow("跳板地址 / 端口", subtitle: "支持粘贴 user@host:port 自动拆分") {
                HStack(spacing: 6) {
                    SettingsTextInput(
                        title: existing ? "IP、域名或 user@host:port" : "bastion.example.com",
                        text: $draft.host, monospaced: true, invalid: invalidEndpoint == .host,
                        label: "跳板地址", focusesOnAppear: !existing
                    )
                    .frame(width: existing ? 154 : nil)
                    SettingsPortInput(value: $draft.port, invalid: invalidEndpoint == .port).frame(width: existing ? 54 : 62)
                }
            }
            SettingsCardDivider()
            SettingsInspectorRow("通道名称", subtitle: "选填，留空默认使用跳板地址") {
                SettingsTextInput(title: "如 北京生产堡垒", text: $draft.name).frame(width: existing ? 210 : nil)
            }
            let parentCandidates = SSHJumpChannel.validParentCandidates(for: draft.id, among: model.jumpChannels)
            if !parentCandidates.isEmpty || draft.parentJumpChannelID != nil {
                SettingsCardDivider()
                SettingsInspectorRow("上级跳板通道", subtitle: "可选，支持构建多级级联堡垒链路") {
                    Menu {
                        Button {
                            draft.parentJumpChannelID = nil; clearStaleDiagnosis()
                        } label: {
                            HStack {
                                Text("无（作为首跳直连）")
                                if draft.parentJumpChannelID == nil { Image(systemName: "checkmark") }
                            }
                        }
                        Divider()
                        ForEach(parentCandidates) { candidate in
                            Button {
                                draft.parentJumpChannelID = candidate.id; clearStaleDiagnosis()
                            } label: {
                                HStack {
                                    Text(cleanLabel(candidate.displayName))
                                    if draft.parentJumpChannelID == candidate.id { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    } label: {
                        let parentName = draft.parentJumpChannelID.flatMap { pid in model.jumpChannels.first(where: { $0.id == pid })?.displayName }
                        Text(parentName.map { "上级 · \(cleanLabel($0))" } ?? "无（作为首跳直连）")
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                            .frame(width: existing ? 196 : nil, alignment: .leading)
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.small)
                }
            }
        }
        .disabled(busy)
    }

    private var authenticationFields: some View {
        IdentityCredentialSelectorSection(
            model: model, title: "跳板身份凭证",
            identityID: $draft.identityID, username: $draft.username, sshAuthentication: $draft.authentication,
            privateKeyPath: $draft.identityFile, privateKeyBookmarkBase64: $draft.privateKeyBookmarkBase64,
            password: $manualPassword, passphrase: $manualPassphrase,
            saveAsIdentity: $saveAsIdentity, newIdentityName: $newIdentityName,
            editingExisting: existing, usernamePlaceholder: "例如 relay / ops",
            invalidField: invalidSelectorField, ownerJumpIDForKeygen: draft.id, ownerDisplayName: draft.displayName
        )
        .disabled(busy)
        .onChange(of: draft.username) { _, _ in clearStaleDiagnosis() }
        .onChange(of: draft.identityID) { _, _ in clearStaleDiagnosis() }
        .onChange(of: newIdentityName) { _, _ in
            if invalidSelectorField == .newIdentityName { validation = nil; invalidSelectorField = nil }
        }
    }

    private var footerBar: some View {
        VStack(spacing: 0) {
            if let validation {
                SettingsFormValidation(message: validation)
            }
            SettingsFooterBar {
                if existing {
                    Menu {
                        Button("重置跳板主机指纹…") { onRequestResetTrust(draft) }.disabled(model.isDemo)
                        Button("清除保存的凭据…", role: .destructive) { onRequestForgetCredentials(draft) }.disabled(model.isDemo)
                        Divider()
                        Button("删除此通道…", role: .destructive) { onRequestDelete(draft) }.disabled(boundCount > 0)
                    } label: { Text("维护").font(.system(size: 12)) }
                    .menuStyle(.borderedButton).controlSize(.regular).fixedSize().disabled(busy)
                }
                Spacer(minLength: 8)
                if testing {
                    ProgressView().controlSize(.small)
                    Button("取消", action: stopTest).buttonStyle(SettingsNeutralButtonStyle()).fixedSize()
                } else {
                    Button("测试连接", action: test).buttonStyle(SettingsNeutralButtonStyle()).fixedSize().disabled(busy)
                }
                Button(model.isUpdatingServers ? "保存中…" : "保存修改", action: saveChannel)
                    .buttonStyle(SettingsPrimaryButtonStyle()).keyboardShortcut(.defaultAction).fixedSize().disabled(busy)
            }
        }
    }

    private func closeEditor() {
        stopTest()
        clearSecrets()
        onClose()
    }

    private func handleHostSmartParse(_ raw: String) {
        guard let parsed = SSHConnectionStringParser.parseIfComposite(raw) else { return }
        draft.host = parsed.host
        if let port = parsed.port { draft.port = port }
        if let user = parsed.username, !user.isEmpty { draft.username = user }
        if let keyFile = parsed.identityFile, !keyFile.isEmpty, draft.identityID == nil {
            draft.identityFile = keyFile; draft.authentication = .privateKey
        }
        parsedEndpointNotice = "✓ 已解析连接串"
        Task {
            try? await Task.sleep(for: .seconds(2))
            if parsedEndpointNotice == "✓ 已解析连接串" { parsedEndpointNotice = nil }
        }
    }

    private func saveChannel() {
        validation = nil; invalidEndpoint = nil; invalidSelectorField = nil
        if let syncErr = IdentityCredentialSelectorSection.validateManualSync(identityID: draft.identityID, saveAsIdentity: saveAsIdentity, newIdentityName: newIdentityName) {
            validation = syncErr.message; invalidSelectorField = syncErr.field; return
        }
        var candidate = prepared
        guard validateConnection(candidate) else { return }
        if candidate.identityID == nil && saveAsIdentity {
            let method: AuthenticationMethod = candidate.authentication == .password ? .password : (candidate.authentication == .privateKey ? .privateKey : .agent)
            do {
                let created = try model.createIdentityFromManualInput(
                    name: newIdentityName, username: candidate.username, authentication: method,
                    privateKeyPath: candidate.identityFile, privateKeyBookmarkBase64: candidate.privateKeyBookmarkBase64,
                    password: manualPassword.isEmpty ? nil : manualPassword,
                    passphrase: manualPassphrase.isEmpty ? nil : manualPassphrase, existingKeychainJumpID: candidate.id
                )
                candidate.identityID = created.id; candidate.authentication = created.sshAuthenticationMethod
                candidate.identityFile = created.privateKeyPath; candidate.privateKeyBookmarkBase64 = created.privateKeyBookmarkBase64
            } catch {
                validation = SSHOutputSanitizer.clean(error.localizedDescription); invalidSelectorField = .newIdentityName; return
            }
        } else if candidate.identityID == nil {
            model.saveManualJumpChannelSecrets(for: candidate, password: manualPassword.isEmpty ? nil : manualPassword, passphrase: manualPassphrase.isEmpty ? nil : manualPassphrase)
        }
        draft = candidate; clearSecrets()
        model.saveJumpChannel(candidate)
        onSavedChannel?(candidate); onSaved()
    }

    private func test() {
        validation = nil; invalidEndpoint = nil; invalidSelectorField = nil
        let channel = prepared
        guard validateConnection(channel) else { return }
        stopTest(); testing = true; probeReport = nil; probeError = nil
        let pw = manualPassword.isEmpty ? nil : manualPassword
        let pp = manualPassphrase.isEmpty ? nil : manualPassphrase
        testTask = Task {
            defer { if !Task.isCancelled { testing = false } }
            do {
                let res = try await model.probeJumpChannel(channel, manualPassword: pw, manualPassphrase: pp, allowInteraction: true)
                if !Task.isCancelled { probeReport = res }
            } catch {
                if !Task.isCancelled { probeError = SSHOutputSanitizer.clean(error.localizedDescription) }
            }
        }
    }

    private func validateEndpoint(_ channel: SSHJumpChannel) -> Bool {
        guard let issue = SettingsConnectionEndpointIssue(host: channel.host, port: channel.port) else { return true }
        validation = issue.message; invalidEndpoint = issue; creationStep = .setup; return false
    }

    private func validateConnection(_ channel: SSHJumpChannel) -> Bool {
        guard validateEndpoint(channel) else { return false }
        guard let message = channel.validationMessage else { return true }
        validation = message
        invalidSelectorField = message.contains("用户名") ? .username : .privateKey
        return false
    }

    private func stopTest() { testTask?.cancel(); testTask = nil; model.cancelJumpChannelProbe(draft.id); testing = false }
    private func clearStaleDiagnosis() {
        validation = nil; invalidEndpoint = nil
        if invalidSelectorField != .newIdentityName { invalidSelectorField = nil }
        if !testing { probeReport = nil; probeError = nil }
    }
    private func resetForChannel(_ next: SSHJumpChannel) {
        stopTest(); clearSecrets(); draft = next; saveAsIdentity = false; newIdentityName = ""; creationStep = .setup
        validation = nil; invalidEndpoint = nil; invalidSelectorField = nil; probeReport = nil; probeError = nil
    }
    private func clearSecrets() { manualPassword = ""; manualPassphrase = "" }
}
