import AppKit
import SwiftUI
import SSHMonCore

struct ServerInspectorKeyVaultSection: View {
    @Environment(\.sshKeyWriteEditor) private var keyEditor
    @Environment(\.serverEditorBinding) private var editor
    var model: AppModel
    @Binding var draft: ServerDefinition
    let password: String

    @State private var generatedKey: AirTTYGeneratedKeyPair?
    @State private var isGenerating = false
    @State private var isDeploying = false
    @State private var copiedPublicKey = false
    @State private var feedback: (ok: Bool, text: String)?

    private var cachedKeychainEntry: (publicKey: String, fingerprint: String)? {
        guard draft.usesKeychainPrivateKey || draft.usesSecureEnclavePrivateKey else { return nil }
        return model.cachedKeychainPublicKey(for: draft.id)
    }

    private var resolvedPublicKey: String? {
        if let key = generatedKey?.publicKey, !key.isEmpty {
            return key
        }
        if let cached = cachedKeychainEntry?.publicKey, !cached.isEmpty {
            return cached
        }
        return model.readLocalPublicKey(forPrivateKeyPath: draft.privateKeyPath)
    }

    private var resolvedFingerprint: String? {
        if let fp = generatedKey?.fingerprint, !fp.isEmpty { return fp }
        if let fp = cachedKeychainEntry?.fingerprint, !fp.isEmpty { return fp }
        return nil
    }

    private var badgeText: String {
        if draft.usesSecureEnclavePrivateKey { return "安全隔区硬件密钥" }
        if draft.usesKeychainPrivateKey { return "已安全存入钥匙串" }
        return resolvedPublicKey != nil ? "公钥就绪" : "免密登录"
    }

    private var canDeploy: Bool {
        guard resolvedPublicKey != nil, !isDeploying, !isGenerating, !model.isShuttingDown else { return false }
        let host = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = draft.username.trimmingCharacters(in: .whitespacesAndNewlines)
        return !host.isEmpty && !user.isEmpty
    }

