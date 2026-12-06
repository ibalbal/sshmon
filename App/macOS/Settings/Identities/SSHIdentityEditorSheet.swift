import AppKit
import SwiftUI
import SSHMonCore
import SSHMonSSHMac

struct SSHIdentityEditorSheet: View {
    enum InvalidField: Equatable { case name, username, privateKey, password }

    var model: AppModel
    let initialIdentity: SSHIdentityProfile
    var embeddedInSystemSheet: Bool = false
    let onClose: () -> Void
    var onSaved: (SSHIdentityProfile) -> Void = { _ in }
    var onRequestDelete: ((SSHIdentityProfile) -> Void)? = nil
    var onRequestClearSecrets: ((SSHIdentityProfile) -> Void)? = nil

    @State private var draft: SSHIdentityProfile
    @State private var password = ""
    @State private var passphrase = ""
    @State private var stagedPrivateKeyPEM: String?
    @State private var copyImportedKeyToKeychain = true
    @State private var isGeneratingKey = false
    @State private var creationStep = SettingsCreationStep.setup
    @State private var credentialOptionsExpanded = false
    @State private var validation: String?
    @State private var invalidField: InvalidField?
    @State private var keyFeedback: (ok: Bool, text: String)?

    init(
        model: AppModel, initialIdentity: SSHIdentityProfile = SSHIdentityProfile(),
        embeddedInSystemSheet: Bool = false, onClose: @escaping () -> Void,
        onSaved: @escaping (SSHIdentityProfile) -> Void = { _ in },
        onRequestDelete: ((SSHIdentityProfile) -> Void)? = nil,
        onRequestClearSecrets: ((SSHIdentityProfile) -> Void)? = nil
    ) {
        self.model = model; self.initialIdentity = initialIdentity
        self.embeddedInSystemSheet = embeddedInSystemSheet; self.onClose = onClose
        self.onSaved = onSaved; self.onRequestDelete = onRequestDelete
        self.onRequestClearSecrets = onRequestClearSecrets
        self._draft = State(initialValue: initialIdentity)
        self._creationStep = State(initialValue: initialIdentity.privateKeyPath.isEmpty ? .setup : .finish)
    }

    private var existing: Bool { model.identities.contains { $0.id == draft.id } }
    private var usage: (servers: Int, jumpChannels: Int) { model.identityUsageCounts(draft.id) }
    private var busy: Bool { model.isUpdatingServers || model.isShuttingDown || isGeneratingKey }
    private var sheetTitle: String { existing ? cleanLabel(draft.displayName.isEmpty ? AppLanguageStore.shared.tr("编辑身份凭证") : draft.displayName) : AppLanguageStore.shared.tr("新建身份凭证") }

    var body: some View {
        SettingsModalSheet(
            verbatim: sheetTitle, width: 530,
            creationIcon: existing ? nil : "key.horizontal",
            creationStep: existing ? nil : creationStep,
            embeddedInSystemSheet: embeddedInSystemSheet, onClose: handleClose
        ) {
            headerBadge
        } content: {
            formContent
        } footer: {
            if existing { footerBar } else { creationActions }
        }
        .onChange(of: draft.name) { _, _ in if invalidField == .name { validation = nil; invalidField = nil } }
        .onChange(of: initialIdentity) { _, next in
            password = ""; passphrase = ""; stagedPrivateKeyPEM = nil
            draft = next; validation = nil; invalidField = nil; keyFeedback = nil; creationStep = next.privateKeyPath.isEmpty ? .setup : .finish
        }
    }

    @ViewBuilder
    private var headerBadge: some View {
        if existing, (usage.servers + usage.jumpChannels) > 0 {
            SettingsTagPill(text: "已关联 \(usage.servers + usage.jumpChannels) 处", tint: MonitorColor.mint)
        }
    }

