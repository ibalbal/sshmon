import AppKit
import SwiftUI
import SSHMonCore
import SSHMonSSHMac

/// Extracted manual private-key & Secure Enclave controls for `IdentityCredentialSelectorSection`
/// so both SwiftUI View files stay compact (`<= 350` lines).
struct IdentityCredentialManualKeyControls: View {
    @Environment(\.sshKeyWriteEditor) private var keyEditor
    var model: AppModel
    @Binding var authentication: AuthenticationMethod
    @Binding var privateKeyPath: String
    @Binding var privateKeyBookmarkBase64: String?
    @Binding var passphrase: String
    let invalidPrivateKey: Bool
    let ownerServerIDForKeygen: UUID?
    let ownerJumpIDForKeygen: UUID?
    let ownerDisplayName: String
    let resolvedManualPublicKey: String?
    let onDeployPublicKey: ((String) async throws -> AirTTYDeployKeyResult)?
    let onGeneratedKey: (AirTTYGeneratedKeyPair, String) -> Void
    let onClearGeneratedKey: () -> Void
    let onFeedback: (Bool, String) -> Void

    @State private var isGeneratingKey = false
    @State private var isDeployingKey = false
    @State private var copiedPublicKey = false
    @Environment(\.settingsCreationLayout) private var layout

    private var isKeychainKey: Bool { privateKeyPath.lowercased().hasPrefix("keychain://") }
    private var isSecureEnclaveKey: Bool { privateKeyPath.lowercased().hasPrefix("se://") }

