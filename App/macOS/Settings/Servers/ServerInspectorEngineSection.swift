import SwiftUI
import SSHMonCore

struct ServerInspectorEngineSection: View {
    @Binding var draft: ServerDefinition

    #if !SSHMON_MAS
    private var canUseSSHConfig: Bool {
        draft.jumpChannelID == nil && draft.peerNodeID == nil
    }

    private var showsSSHConfigNotice: Bool {
        draft.sshEngineMode == .native
            && draft.usesSSHConfig
            && canUseSSHConfig
    }
    #endif

    var body: some View {
        #if SSHMON_MAS
        EmptyView()
        #else
        SettingsInspectorGroup(
            "SSH 连接引擎",
            badge: draft.sshEngineMode == .native ? "推荐" : "兼容模式"
        ) {
            SettingsSegmentedBar(
                options: [
                    (label: "内建原生引擎（推荐）", value: SSHEngineMode.native),
                    (label: "系统 OpenSSH", value: SSHEngineMode.systemOpenSSH)
                ],
                selection: $draft.sshEngineMode
            )

            if draft.sshEngineMode == .native {
                SettingsNote(
                    text: "单 TCP 连接多路复用（监控 / 终端 / SFTP 共享隧道），原生支持连接阶段诊断、2FA 验证码、密钥一键部署与端口转发。",
                    icon: "bolt.shield"
                )
                .padding(.top, 2)
            } else {
                SettingsNote(
                    text: "调用系统 /usr/bin/ssh，完整兼容 ~/.ssh/config、ProxyJump、硬件安全密钥（FIDO2）与系统 ssh-agent。",
                    icon: "terminal"
                )
                .padding(.top, 2)
            }

            if canUseSSHConfig {
                SettingsCardDivider()

                SettingsInspectorRow("复用 ~/.ssh/config", subtitle: "系统 OpenSSH 模式下自动匹配 Host 别名") {
                    Toggle("复用 ~/.ssh/config", isOn: $draft.usesSSHConfig)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }

            if showsSSHConfigNotice {
                SettingsCallout(
                    text: "内建原生引擎直接连接主机地址与端口，不读取 ~/.ssh/config 别名；若依赖 SSH Config 别名请切换为「系统 OpenSSH」。",
                    icon: "info.circle.fill",
                    tint: MonitorColor.copper
                )
                .padding(.top, 2)
            }
        }
        #endif
    }
}