    @ViewBuilder
    private var formContent: some View {
        if existing {
            identityFields
            authenticationFields
            if usage.servers > 0 || usage.jumpChannels > 0 {
                SettingsCallout(
                    text: "当前已关联 \(usage.servers) 台服务器与 \(usage.jumpChannels) 条跳板通道。保存后绑定对象下次连接自动生效。",
                    icon: "link", tint: MonitorColor.blue
                )
            }
        } else {
            SettingsCreationProgress(first: "选择认证方式", second: "配置凭证", step: creationStep)
            if creationStep == .setup {
                SSHIdentityMethodPicker(selection: $draft.authentication)
            } else {
                authenticationFields
                identityFields
            }
        }
    }

    private var identityFields: some View {
        SettingsInspectorGroup("凭证标识与默认账号") {
            SettingsInspectorRow("凭证名称（必填）", subtitle: "用于在服务器与跳板通道中快速识别选用") {
                SettingsTextInput(title: "必填，如 生产通用密钥 / 北京堡垒账号", text: $draft.name, invalid: invalidField == .name)
                    .frame(width: existing ? 218 : nil)
            }
            SettingsCardDivider()
            SettingsInspectorRow("默认用户名", subtitle: "选用此凭证时自动带出，单机可按需覆盖") {
                SettingsTextInput(title: "例如 ubuntu / root / ops", text: $draft.username, monospaced: true, invalid: invalidField == .username)
                    .frame(width: existing ? 218 : nil)
            }
        }.disabled(busy)
    }

    private var authenticationFields: some View {
        SettingsInspectorGroup(existing ? "认证方式" : draft.authentication.title) {
            if existing {
                SettingsSegmentedBar(
                    options: [
                        (label: "SSH 密钥", value: AuthenticationMethod.privateKey),
                        (label: "账号密码", value: AuthenticationMethod.password),
                        (label: "SSH 代理", value: AuthenticationMethod.agent)
                    ],
                    selection: $draft.authentication
                )
                SettingsCardDivider()
            }
            switch draft.authentication {
            case .privateKey: privateKeySection
            case .password: passwordSection
            case .agent:
                SSHIdentityAgentRow(identityAgent: $draft.identityAgent)
                SettingsCardDivider()
                if existing {
                    certificateRow
                    SettingsNote(text: "支持系统 ssh-agent、1Password、Secretive 与 FIDO2 sk-* 硬件代理认证。", icon: "terminal")
                } else {
                    DisclosureGroup("SSH 证书（选填）", isExpanded: $credentialOptionsExpanded) { certificateRow.padding(.top, 8) }
                }
            }
        }.disabled(busy)
    }

    @ViewBuilder
    private var privateKeySection: some View {
        SSHIdentityKeyActions(isGenerating: isGeneratingKey, supportsSecureEnclave: model.isDemo || SecureEnclaveKeyManager.shared.isHardwareAvailable,
                              isCreating: !existing, onGenerate: generateEd25519Key, onGenerateSecureEnclave: generateSecureEnclaveKey,
                              onImport: chooseLocalPrivateKey)
        if existing {
            importOptions
        } else {
            DisclosureGroup("密钥与导入选项", isExpanded: $credentialOptionsExpanded) {
                VStack(alignment: .leading, spacing: 10) {
                    importOptions
                    certificateRow
                }
                .padding(.top, 8)
            }
        }
        privateKeyDetails
    }

