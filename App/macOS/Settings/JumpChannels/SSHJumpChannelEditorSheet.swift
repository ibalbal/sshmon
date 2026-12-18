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
    let onOpenTrustList: () -> Void

    @State private var editor: AirTTYMacEditorBinding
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
    @State private var probeReport: AirTTYProbeReport?
    @State private var probeError: String?
    @State private var testTask: Task<Void, Never>?

    init(
        model: AppModel, initialChannel: SSHJumpChannel = SSHJumpChannel(),
        embeddedInSystemSheet: Bool = false, onClose: @escaping () -> Void,
        onSaved: @escaping () -> Void = {}, onSavedChannel: ((SSHJumpChannel) -> Void)? = nil,
        onRequestDelete: @escaping (SSHJumpChannel) -> Void = { _ in },
        onRequestForgetCredentials: @escaping (SSHJumpChannel) -> Void = { _ in },
        onOpenTrustList: @escaping () -> Void
    ) {
        self.model = model; self.initialChannel = initialChannel
        self.embeddedInSystemSheet = embeddedInSystemSheet; self.onClose = onClose
        self.onSaved = onSaved; self.onSavedChannel = onSavedChannel
        self.onRequestDelete = onRequestDelete
        self.onRequestForgetCredentials = onRequestForgetCredentials
        self.onOpenTrustList = onOpenTrustList
        self._draft = State(initialValue: initialChannel)
        self._editor = State(initialValue: AirTTYMacEditorBinding(.jump(initialChannel.id), in: model.credentialBindingRegistry))
    }

    private var busy: Bool { model.isUpdatingServers || model.isShuttingDown || testing }
    private var existing: Bool { model.jumpChannels.contains { $0.id == draft.id } }
    private var boundCount: Int { model.channelUseCount(draft.id) }
    private var modalTitle: String { existing ? cleanLabel(draft.displayName) : AppLanguageStore.shared.tr("新建跳板通道") }

    private var prepared: SSHJumpChannel { SSHJumpChannelDraftHelper.prepared(draft, model: model) }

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
        .airttyConnectionPrompts()
        .environment(\.sshKeyWriteEditor, SSHKeyWriteEditor(
            original: editor, current: { editor }, renew: { editor = $0 }
        ))
        .onChange(of: initialChannel.id) { _, _ in resetForChannel(initialChannel) }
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
        SSHJumpChannelConnectionTestRow(
            testing: testing,
            busy: busy,
            probeReport: probeReport,
            probeError: probeError,
            onTest: test,
            onStop: stopTest
        )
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
        SSHJumpChannelTopologySection(
            model: model, draft: prepared, existing: existing, boundCount: boundCount,
            testing: testing, probeReport: probeReport, probeError: probeError,
            onRunProbe: test, onCancelProbe: stopTest
        )
    }

    private var endpointFields: some View {
        SSHJumpChannelEndpointSection(
            draft: $draft,
            allChannels: model.jumpChannels,
            existing: existing,
            busy: busy,
            parsedEndpointNotice: parsedEndpointNotice,
            invalidEndpoint: invalidEndpoint,
            onParentChanged: clearStaleDiagnosis
        )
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
        SSHJumpChannelEditorFooterBar(
            existing: existing,
            isDemo: model.isDemo,
            isUpdatingServers: model.isUpdatingServers,
            testing: testing,
            busy: busy,
            boundCount: boundCount,
            validation: validation,
            onOpenTrustList: onOpenTrustList,
            onForgetCredentials: { if currentEditor() { onRequestForgetCredentials(draft) } },
            onDelete: { if currentEditor() { onRequestDelete(draft) } },
            onTest: test,
            onStopTest: stopTest,
            onSave: saveChannel
        )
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

    private func currentEditor() -> Bool {
        do { try editor.validate(in: model.credentialBindingRegistry); return true } catch {
            validation = error.localizedDescription
            return false
        }
    }

    private func saveChannel() {
        guard currentEditor() else { return }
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
        }
        do {
            try model.saveJumpChannel(
                candidate, password: manualPassword.trimmingCharacters(in: .newlines),
                passphrase: manualPassphrase.trimmingCharacters(in: .newlines)
            ) {
                editor = AirTTYMacEditorBinding(.jump(candidate.id), in: model.credentialBindingRegistry)
                onSavedChannel?(candidate)
                onSaved()
            }
            draft = candidate
            clearSecrets()
        } catch {
            validation = SSHOutputSanitizer.clean(error.localizedDescription)
        }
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
                try editor.validate(in: model.credentialBindingRegistry)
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
        editor = AirTTYMacEditorBinding(.jump(next.id), in: model.credentialBindingRegistry)
        stopTest(); clearSecrets(); draft = next; saveAsIdentity = false; newIdentityName = ""; creationStep = .setup
        validation = nil; invalidEndpoint = nil; invalidSelectorField = nil; probeReport = nil; probeError = nil
    }
    private func clearSecrets() { manualPassword = ""; manualPassphrase = "" }
}
