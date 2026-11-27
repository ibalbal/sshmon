import AppKit
import SwiftUI
import SSHMonCore
import SSHMonSSHMac

enum IdentitySelectorMode: String, Hashable { case savedIdentity, manual }
enum IdentitySelectorInvalidField: Equatable { case username, password, privateKey, newIdentityName }

/// Shared authentication card for `SSHJumpChannelEditorSheet` and `ServerEditorSheet`.
/// Supports choosing a reusable `SSHIdentityProfile` (with nested creation & username override)
/// or manual entry (with `☑ 同步保存到「身份凭证」库` expanding a mandatory `凭证名称` field).
struct IdentityCredentialSelectorSection: View {
    var model: AppModel
    var title: String = "身份凭证与认证"
    @Binding var identityID: UUID?; @Binding var username: String; @Binding var authentication: AuthenticationMethod
    @Binding var privateKeyPath: String; @Binding var privateKeyBookmarkBase64: String?
    @Binding var password: String; @Binding var passphrase: String; @Binding var rememberPassword: Bool
    @Binding var saveAsIdentity: Bool; @Binding var newIdentityName: String

    var editingExisting: Bool = false; var showRememberPasswordToggle: Bool = true
    var usernamePlaceholder: String = "例如 ubuntu / root"; var invalidField: IdentitySelectorInvalidField? = nil
    var ownerServerIDForKeygen: UUID? = nil; var ownerJumpIDForKeygen: UUID? = nil
    var ownerDisplayName: String = ""; var onDeployPublicKey: ((String) async throws -> SSHPublicKeyDeployResult)? = nil

