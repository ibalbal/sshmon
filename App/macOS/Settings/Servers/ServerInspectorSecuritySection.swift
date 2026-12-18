import SwiftUI
import SSHMonCore

struct ServerInspectorSecuritySection: View {
    @Bindable var model: AppModel
    let draft: ServerDefinition
    let editingExisting: Bool
    let busy: Bool
    let hasTypedPassword: Bool
    var password: String = ""
    let onOpenTrustList: () -> Void
    let onRequestForgetCredentials: (ServerDefinition) -> Void
    let onRequestDeleteServer: (ServerDefinition) -> Void

    private var isPeerSelf: Bool {
        draft.isPeerSelfHost && draft.peerNodeID != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !model.credentialMessage.isEmpty {
                SettingsCallout(text: model.credentialMessage, icon: "key.fill", tint: MonitorColor.mint)
            }

            if !isPeerSelf {
                SettingsInspectorGroup("钥匙串与主机指纹") {
                    SettingsInspectorRow("使用已保存的钥匙串凭据", subtitle: "临时关闭可重新输入密码") {
                        Toggle("使用已保存的凭据", isOn: $model.useSavedCredentials)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(hasTypedPassword)
                    }

                    SettingsCardDivider()

                    SettingsInspectorRow("主机指纹信任记录", subtitle: "查看并管理已保存的主机密钥") {
                        Button("管理受信任主机指纹…") {
                            onOpenTrustList()
                        }
                        .controlSize(.small)
                        .fixedSize()
                        .disabled(model.servers.first(where: { $0.id == draft.id }) != draft || model.isShuttingDown || model.isManagingCredentials)
                    }

                    SettingsCardDivider()

                    SettingsInspectorRow("已保存凭据清理", subtitle: "断开并删除钥匙串密码/口令") {
                        Button("清除已保存凭据…", role: .destructive) {
                            onRequestForgetCredentials(draft)
                        }
                        .controlSize(.small)
                        .fixedSize()
                        .disabled(model.servers.first(where: { $0.id == draft.id }) != draft || model.isShuttingDown || model.isManagingCredentials)
                    }
                }
            }

            if !model.diagnostic.isEmpty {
                SettingsDiagnosticView(title: model.connectionMessage, detail: model.diagnostic)
            } else {
                SettingsInspectorGroup("连接诊断日志") {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(MonitorColor.mint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("当前无异常连接日志")
                                .font(.system(size: 12, weight: .medium))
                            Text("SSH 握手与采集异常将自动脱敏记录于此。")
                                .font(.system(size: 11))
                                .foregroundStyle(MonitorColor.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 2)
                }
            }

            if editingExisting {
                SettingsInspectorGroup("危险操作") {
                    SettingsInspectorRow("移除服务器实例", subtitle: "同时清理关联凭据与脱敏快照") {
                        Button("删除此服务器…", role: .destructive) {
                            onRequestDeleteServer(draft)
                        }
                        .controlSize(.small)
                        .fixedSize()
                        .disabled(busy)
                    }
                }
            }
        }
    }
}

struct ServerHostKeyChangedBannerCard: View {
    let busy: Bool
    let onOpenTrustList: () -> Void

    var body: some View {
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
                Button("管理受信任主机指纹…") { onOpenTrustList() }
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

struct ServerPeerSelfInspectorCard: View {
    @Environment(\.serverEditorBinding) private var editor
    var model: AppModel
    let peerID: String
    @Binding var draft: ServerDefinition

    @State private var engineInspection: AirTTYEngineInspection = .checking
    @State private var isDeployingKey = false
    @State private var deploymentFeedback: (ok: Bool, message: String)?

    var body: some View {
        let peerStatus = model.meshController.peer(for: peerID)
        let peerLabel = peerStatus?.node.displayName ?? peerID
        return SettingsInspectorGroup("组网本机直连配置", badge: "免 sshd") {
            SettingsCallout(
                text: "通过 SSH Mon 加密 QUIC 通道直连对端电脑本机，无需开启系统 sshd 或配置 SSH 密码。",
                icon: "network.badge.shield.half.filled",
                tint: MonitorColor.mint
            )
            SettingsInspectorRow("绑定节点", subtitle: model.routeSource(for: draft).summary(languageCode: AppLanguageStore.shared.resolvedLanguageCode) ?? peerID) {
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
                SettingsTextInput(title: "例如：\(cleanLabel(peerLabel))", text: $draft.name).frame(width: 192)
            }

            SettingsCardDivider()
            ServerLinkTopologySection(model: model, draft: draft)

            SettingsCardDivider()
            SettingsInspectorRow("SSH 公钥") {
                AirTTYPublicKeyDeployButton(
                    publicKey: model.identity(for: draft.identityID)?.publicKey,
                    isDeploying: $isDeployingKey,
                    onDeploy: { try await model.deploySSHPublicKey(draft: draft, publicKey: $0, editor: editor) },
                    onFeedback: { deploymentFeedback = ($0, $1) }
                )
                .disabled(engineInspection.options?.auto.engine != .sshcore
                    && engineInspection.options?.auto.engine != .openssh)
            }
            if let explanation = engineInspection.keyDeploymentUnavailableReason?.keyDeploymentFootnote {
                Text(explanation)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if case let .failed(message) = engineInspection {
                Text(verbatim: message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let deploymentFeedback {
                SettingsCallout(
                    text: deploymentFeedback.message,
                    icon: deploymentFeedback.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                    tint: deploymentFeedback.ok ? MonitorColor.mint : MonitorColor.coral
                )
            }
        }
        .task(id: peerID) {
            engineInspection = .checking
            let inspection = await model.inspectEngine(for: draft)
            if !Task.isCancelled { engineInspection = inspection }
        }
    }
}
