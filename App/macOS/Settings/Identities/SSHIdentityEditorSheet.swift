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
    @State private var copiedPublicKey = false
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
    }

    private var existing: Bool { model.identities.contains { $0.id == draft.id } }
    private var usage: (servers: Int, jumpChannels: Int) { model.identityUsageCounts(draft.id) }
    private var busy: Bool { model.isUpdatingServers || model.isShuttingDown || isGeneratingKey }
    private var sheetTitle: String { existing ? cleanLabel(draft.displayName.isEmpty ? AppLanguageStore.shared.tr("编辑身份凭证") : draft.displayName) : AppLanguageStore.shared.tr("新建身份凭证") }

    var body: some View {
        Group {
            if embeddedInSystemSheet {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        Text(sheetTitle).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                        headerBadge
                        Spacer(minLength: 8)
                        Button(action: handleClose) {
                            Image(systemName: "xmark").font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(MonitorColor.secondary).frame(width: 24, height: 24)
                                .background(SettingsPalette.subtleFill, in: Circle())
                        }.buttonStyle(.plain).keyboardShortcut(.cancelAction)
                    }
                    .padding(.horizontal, 20).frame(height: 50).background(SettingsPalette.toolbar)
                    .overlay(alignment: .bottom) { Rectangle().fill(SettingsPalette.divider).frame(height: 1) }

                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) { formContent }
                            .padding(20).frame(maxWidth: .infinity, alignment: .topLeading)
                    }.frame(maxHeight: 470).background(SettingsPalette.canvas)

                    footerBar
                }.frame(width: 530).foregroundStyle(MonitorColor.text)
            } else {
                SettingsModalSheet(title: sheetTitle, width: 530, onClose: handleClose) {
                    headerBadge
                } content: {
                    formContent
                } footer: {
                    footerBar
                }
            }
        }
        .onChange(of: initialIdentity) { _, next in
            password = ""; passphrase = ""; stagedPrivateKeyPEM = nil
            draft = next; validation = nil; invalidField = nil; keyFeedback = nil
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
        SettingsInspectorGroup("凭证标识与默认账号") {
            SettingsInspectorRow("凭证名称（必填）", subtitle: "用于在服务器与跳板通道中快速识别选用") {
                SettingsTextInput(title: "必填，如 生产通用密钥 / 北京堡垒账号", text: $draft.name, invalid: invalidField == .name)
                    .frame(width: 218)
            }
            SettingsCardDivider()
            SettingsInspectorRow("默认用户名", subtitle: "选用此凭证时自动带出，单机可按需覆盖") {
                SettingsTextInput(title: "例如 ubuntu / root / ops", text: $draft.username, monospaced: true, invalid: invalidField == .username)
                    .frame(width: 218)
            }
        }.disabled(busy)

        SettingsInspectorGroup("认证方式与安全秘密") {
            SettingsSegmentedBar(
                options: [
                    (label: "SSH 密钥", value: AuthenticationMethod.privateKey),
                    (label: "账号密码", value: AuthenticationMethod.password),
                    (label: "SSH 代理", value: AuthenticationMethod.agent)
                ],
                selection: $draft.authentication
            )
            switch draft.authentication {
            case .privateKey: privateKeySection
            case .password: passwordSection
            case .agent:
                SettingsCardDivider()
                SettingsNote(text: "自动使用当前系统会话的 ssh-agent 密钥代理认证，适合硬件密钥或统一代理。", icon: "terminal")
            }
        }.disabled(busy)

        if existing && (usage.servers > 0 || usage.jumpChannels > 0) {
            SettingsCallout(
                text: "当前已关联 \(usage.servers) 台服务器与 \(usage.jumpChannels) 条跳板通道。保存后绑定对象下次连接自动生效。",
                icon: "link", tint: MonitorColor.blue
            )
        }
    }

    @ViewBuilder
    private var privateKeySection: some View {
        SettingsCardDivider()
        HStack(spacing: 8) {
            Button(action: generateEd25519Key) {
                HStack(spacing: 5) {
                    if isGeneratingKey { ProgressView().controlSize(.mini) }
                    else { Image(systemName: "key.fill").font(.system(size: 11, weight: .semibold)) }
                    Text("一键生成 Ed25519 密钥")
                }
            }.buttonStyle(SettingsNeutralButtonStyle(compact: true)).fixedSize()

            Button(action: chooseLocalPrivateKey) {
                HStack(spacing: 5) {
                    Image(systemName: "folder").font(.system(size: 11, weight: .medium))
                    Text("导入本地私钥…")
                }
            }.buttonStyle(SettingsNeutralButtonStyle(compact: true)).fixedSize()
            Spacer(minLength: 0)
        }.padding(.vertical, 3)

        SettingsInspectorRow("导入文件存入钥匙串", subtitle: "开启后沙盒内免磁盘授权即可持久复用") {
            Toggle("导入时拷入钥匙串", isOn: $copyImportedKeyToKeychain).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }

        if !draft.privateKeyPath.isEmpty || !copyImportedKeyToKeychain {
            SettingsCardDivider()
            SettingsInspectorRow("私钥来源") {
                if draft.usesKeychainPrivateKey {
                    SettingsTagPill(text: "钥匙串安全托管", tint: MonitorColor.mint)
                } else {
                    SettingsTextInput(title: "~/.ssh/id_ed25519", text: $draft.privateKeyPath, monospaced: true, invalid: invalidField == .privateKey)
                        .frame(width: 218)
                }
            }
        }

        if let pub = draft.publicKey, !pub.isEmpty {
            SettingsCardDivider()
            publicKeyBox(pub)
        }

        SettingsCardDivider()
        SettingsInspectorRow(
            "私钥口令（选填）",
            subtitle: draft.hasSavedPassphrase && passphrase.isEmpty ? "钥匙串已存口令，留空保持不变" : "仅加密私钥需填写，直接写入钥匙串"
        ) {
            SettingsPasswordInput(text: $passphrase, placeholder: draft.hasSavedPassphrase ? "已保存口令（留空不修改）" : "无口令请留空")
                .frame(width: 218)
        }

        if let keyFeedback {
            SettingsCallout(text: keyFeedback.text, icon: keyFeedback.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                            tint: keyFeedback.ok ? MonitorColor.mint : MonitorColor.coral)
        }
    }

    @ViewBuilder
    private var passwordSection: some View {
        SettingsCardDivider()
        SettingsInspectorRow(
            "登录密码",
            subtitle: draft.hasSavedPassword && password.isEmpty ? "钥匙串已存密码，留空保持不变" : "保存时直接加密写入 macOS 钥匙串"
        ) {
            SettingsPasswordInput(
                text: $password,
                placeholder: draft.hasSavedPassword ? "已保存密码（输入新密码可覆盖）" : "输入 SSH 登录密码",
                invalid: invalidField == .password
            ).frame(width: 218)
        }
        SettingsNote(text: "密码仅存储在 macOS 钥匙串（ThisDeviceOnly），绝不写入明文配置或导出备份。", icon: "lock.shield")
    }

    private func publicKeyBox(_ publicKey: String) -> some View {
        let shortID = String(draft.id.uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("公钥 (.pub)").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(MonitorColor.secondary)
                if let fp = draft.fingerprint, !fp.isEmpty { SettingsTagPill(text: cleanLabel(fp), tint: MonitorColor.blue) }
                Spacer(minLength: 4)
                Button {
                    model.exportSSHKeyToDisk(content: publicKey, suggestedFilename: "sshmon_identity_\(shortID).pub") { res in
                        switch res {
                        case .success(let url): keyFeedback = (true, "已导出公钥至：\(cleanLabel(url.lastPathComponent))")
                        case .failure(let err): keyFeedback = (false, "导出失败：\(SSHOutputSanitizer.clean(err.localizedDescription))")
                        }
                    }
                } label: { Text("导出…").font(.system(size: 10.5, weight: .medium)).foregroundStyle(MonitorColor.secondary) }.buttonStyle(.plain)

                Button {
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(publicKey, forType: .string)
                    copiedPublicKey = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copiedPublicKey = false }
                } label: {
                    Text(copiedPublicKey ? "✓ 已复制" : "复制公钥")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(copiedPublicKey ? MonitorColor.mint : MonitorColor.blue)
                }.buttonStyle(.plain)
            }
            Text(publicKey).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(MonitorColor.text.opacity(0.88))
                .lineLimit(2).truncationMode(.middle).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(SettingsPalette.cardBorder, lineWidth: 1) }
    }

    private var footerBar: some View {
        VStack(spacing: 0) {
            if let validation {
                HStack(spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11.5)).foregroundStyle(MonitorColor.copper)
                    Text(validation).font(.system(size: 11.5, weight: .medium)).foregroundStyle(MonitorColor.copper)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 18).padding(.vertical, 8).background(MonitorColor.copper.opacity(0.09))
                .overlay(alignment: .top) { Rectangle().fill(MonitorColor.copper.opacity(0.25)).frame(height: 1) }
            }
            HStack(spacing: 8) {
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
                Button("取消", action: handleClose).controlSize(.regular).fixedSize().disabled(busy)
                Button(existing ? "保存修改" : "创建凭证", action: save)
                    .buttonStyle(SettingsPrimaryButtonStyle()).keyboardShortcut(.defaultAction).fixedSize().disabled(busy)
            }
            .padding(.horizontal, 18).frame(height: 48).background(SettingsPalette.toolbar)
            .overlay(alignment: .top) { Rectangle().fill(SettingsPalette.divider).frame(height: 1) }
        }
        .onChange(of: draft.name) { _, _ in if invalidField == .name { validation = nil; invalidField = nil } }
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
            } catch {
                keyFeedback = (false, SSHOutputSanitizer.clean(error.localizedDescription))
            }
        }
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