    @State private var mode: IdentitySelectorMode
    @State private var overrideUsernameInSavedMode: Bool
    @State private var nestedEditorIdentity: SSHIdentityProfile?
    @State private var generatedKeyInfo: GeneratedSSHKeyInfo?
    @State private var isGeneratingKey = false; @State private var isDeployingKey = false
    @State private var copiedPublicKey = false; @State private var inlineFeedback: (ok: Bool, text: String)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        model: AppModel, title: String = "身份凭证与认证",
        identityID: Binding<UUID?>, username: Binding<String>, authentication: Binding<AuthenticationMethod>,
        privateKeyPath: Binding<String>, privateKeyBookmarkBase64: Binding<String?>,
        password: Binding<String>, passphrase: Binding<String> = .constant(""),
        rememberPassword: Binding<Bool> = .constant(true),
        saveAsIdentity: Binding<Bool>, newIdentityName: Binding<String>,
        editingExisting: Bool = false, showRememberPasswordToggle: Bool = true,
        usernamePlaceholder: String = "例如 ubuntu / root", invalidField: IdentitySelectorInvalidField? = nil,
        ownerServerIDForKeygen: UUID? = nil, ownerJumpIDForKeygen: UUID? = nil,
        ownerDisplayName: String = "", onDeployPublicKey: ((String) async throws -> SSHPublicKeyDeployResult)? = nil
    ) {
        self.model = model; self.title = title
        self._identityID = identityID; self._username = username; self._authentication = authentication
        self._privateKeyPath = privateKeyPath; self._privateKeyBookmarkBase64 = privateKeyBookmarkBase64
        self._password = password; self._passphrase = passphrase; self._rememberPassword = rememberPassword
        self._saveAsIdentity = saveAsIdentity; self._newIdentityName = newIdentityName
        self.editingExisting = editingExisting; self.showRememberPasswordToggle = showRememberPasswordToggle
        self.usernamePlaceholder = usernamePlaceholder; self.invalidField = invalidField
        self.ownerServerIDForKeygen = ownerServerIDForKeygen; self.ownerJumpIDForKeygen = ownerJumpIDForKeygen
        self.ownerDisplayName = ownerDisplayName; self.onDeployPublicKey = onDeployPublicKey
        let initMode: IdentitySelectorMode = identityID.wrappedValue != nil ? .savedIdentity : ((!editingExisting && !model.identities.isEmpty) ? .savedIdentity : .manual)
        self._mode = State(initialValue: initMode)
        let linkedUser = model.identity(for: identityID.wrappedValue)?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let curUser = username.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        self._overrideUsernameInSavedMode = State(initialValue: (!curUser.isEmpty && curUser != linkedUser) || linkedUser.isEmpty)
    }

    init(
        model: AppModel, title: String = "身份凭证与认证",
        identityID: Binding<UUID?>, username: Binding<String>, sshAuthentication: Binding<SSHAuthenticationMethod>,
        privateKeyPath: Binding<String>, privateKeyBookmarkBase64: Binding<String?>,
        password: Binding<String>, passphrase: Binding<String> = .constant(""),
        saveAsIdentity: Binding<Bool>, newIdentityName: Binding<String>,
        editingExisting: Bool = false, usernamePlaceholder: String = "例如 relay / ops",
        invalidField: IdentitySelectorInvalidField? = nil, ownerJumpIDForKeygen: UUID? = nil, ownerDisplayName: String = ""
    ) {
        let mapped = Binding<AuthenticationMethod>(
            get: { sshAuthentication.wrappedValue == .password ? .password : (sshAuthentication.wrappedValue == .privateKey ? .privateKey : .agent) },
            set: { sshAuthentication.wrappedValue = $0 == .password ? .password : ($0 == .privateKey ? .privateKey : .automatic) }
        )
        self.init(model: model, title: title, identityID: identityID, username: username, authentication: mapped,
                  privateKeyPath: privateKeyPath, privateKeyBookmarkBase64: privateKeyBookmarkBase64,
                  password: password, passphrase: passphrase, saveAsIdentity: saveAsIdentity, newIdentityName: newIdentityName,
                  editingExisting: editingExisting, showRememberPasswordToggle: false, usernamePlaceholder: usernamePlaceholder,
                  invalidField: invalidField, ownerJumpIDForKeygen: ownerJumpIDForKeygen, ownerDisplayName: ownerDisplayName)
    }

    static func validateManualSync(identityID: UUID?, saveAsIdentity: Bool, newIdentityName: String) -> (message: String, field: IdentitySelectorInvalidField)? {
        guard identityID == nil, saveAsIdentity else { return nil }
        let trimmed = newIdentityName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("已勾选同步保存到身份凭证库，请填写「凭证名称」（必填）。", .newIdentityName) }
        guard trimmed.utf8.count <= 128, trimmed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            return ("身份凭证名称格式无效或过长（最多 128 字节）。", .newIdentityName)
        }
        return nil
    }

    private var selectedIdentity: SSHIdentityProfile? { model.identity(for: identityID) }
    private var resolvedManualPublicKey: String? {
        if let pub = generatedKeyInfo?.publicKey, !pub.isEmpty { return pub }
        if let sid = ownerServerIDForKeygen, privateKeyPath.lowercased().hasPrefix("keychain://") { return model.cachedKeychainPublicKey(for: sid)?.publicKey }
        if let jid = ownerJumpIDForKeygen, privateKeyPath.lowercased().hasPrefix("keychain://") { return model.cachedKeychainPublicKey(for: jid)?.publicKey }
        return model.readLocalPublicKey(forPrivateKeyPath: privateKeyPath)
    }

    var body: some View {
        let badge = (mode == .savedIdentity ? selectedIdentity.map { "复用凭证 · \(cleanLabel($0.displayName))" } : nil) ?? authentication.title
        return SettingsInspectorGroup(title, badge: badge) {
            SettingsSegmentedBar(
                options: [(label: "选用已有凭证", value: IdentitySelectorMode.savedIdentity), (label: "手动输入", value: IdentitySelectorMode.manual)],
                selection: Binding(get: { mode }, set: { switchMode(to: $0) })
            )
            if mode == .savedIdentity { savedIdentitySection } else { manualInputSection }
            if let inlineFeedback {
                SettingsCallout(text: inlineFeedback.text, icon: inlineFeedback.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                                tint: inlineFeedback.ok ? MonitorColor.mint : MonitorColor.coral).padding(.top, 2)
            }
        }
        .onAppear { if mode == .savedIdentity, identityID == nil, let first = model.identities.first { applySelectedIdentity(first) } }
        .onChange(of: identityID) { _, next in if let next, let p = model.identity(for: next) { mode = .savedIdentity; syncMetadataFromIdentity(p) } }
        .sheet(item: $nestedEditorIdentity) { initial in
            SSHIdentityEditorSheet(model: model, initialIdentity: initial, embeddedInSystemSheet: true, onClose: { nestedEditorIdentity = nil },
                                   onSaved: { saved in nestedEditorIdentity = nil; mode = .savedIdentity; applySelectedIdentity(saved) })
        }
    }

    @ViewBuilder
    private var savedIdentitySection: some View {
        SettingsCardDivider()
        if model.identities.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("当前凭证库暂无已保存的身份凭证").font(.system(size: 12, weight: .medium))
                Text("创建可复用的账号密码或 SSH 密钥凭证，后续所有服务器与跳板机均可一键选用。").font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
                HStack(spacing: 8) {
                    Button { nestedEditorIdentity = SSHIdentityProfile() } label: { Label("新建身份凭证…", systemImage: "plus") }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true)).fixedSize()
                    Button("改用手动输入") { switchMode(to: .manual) }.buttonStyle(.link).font(.system(size: 11.5))
                }
            }.padding(.vertical, 4)
        } else {
            SettingsInspectorRow("选择身份凭证") {
                HStack(spacing: 6) {
                    Menu {
                        ForEach(model.identities) { item in
                            Button { applySelectedIdentity(item) } label: {
                                HStack {
                                    Text("\(cleanLabel(item.displayName))\(item.username.isEmpty ? "" : " (\(item.username))") · \(item.authentication.title)")
                                    if item.id == identityID { Image(systemName: "checkmark") }
                                }
                            }
                        }
                        Divider()
                        Button { nestedEditorIdentity = SSHIdentityProfile() } label: { Label("新建身份凭证…", systemImage: "plus") }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: selectedIdentity?.authentication == .password ? "person.badge.key.fill" : "key.fill").font(.system(size: 11, weight: .semibold))
                            Text(selectedIdentity.map { cleanLabel($0.displayName) } ?? "请选择凭证…").font(.system(size: 12, weight: .medium)).lineLimit(1)
                        }.frame(width: 150, alignment: .leading)
                    }.menuStyle(.borderedButton).controlSize(.small)

                    if let current = selectedIdentity {
                        Button { nestedEditorIdentity = current } label: { Image(systemName: "slider.horizontal.3").font(.system(size: 11)) }.controlSize(.small).help("编辑此身份凭证")
                    }
                }
            }
            if let profile = selectedIdentity {
                selectedIdentitySummaryBox(profile)
                SettingsCardDivider()
                let hasDefaultUser = !profile.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if hasDefaultUser && !overrideUsernameInSavedMode {
                    SettingsInspectorRow("登录账号", subtitle: "沿用凭证默认账号") {
                        HStack(spacing: 8) {
                            Text(profile.username).font(.system(size: 12, weight: .medium, design: .monospaced))
                            Button("单机覆盖…") { overrideUsernameInSavedMode = true }.controlSize(.mini)
                        }
                    }
                } else {
                    SettingsInspectorRow(hasDefaultUser ? "单机覆盖账号" : "登录账号（必填）", subtitle: hasDefaultUser ? "仅覆盖当前连接用户名" : "此凭证未预设账号，请填写") {
                        HStack(spacing: 6) {
                            SettingsTextInput(title: hasDefaultUser ? profile.username : usernamePlaceholder, text: $username, monospaced: true, invalid: invalidField == .username)
                                .frame(width: hasDefaultUser ? 140 : 196)
                            if hasDefaultUser { Button("恢复默认") { username = profile.username; overrideUsernameInSavedMode = false }.controlSize(.mini).fixedSize() }
                        }
                    }
                }
            } else if identityID != nil {
                SettingsCallout(text: "原绑定的身份凭证已被移除，请重选凭证或改用手动输入。", icon: "exclamationmark.triangle.fill", tint: MonitorColor.copper)
            }
        }
    }

    private func selectedIdentitySummaryBox(_ profile: SSHIdentityProfile) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                SettingsTagPill(text: profile.authentication.title, tint: MonitorColor.mint)
                if profile.authentication == .privateKey {
                    SettingsTagPill(text: profile.usesKeychainPrivateKey ? "钥匙串私钥" : "本地私钥", tint: MonitorColor.blue)
                } else if profile.authentication == .password && profile.hasSavedPassword {
                    SettingsTagPill(text: "密码已存钥匙串", tint: MonitorColor.blue)
                }
                Spacer(minLength: 4)
                if let pub = profile.publicKey, !pub.isEmpty {
                    copyPubButton(pub)
                    if let onDeployPublicKey { deployPubButton(pub, via: onDeployPublicKey) }
                }
            }
            if let fp = profile.fingerprint, !fp.isEmpty {
                Text(fp).font(.system(size: 10, design: .monospaced)).foregroundStyle(SettingsPalette.tertiaryText).lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7).background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(SettingsPalette.cardBorder, lineWidth: 1) }
    }

    @ViewBuilder
    private var manualInputSection: some View {
        SettingsCardDivider()
        SettingsSegmentedBar(options: [(label: "账号密码", value: AuthenticationMethod.password), (label: "SSH 私钥", value: AuthenticationMethod.privateKey), (label: "SSH 代理", value: AuthenticationMethod.agent)], selection: $authentication)
        SettingsCardDivider()
        SettingsInspectorRow("登录账号") { SettingsTextInput(title: usernamePlaceholder, text: $username, monospaced: true, invalid: invalidField == .username).frame(width: 196) }
        if authentication == .password {
            SettingsCardDivider()
            SettingsInspectorRow("登录密码", subtitle: "留空时优先读取钥匙串或连接时弹窗") {
                SettingsPasswordInput(text: $password, placeholder: "输入 SSH 登录密码", invalid: invalidField == .password).frame(width: 196).disabled(model.isDemo)
            }
            if showRememberPasswordToggle && !saveAsIdentity {
                SettingsCardDivider()
                SettingsInspectorRow("记住密码到钥匙串", subtitle: password.isEmpty ? "留空时优先读取已存凭据" : "认证通过后存入钥匙串") {
                    Toggle("记住密码", isOn: $rememberPassword).labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(password.isEmpty || model.isDemo)
                }
            }
        } else if authentication == .privateKey {
            manualPrivateKeyControls
        } else {
            SettingsNote(text: "自动使用当前系统会话的 ssh-agent 密钥代理认证。", icon: "lock.shield")
        }
        SettingsCardDivider()
        SettingsInspectorRow("同步保存到「身份凭证」库", subtitle: "保存时一并沉淀为可复用的具名身份凭证") {
            Toggle("同步保存", isOn: Binding(get: { saveAsIdentity }, set: { val in
                if reduceMotion { saveAsIdentity = val } else { withAnimation(.easeOut(duration: 0.14)) { saveAsIdentity = val } }
            })).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
        if saveAsIdentity {
            SettingsInspectorRow("凭证名称（必填）", subtitle: "请为该可复用身份凭证起一个清晰的名称") {
                SettingsTextInput(title: "必填，如 生产通用密钥 / 运维账号", text: $newIdentityName, invalid: invalidField == .newIdentityName).frame(width: 196)
            }
        }
    }

    @ViewBuilder
    private var manualPrivateKeyControls: some View {
        SettingsCardDivider()
        if privateKeyPath.lowercased().hasPrefix("keychain://") {
            SettingsInspectorRow("私钥来源") {
                HStack(spacing: 6) {
                    SettingsTagPill(text: "钥匙串内建私钥", tint: MonitorColor.mint)
                    Button("更换本地文件…", action: chooseManualPrivateKey).controlSize(.small).fixedSize()
                }
            }
        } else {
            SettingsInspectorRow("私钥路径") {
                HStack(spacing: 6) {
                    SettingsTextInput(title: "~/.ssh/id_ed25519", text: $privateKeyPath, monospaced: true, invalid: invalidField == .privateKey).frame(width: 134)
                    Button("选择…", action: chooseManualPrivateKey).controlSize(.small).fixedSize()
                }
            }
        }
        HStack(spacing: 8) {
            if ownerServerIDForKeygen != nil || ownerJumpIDForKeygen != nil {
                Button(action: generateManualEd25519Key) {
                    HStack(spacing: 4) {
                        if isGeneratingKey { ProgressView().controlSize(.mini) } else { Image(systemName: "key.fill").font(.system(size: 10.5, weight: .semibold)) }
                        Text("生成 Ed25519 密钥")
                    }
                }.buttonStyle(SettingsNeutralButtonStyle(compact: true)).fixedSize().disabled(isGeneratingKey || isDeployingKey)
            }
            if let pub = resolvedManualPublicKey, !pub.isEmpty {
                copyPubButton(pub)
                if let onDeployPublicKey { deployPubButton(pub, via: onDeployPublicKey) }
            }
            Spacer(minLength: 0)
        }.padding(.vertical, 2)
        SettingsInspectorRow("私钥口令（选填）", subtitle: "加密私钥可预填口令存入钥匙串") {
            SettingsPasswordInput(text: $passphrase, placeholder: "无加密口令请留空").frame(width: 196).disabled(model.isDemo)
        }
    }

    private func copyPubButton(_ pub: String) -> some View {
        Button {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(pub, forType: .string); copiedPublicKey = true
            Task { try? await Task.sleep(for: .seconds(1.5)); copiedPublicKey = false }
        } label: { Text(copiedPublicKey ? "✓ 已复制公钥" : "复制公钥").font(.system(size: 10.5, weight: .medium)).foregroundStyle(copiedPublicKey ? MonitorColor.mint : MonitorColor.blue) }.buttonStyle(.plain)
    }

    private func deployPubButton(_ pub: String, via handler: @escaping (String) async throws -> SSHPublicKeyDeployResult) -> some View {
        Button {
            isDeployingKey = true; inlineFeedback = nil
            Task {
                defer { isDeployingKey = false }
                do { let res = try await handler(pub); inlineFeedback = (res.ok, res.message.isEmpty ? "公钥已部署至远端 authorized_keys。" : cleanLabel(res.message)) }
                catch { inlineFeedback = (false, SSHOutputSanitizer.clean(error.localizedDescription)) }
            }
        } label: { Text(isDeployingKey ? "部署中…" : "部署公钥").font(.system(size: 10.5, weight: .medium)).foregroundStyle(MonitorColor.mint) }.buttonStyle(.plain).disabled(isDeployingKey)
    }

    private func switchMode(to next: IdentitySelectorMode) {
        mode = next; inlineFeedback = nil
        if next == .savedIdentity {
            saveAsIdentity = false
            if identityID == nil, let first = model.identities.first { applySelectedIdentity(first) }
        } else {
            if let old = selectedIdentity {
                if username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { username = old.username }
                authentication = old.authentication
                privateKeyPath = old.usesKeychainPrivateKey ? "" : old.privateKeyPath
                privateKeyBookmarkBase64 = old.usesKeychainPrivateKey ? nil : old.privateKeyBookmarkBase64
            }
            identityID = nil
        }
    }

    private func applySelectedIdentity(_ profile: SSHIdentityProfile) { identityID = profile.id; saveAsIdentity = false; syncMetadataFromIdentity(profile) }
    private func syncMetadataFromIdentity(_ profile: SSHIdentityProfile) {
        authentication = profile.authentication; privateKeyPath = profile.privateKeyPath; privateKeyBookmarkBase64 = profile.privateKeyBookmarkBase64
        let pUser = profile.username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !overrideUsernameInSavedMode || username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { username = pUser; overrideUsernameInSavedMode = pUser.isEmpty }
    }

    private func chooseManualPrivateKey() {
        let picker = NSOpenPanel(); picker.title = "选择 SSH 私钥"; picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false; picker.showsHiddenFiles = true; picker.directoryURL = model.defaultSSHDirectoryURL()
        picker.presentNonBlocking { response in
            guard response == .OK, let url = picker.url else { return }
            privateKeyPath = url.path; privateKeyBookmarkBase64 = try? CredentialsStore.makeSecurityScopedBookmarkBase64(for: url); generatedKeyInfo = nil
        }
    }

    private func generateManualEd25519Key() {
        isGeneratingKey = true; inlineFeedback = nil
        Task {
            defer { isGeneratingKey = false }
            do {
                let info: GeneratedSSHKeyInfo
                if let sid = ownerServerIDForKeygen { info = try await model.generateEd25519SSHKey(for: sid, displayName: ownerDisplayName) }
                else if let jid = ownerJumpIDForKeygen { info = try await model.generateEd25519KeyForJumpChannel(channelID: jid, displayName: ownerDisplayName) }
                else { return }
                generatedKeyInfo = info; privateKeyPath = info.privateKeyPath; privateKeyBookmarkBase64 = nil; authentication = .privateKey
                inlineFeedback = (true, "已生成 Ed25519 密钥并存入钥匙串。")
            } catch { inlineFeedback = (false, SSHOutputSanitizer.clean(error.localizedDescription)) }
        }
    }
}