    private var importOptions: some View {
        SettingsInspectorRow("导入文件存入钥匙串", subtitle: "开启后沙盒内免磁盘授权即可持久复用", inlineInCreation: true) {
            Toggle("导入时拷入钥匙串", isOn: $copyImportedKeyToKeychain).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }

    private var certificateRow: some View {
        SSHIdentityCertificateRow(model: model, certificatePath: $draft.certificatePath, certificateBookmarkBase64: $draft.certificateBookmarkBase64)
    }

    @ViewBuilder
    private var privateKeyDetails: some View {
        if !draft.privateKeyPath.isEmpty || !copyImportedKeyToKeychain {
            SettingsCardDivider()
            SettingsInspectorRow("私钥来源") {
                if draft.usesSecureEnclavePrivateKey {
                    SettingsTagPill(text: "安全隔区硬件绑定 (Touch ID)", tint: MonitorColor.mint)
                } else if draft.usesKeychainPrivateKey {
                    SettingsTagPill(text: "钥匙串安全托管", tint: MonitorColor.mint)
                } else {
                    SettingsTextInput(title: "~/.ssh/id_ed25519", text: $draft.privateKeyPath, monospaced: true, invalid: invalidField == .privateKey)
                        .frame(width: existing ? 218 : nil)
                }
            }
        }

        if let pub = draft.publicKey, !pub.isEmpty {
            SettingsCardDivider()
            SSHIdentityPublicKeyBox(
                model: model,
                identityID: draft.id,
                publicKey: pub,
                fingerprint: draft.fingerprint,
                onFeedback: { ok, msg in keyFeedback = (ok, msg) }
            )
        }

        if existing {
            SettingsCardDivider()
            certificateRow
        }

        if !draft.usesSecureEnclavePrivateKey && (existing || !draft.privateKeyPath.isEmpty) {
            SettingsCardDivider()
            SettingsInspectorRow(
                "私钥口令（选填）",
                subtitle: draft.hasSavedPassphrase && passphrase.isEmpty ? "钥匙串已存口令，留空保持不变" : "仅加密私钥需填写，直接写入钥匙串"
            ) {
                SettingsPasswordInput(text: $passphrase, placeholder: draft.hasSavedPassphrase ? "已保存口令（留空不修改）" : "无口令请留空")
                    .frame(width: existing ? 218 : nil)
            }
        }

        if let keyFeedback {
            SettingsCallout(text: keyFeedback.text, icon: keyFeedback.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                            tint: keyFeedback.ok ? MonitorColor.mint : MonitorColor.coral)
        }
    }

    @ViewBuilder
    private var passwordSection: some View {
        SettingsInspectorRow(
            "登录密码",
            subtitle: draft.hasSavedPassword && password.isEmpty ? "钥匙串已存密码，留空保持不变" : "保存时直接加密写入 macOS 钥匙串"
        ) {
            SettingsPasswordInput(
                text: $password,
                placeholder: draft.hasSavedPassword ? "已保存密码（输入新密码可覆盖）" : "输入 SSH 登录密码",
                invalid: invalidField == .password
            ).frame(width: existing ? 218 : nil)
        }
        if existing {
            SettingsNote(text: "密码仅存储在 macOS 钥匙串（ThisDeviceOnly），绝不写入明文配置或导出备份。", icon: "lock.shield")
        }
    }

    private var creationActions: some View {
        SettingsCreationActions(
            step: creationStep, canContinue: true, busy: busy, validation: validation,
            onCancel: handleClose,
            onBack: { validation = nil; invalidField = nil; creationStep = .setup },
            onContinue: { creationStep = .finish }
        ) {
            Button("创建凭证", action: save)
                .buttonStyle(SettingsPrimaryButtonStyle()).keyboardShortcut(.defaultAction).disabled(busy)
        }
    }

    private var footerBar: some View {
        VStack(spacing: 0) {
            if let validation {
                SettingsFormValidation(message: validation)
            }
            SettingsFooterBar {
                if existing, (onRequestDelete != nil || onRequestClearSecrets != nil) {
                    Menu {
                        if let onRequestClearSecrets, (draft.hasSavedPassword || draft.hasSavedPassphrase) {
                            Button("清除已存密码/口令…", role: .destructive) { onRequestClearSecrets(draft) }
                        }
                        if let onRequestDelete {
                            Button("删除此身份凭证…", role: .destructive) { onRequestDelete(draft) }
                        }
                    } label: { Text("维护").font(.system(size: 12)) }
                    .menuStyle(.borderedButton).controlSize(.regular).fixedSize().disabled(busy)
                }
                Spacer(minLength: 8)
                Button("取消", action: handleClose).buttonStyle(SettingsNeutralButtonStyle()).fixedSize().disabled(busy)
                Button("保存修改", action: save)
                    .buttonStyle(SettingsPrimaryButtonStyle()).keyboardShortcut(.defaultAction).fixedSize().disabled(busy)
            }
        }
    }

    private func generateEd25519Key() {
        isGeneratingKey = true; keyFeedback = nil; validation = nil
        let targetID = draft.id; let tag = draft.name
        Task {
            defer { isGeneratingKey = false }
            do {
                let info = try await model.generateEd25519KeyForIdentity(identityID: targetID, displayName: tag)
                draft.privateKeyPath = info.privateKeyPath; draft.privateKeyBookmarkBase64 = nil
                draft.publicKey = info.publicKey; draft.fingerprint = info.fingerprint
                stagedPrivateKeyPEM = info.privateKeyPEM
                keyFeedback = (true, "已生成 Ed25519 密钥并存入钥匙串，点击保存即可全局复用。")
            } catch { keyFeedback = (false, SSHOutputSanitizer.clean(error.localizedDescription)) }
        }
    }

    private func generateSecureEnclaveKey() {
        isGeneratingKey = true; keyFeedback = nil; validation = nil
        defer { isGeneratingKey = false }
        do {
            let info = try model.generateSecureEnclaveKeyForIdentity(identityID: draft.id, displayName: draft.name)
            draft.privateKeyPath = info.privateKeyPath; draft.privateKeyBookmarkBase64 = nil
            draft.publicKey = info.publicKey; draft.fingerprint = info.fingerprint
            stagedPrivateKeyPEM = nil; passphrase = ""
            keyFeedback = (true, "已在安全隔区生成硬件私钥（签名时需 Touch ID 验证）。")
        } catch { keyFeedback = (false, SSHOutputSanitizer.clean(error.localizedDescription)) }
    }

    private func chooseLocalPrivateKey() {
        let picker = NSOpenPanel()
        picker.title = "选择 SSH 私钥文件"
        picker.canChooseDirectories = false; picker.allowsMultipleSelection = false
        picker.showsHiddenFiles = true; picker.directoryURL = model.defaultSSHDirectoryURL()
        picker.presentNonBlocking { response in
            guard response == .OK, let url = picker.url else { return }
            do {
                let imported = try model.importLocalKeyFileForIdentity(url: url, copyIntoKeychain: copyImportedKeyToKeychain, identityID: draft.id)
                draft.privateKeyPath = imported.privateKeyPath; draft.privateKeyBookmarkBase64 = imported.bookmarkBase64
                if let pub = imported.publicKey { draft.publicKey = pub }
                stagedPrivateKeyPEM = imported.privateKeyPEM
                if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { draft.name = url.lastPathComponent }
                keyFeedback = (true, copyImportedKeyToKeychain ? "已将私钥安全拷入钥匙串托管。" : "已关联本地私钥并保存安全书签。")
                validation = nil; invalidField = nil
            } catch {
                keyFeedback = (false, SSHOutputSanitizer.clean(error.localizedDescription))
            }
        }
    }

    private func save() {
        validation = nil; invalidField = nil
        let sanitized = draft.sanitized
        if sanitized.name.isEmpty {
            validation = "请输入身份凭证名称（必填）。"; invalidField = .name; return
        }
        if let message = sanitized.validationMessage {
            validation = message
            invalidField = message.contains("名称") ? .name : (message.contains("用户名") ? .username : .privateKey)
            return
        }
        do {
            let saved = try model.saveIdentity(
                sanitized, password: password.isEmpty ? nil : password,
                passphrase: passphrase.isEmpty ? nil : passphrase, privateKeyPEM: stagedPrivateKeyPEM
            )
            password = ""; passphrase = ""; stagedPrivateKeyPEM = nil
            onSaved(saved)
        } catch {
            validation = SSHOutputSanitizer.clean(error.localizedDescription)
        }
    }

    private func handleClose() {
        password = ""; passphrase = ""; stagedPrivateKeyPEM = nil; onClose()
    }
}