    var body: some View {
        SettingsCardDivider()
        if isSecureEnclaveKey {
            SettingsInspectorRow("私钥来源") {
                HStack(spacing: 6) {
                    SettingsTagPill(text: "安全隔区硬件密钥 (Touch ID)", tint: MonitorColor.mint)
                    Button("更换本地文件…", action: chooseManualPrivateKey).controlSize(.small).fixedSize()
                }
            }
        } else if isKeychainKey {
            SettingsInspectorRow("私钥来源") {
                HStack(spacing: 6) {
                    SettingsTagPill(text: "钥匙串内建私钥", tint: MonitorColor.mint)
                    Button("更换本地文件…", action: chooseManualPrivateKey).controlSize(.small).fixedSize()
                }
            }
        } else {
            SettingsInspectorRow("私钥路径") {
                HStack(spacing: 6) {
                    SettingsTextInput(title: "~/.ssh/id_ed25519", text: $privateKeyPath, monospaced: true, invalid: invalidPrivateKey)
                        .frame(width: layout.isForm ? nil : 134)
                    Button("选择…", action: chooseManualPrivateKey).controlSize(.small).fixedSize()
                }
            }
        }

        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { keyActions }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 6) { keyActions }
        }
        .padding(.vertical, 2)

        if !isSecureEnclaveKey {
            SettingsInspectorRow("私钥口令（选填）", subtitle: "加密私钥可预填口令存入钥匙串") {
                SettingsPasswordInput(text: $passphrase, placeholder: "无加密口令请留空")
                    .frame(width: layout.isForm ? nil : 196)
                    .disabled(model.isDemo)
            }
        }
    }

    private var keyActions: some View {
        Group {
            if ownerServerIDForKeygen != nil || ownerJumpIDForKeygen != nil {
                Button(action: generateEd25519Key) {
                    HStack(spacing: 4) {
                        if isGeneratingKey { ProgressView().controlSize(.mini) }
                        else { Image(systemName: "key.fill").font(.system(size: 10.5, weight: .semibold)) }
                        Text("生成 Ed25519")
                    }
                }
                .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                .fixedSize()
                .disabled(isGeneratingKey || isDeployingKey)

                if model.isDemo || SecureEnclaveKeyManager.shared.isHardwareAvailable {
                    Button(action: generateSecureEnclaveKey) {
                        HStack(spacing: 4) {
                            Image(systemName: "touchid").font(.system(size: 10.5, weight: .semibold))
                            Text("安全隔区密钥")
                        }
                    }
                    .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    .fixedSize()
                    .disabled(isGeneratingKey || isDeployingKey)
                    .help("在 Apple 安全隔区生成不可导出的 P-256 硬件私钥（Touch ID 授权签名）")
                }
            }
            if let pub = resolvedManualPublicKey, !pub.isEmpty {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(pub, forType: .string)
                    copiedPublicKey = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copiedPublicKey = false }
                } label: {
                    Text(copiedPublicKey ? "✓ 已复制公钥" : "复制公钥")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(copiedPublicKey ? MonitorColor.mint : MonitorColor.blue)
                }
                .buttonStyle(.plain)

                if let onDeployPublicKey {
                    AirTTYPublicKeyDeployButton(
                        publicKey: pub, isDeploying: $isDeployingKey,
                        onDeploy: onDeployPublicKey, onFeedback: onFeedback
                    )
                }
            }
        }
    }

    private func chooseManualPrivateKey() {
        let picker = NSOpenPanel()
        picker.title = "选择 SSH 私钥"
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.showsHiddenFiles = true
        picker.directoryURL = model.defaultSSHDirectoryURL()
        picker.presentNonBlocking { response in
            guard response == .OK, let url = picker.url else { return }
            privateKeyPath = url.path
            privateKeyBookmarkBase64 = try? CredentialsStore.makeSecurityScopedBookmarkBase64(for: url)
            onClearGeneratedKey()
        }
    }

    private func generateEd25519Key() {
        isGeneratingKey = true
        Task {
            defer { isGeneratingKey = false }
            do {
                let info: AirTTYGeneratedKeyPair
                if let sid = ownerServerIDForKeygen {
                    info = try await model.generateEd25519SSHKey(for: sid, displayName: ownerDisplayName, editor: keyEditor)
                } else if let jid = ownerJumpIDForKeygen {
                    info = try await model.generateEd25519KeyForJumpChannel(channelID: jid, displayName: ownerDisplayName, editor: keyEditor)
                } else { return }
                privateKeyPath = info.privateKeyPath
                privateKeyBookmarkBase64 = nil
                authentication = .privateKey
                onGeneratedKey(info, "已生成 Ed25519 密钥并存入钥匙串。")
            } catch {
                onFeedback(false, SSHOutputSanitizer.clean(error.localizedDescription))
            }
        }
    }

    private func generateSecureEnclaveKey() {
        isGeneratingKey = true
        defer { isGeneratingKey = false }
        do {
            let info: AirTTYGeneratedKeyPair
            if let sid = ownerServerIDForKeygen {
                info = try model.generateSecureEnclaveSSHKey(for: sid, displayName: ownerDisplayName, editor: keyEditor)
            } else if let jid = ownerJumpIDForKeygen {
                info = try model.generateSecureEnclaveKeyForJumpChannel(channelID: jid, displayName: ownerDisplayName, editor: keyEditor)
            } else { return }
            privateKeyPath = info.privateKeyPath
            privateKeyBookmarkBase64 = nil
            passphrase = ""
            authentication = .privateKey
            onGeneratedKey(info, "已在安全隔区生成硬件绑定密钥（签名时需 Touch ID 验证）。")
        } catch {
            onFeedback(false, SSHOutputSanitizer.clean(error.localizedDescription))
        }
    }
}

struct AirTTYPublicKeyDeployButton: View {
    let publicKey: String?
    @Binding var isDeploying: Bool
    let onDeploy: (String) async throws -> AirTTYDeployKeyResult
    let onFeedback: (Bool, String) -> Void

    var body: some View {
        Button {
            guard let publicKey else { return }
            isDeploying = true
            Task {
                defer { isDeploying = false }
                do {
                    let result = try await onDeploy(publicKey)
                    onFeedback(result.ok, result.message.isEmpty
                        ? "公钥已部署至远端 authorized_keys。" : cleanLabel(result.message))
                } catch {
                    let message = (error as? AirTTYConnError)?.connectionPresentationMessage ?? error.localizedDescription
                    onFeedback(false, SSHOutputSanitizer.clean(message))
                }
            }
        } label: {
            Text(isDeploying ? "部署中…" : "部署公钥")
        }
        .controlSize(.small)
        .disabled(isDeploying || publicKey?.isEmpty != false)
    }
}
