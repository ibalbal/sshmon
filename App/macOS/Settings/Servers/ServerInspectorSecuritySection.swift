import SwiftUI
import SSHMonCore

struct ServerInspectorSecuritySection: View {
    @Bindable var model: AppModel
    let draft: ServerDefinition
    let editingExisting: Bool
    let busy: Bool
    let hasTypedPassword: Bool
    var password: String = ""
    let onRequestResetTrust: (ServerDefinition) -> Void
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

                    SettingsInspectorRow("主机指纹信任记录", subtitle: "重装系统后移除旧密钥") {
                        Button("重置信任的主机指纹…") {
                            onRequestResetTrust(draft)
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

                ServerInspectorDiagnosticCard(model: model, draft: draft, password: password)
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