    var body: some View {
        SettingsInspectorGroup(
            "Ed25519 密钥与公钥部署",
            badge: badgeText
        ) {
            HStack(spacing: 8) {
                Button {
                    generateKey()
                } label: {
                    HStack(spacing: 5) {
                        if isGenerating {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "key.fill")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        Text("生成 Ed25519 密钥")
                    }
                }
                .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                .fixedSize()
                .disabled(isGenerating || isDeploying || model.isShuttingDown)

                Button {
                    generateSecureEnclaveKey()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "touchid")
                            .font(.system(size: 11, weight: .semibold))
                        Text("安全隔区密钥")
                    }
                }
                .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                .fixedSize()
                .disabled(isGenerating || isDeploying || model.isShuttingDown)
                .help("在 Apple 安全隔区生成不可导出的 P-256 硬件私钥（Touch ID 授权签名）")

                Button {
                    deployKey()
                } label: {
                    HStack(spacing: 5) {
                        if isDeploying {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.up.to.line.compact")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        Text("一键部署公钥到服务器")
                    }
                }
                .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                .fixedSize()
                .disabled(!canDeploy)
                .help("使用当前密码或弹窗认证，幂等写入远端 ~/.ssh/authorized_keys")

                Spacer(minLength: 0)
            }

            if let publicKey = resolvedPublicKey {
                SettingsCardDivider()
                publicKeyPreviewBox(publicKey)
            }

            if let feedback {
                SettingsCallout(
                    text: feedback.text,
                    icon: feedback.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                    tint: feedback.ok ? MonitorColor.mint : MonitorColor.coral
                )
                .padding(.top, 2)
            }

            SettingsNote(
                text: "生成的 Ed25519 私钥直接存入 macOS 钥匙串（不静默写入 ~/.ssh），随时可导出公钥，并支持一键幂等部署至远端 ~/.ssh/authorized_keys。",
                icon: "lock.shield"
            )
            .padding(.top, 2)
        }
        .onChange(of: draft.id) { _, _ in
            generatedKey = nil
            feedback = nil
            copiedPublicKey = false
        }
    }

    private func publicKeyPreviewBox(_ publicKey: String) -> some View {
        let shortID = String(draft.id.uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("当前公钥 (.pub)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                if draft.usesKeychainPrivateKey {
                    SettingsTagPill(text: "已安全存入钥匙串", tint: MonitorColor.mint)
                }
                if let fingerprint = resolvedFingerprint {
                    SettingsTagPill(text: cleanLabel(fingerprint), tint: MonitorColor.blue)
                }
                Spacer(minLength: 4)
                Button {
                    model.exportSSHKeyToDisk(
                        content: publicKey,
                        suggestedFilename: "sshmon_ed25519_\(shortID).pub"
                    ) { result in
                        switch result {
                        case .success(let url):
                            feedback = (true, "已导出公钥至：\(cleanLabel(url.lastPathComponent))")
                        case .failure(let error):
                            feedback = (false, "导出公钥失败：\(SSHOutputSanitizer.clean(error.localizedDescription))")
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 10, weight: .medium))
                        Text("导出公钥…")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(MonitorColor.secondary)
                }
                .buttonStyle(.plain)
                .fixedSize()

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(publicKey, forType: .string)
                    copiedPublicKey = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.8))
                        copiedPublicKey = false
                    }
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: copiedPublicKey ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .medium))
                        Text(copiedPublicKey ? "已复制" : "复制公钥")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(copiedPublicKey ? MonitorColor.mint : MonitorColor.blue)
                }
                .buttonStyle(.plain)
                .fixedSize()
            }

            Text(publicKey)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(MonitorColor.text.opacity(0.88))
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
        }
    }

    private func generateKey() {
        isGenerating = true
        feedback = nil
        let targetDraft = draft
        Task {
            defer { isGenerating = false }
            do {
                let info = try await model.generateEd25519SSHKey(for: targetDraft, editor: keyEditor)
                generatedKey = info
                draft.privateKeyPath = info.privateKeyPath
                draft.privateKeyBookmarkBase64 = nil
                draft.authentication = .privateKey
                feedback = (true, "已生成 Ed25519 密钥并安全存入钥匙串，现可一键部署公钥至服务器。")
            } catch {
                feedback = (false, SSHOutputSanitizer.clean(error.localizedDescription))
            }
        }
    }

    private func generateSecureEnclaveKey() {
        isGenerating = true
        feedback = nil
        defer { isGenerating = false }
        do {
            let info = try model.generateSecureEnclaveSSHKey(for: draft.id, displayName: draft.displayName, editor: keyEditor)
            generatedKey = info
            draft.privateKeyPath = info.privateKeyPath
            draft.privateKeyBookmarkBase64 = nil
            draft.authentication = .privateKey
            feedback = (true, "已在安全隔区生成硬件绑定密钥（签名需 Touch ID），现可一键部署公钥。")
        } catch {
            feedback = (false, SSHOutputSanitizer.clean(error.localizedDescription))
        }
    }

    private func deployKey() {
        guard let publicKey = resolvedPublicKey else { return }
        isDeploying = true
        feedback = nil
        let targetDraft = draft
        let currentPassword = password.isEmpty ? nil : password
        Task {
            defer { isDeploying = false }
            do {
                let result = try await model.deploySSHPublicKey(
                    draft: targetDraft,
                    publicKey: publicKey,
                    password: currentPassword, editor: editor
                )
                let defaultText = result.alreadyInstalled
                    ? "公钥已存在于远端 ~/.ssh/authorized_keys，无需重复写入。"
                    : "公钥已成功部署至远端 ~/.ssh/authorized_keys。"
                let message = result.message.trimmingCharacters(in: .whitespacesAndNewlines)
                feedback = (result.ok, message.isEmpty ? defaultText : cleanLabel(message))
            } catch {
                feedback = (false, SSHOutputSanitizer.clean(error.localizedDescription))
            }
        }
    }
}
