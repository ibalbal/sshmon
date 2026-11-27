import SSHMonCore
import SwiftUI
import UIKit

struct ServerKeyVaultSection: View {
    @Binding var authMethod: AuthenticationMethod
    @Binding var privateKeyPEM: String
    @Binding var passphrase: String

    let draftPassword: String
    let serverLabel: String
    let makeDeployConnection: (_ overridePassword: String?) -> Result<MobileNativeSSHConnectionPayload, MobileBridgeError>

    @State private var generatedKey: GeneratedSSHKeyInfo?
    @State private var publicKeyText: String = ""
    @State private var oneTimePassword: String = ""
    @State private var isGenerating = false
    @State private var isDeploying = false
    @State private var deployResult: SSHPublicKeyDeployResult?
    @State private var actionError: String = ""
    @State private var copiedPublicKey = false
    @State private var activePrompt: MobileSSHPromptItem?
    @State private var lastPromptDismissedAt: Date?
    @State private var deployTask: Task<Void, Never>?
    @State private var promptPollTask: Task<Void, Never>?

    private var hasPublicKey: Bool {
        !publicKeyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Section {
            Button {
                generateKey()
            } label: {
                HStack(spacing: 8) {
                    if isGenerating {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "key.fill")
                            .font(MobileType.subheadlineStrong)
                    }
                    Text(isGenerating ? "正在生成 Ed25519 密钥…" : "生成 Ed25519 密钥")
                        .font(MobileType.subheadlineStrong)
                }
                .frame(maxWidth: .infinity, minHeight: 36)
            }
            .disabled(isGenerating || isDeploying)

            if let info = generatedKey {
                generatedKeyPreview(info)
            } else if authMethod == .privateKey {
                manualPublicKeyRow
            }

            if hasPublicKey {
                deployControls
            }

            if let res = deployResult {
                deployFeedbackRow(res)
            }

            if !actionError.isEmpty {
                Label(actionError, systemImage: "exclamationmark.triangle.fill")
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.coral)
            }
        } header: {
            Text("Ed25519 密钥与公钥部署")
        } footer: {
            Text("生成后私钥会自动填入并切换为私钥认证，保存时加密存入本机钥匙串；部署公钥会幂等写入远端 ~/.ssh/authorized_keys。")
        }
        .onDisappear {
            cancelDeploy()
        }
        .sheet(item: $activePrompt) { item in
            if item.isHostKeyPrompt {
                HostKeyVerificationModal(prompt: item.asMobilePromptEvent) { approved in
                    respondToPrompt(item, accepted: approved, secret: "", remember: approved)
                }
            } else {
                TwoFactorPromptModal(
                    prompt: item,
                    onSubmit: { respondToPrompt(item, accepted: true, secret: $0, remember: false) },
                    onCancel: { respondToPrompt(item, accepted: false, secret: "", remember: false) }
                )
            }
        }
    }

    private func generatedKeyPreview(_ info: GeneratedSSHKeyInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(MobilePalette.pulse)
                    .font(MobileType.footnoteStrong)
                Text("已生成新 Ed25519 密钥对")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.pulse)
                Spacer()
                Button(copiedPublicKey ? "已复制公钥" : "复制公钥") {
                    UIPasteboard.general.string = info.publicKey
                    copiedPublicKey = true
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    Task { try? await Task.sleep(for: .seconds(1.5)); copiedPublicKey = false }
                }
                .font(MobileType.captionStrong)
            }
            if !info.fingerprint.isEmpty {
                Text("SHA256 指纹：\(info.fingerprint)")
                    .font(MobileType.monoCaption)
                    .foregroundStyle(MobilePalette.text)
                    .textSelection(.enabled)
            }
            Text(info.publicKey)
                .font(MobileType.monoMicro)
                .foregroundStyle(MobilePalette.secondary)
                .lineLimit(3)
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .padding(.vertical, 2)
    }

    private var manualPublicKeyRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("待部署公钥（.pub 单行，选填）")
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.secondary)
                Spacer()
                Button("粘贴公钥") {
                    if let pasted = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !pasted.isEmpty {
                        publicKeyText = pasted
                    }
                }
                .font(MobileType.captionStrong)
            }
            TextField("ssh-ed25519 AAAA... comment", text: $publicKeyText)
                .font(MobileType.monoCaption)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
    }

    @ViewBuilder
    private var deployControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            SecureField(
                draftPassword.isEmpty ? "一次性登录密码（用于部署公钥，不保存）" : "临时覆盖登录密码（留空则使用当前密码）",
                text: $oneTimePassword
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()

            HStack(spacing: 10) {
                Button {
                    startDeploy()
                } label: {
                    HStack(spacing: 8) {
                        if isDeploying {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.up.to.line.circle.fill")
                                .font(MobileType.subheadlineStrong)
                        }
                        Text(isDeploying ? "正在部署公钥到服务器…" : "一键部署公钥到服务器")
                            .font(MobileType.subheadlineStrong)
                    }
                    .frame(maxWidth: .infinity, minHeight: 36)
                }
                .disabled(isDeploying || isGenerating)

                if isDeploying {
                    Button("取消", role: .cancel) {
                        cancelDeploy()
                    }
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(MobilePalette.coral)
                }
            }
        }
    }

    private func deployFeedbackRow(_ res: SSHPublicKeyDeployResult) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: res.ok ? (res.alreadyInstalled ? "checkmark.circle" : "checkmark.circle.fill") : "xmark.circle.fill")
                .foregroundStyle(res.ok ? (res.alreadyInstalled ? MobilePalette.accent : MobilePalette.pulse) : MobilePalette.coral)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(
                    res.ok
                        ? (res.alreadyInstalled ? "公钥已安装（无需重复写入）" : "公钥部署成功")
                        : "公钥部署失败"
                )
                .font(MobileType.captionStrong)
                .foregroundStyle(res.ok ? (res.alreadyInstalled ? MobilePalette.accent : MobilePalette.pulse) : MobilePalette.coral)
                if !res.message.isEmpty {
                    Text(res.message)
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                }
                if !res.fingerprint.isEmpty {
                    Text(res.fingerprint)
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.muted)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func generateKey() {
        actionError = ""
        deployResult = nil
        isGenerating = true
        let cleanLabel = serverLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let comment = cleanLabel.isEmpty ? "sshmon-ios" : "sshmon-ios-\(cleanLabel)"

        Task {
            defer { isGenerating = false }
            do {
                let info = try await MobileBridgeClient.shared.generateEd25519Key(comment: comment)
                generatedKey = info
                publicKeyText = info.publicKey
                privateKeyPEM = info.privateKeyPEM
                passphrase = ""
                authMethod = .privateKey
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } catch {
                actionError = error.localizedDescription
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    private func startDeploy() {
        cancelDeploy()
        actionError = ""
        deployResult = nil

        let pubLine = publicKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pubLine.isEmpty else {
            actionError = "请先生成 Ed25519 密钥或粘贴单行 OpenSSH 公钥。"
            return
        }

        let effectivePassword = oneTimePassword.isEmpty ? draftPassword : oneTimePassword
        let conn: MobileNativeSSHConnectionPayload
        switch makeDeployConnection(effectivePassword) {
        case .success(let built): conn = built
        case .failure(let err):
            actionError = err.localizedDescription
            return
        }

        let sessionID = "ios-deploy-\(UUID().uuidString.lowercased())"
        isDeploying = true

        promptPollTask = MobileBridgeClient.shared.makeSSHPromptPollingTask(
            sessionID: sessionID,
            lastDismissedAt: { lastPromptDismissedAt },
            onPrompt: { activePrompt = $0 }
        )

        deployTask = Task {
            defer {
                promptPollTask?.cancel(); promptPollTask = nil
                activePrompt = nil; isDeploying = false
            }
            do {
                let result = try await MobileBridgeClient.shared.deploySSHPublicKey(
                    conn, publicKey: pubLine, promptSessionID: sessionID
                )
                guard !Task.isCancelled else { return }
                deployResult = result
                UINotificationFeedbackGenerator().notificationOccurred(result.ok ? .success : .error)
            } catch {
                guard !Task.isCancelled else { return }
                actionError = error.localizedDescription
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    private func respondToPrompt(_ item: MobileSSHPromptItem, accepted: Bool, secret: String, remember: Bool) {
        if activePrompt?.id == item.id {
            lastPromptDismissedAt = Date()
            activePrompt = nil
        }
        Task {
            try? await MobileBridgeClient.shared.respondSSHPrompt(
                promptID: item.promptId, accepted: accepted, secret: secret, remember: remember
            )
        }
    }

    private func cancelDeploy() {
        if let pending = activePrompt {
            activePrompt = nil
            Task { try? await MobileBridgeClient.shared.respondSSHPrompt(promptID: pending.promptId, accepted: false) }
        }
        promptPollTask?.cancel(); promptPollTask = nil
        deployTask?.cancel(); deployTask = nil
        isDeploying = false
    }
}
