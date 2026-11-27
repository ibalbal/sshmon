import AppKit
import SwiftUI
import SSHMonCore
import SSHMonSSHMac

struct ServerInspectorAuthSection: View {
    var model: AppModel
    @Binding var draft: ServerDefinition
    @Binding var password: String
    @Binding var rememberPassword: Bool
    let editingExisting: Bool
    let invalidInput: ConnectionInput?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !(draft.isPeerSelfHost && draft.peerNodeID != nil) {
                authenticationGroup
                ServerInspectorKeyVaultSection(model: model, draft: $draft, password: password)
            }
            sessionRecoveryGroup
        }
    }

    private var authenticationGroup: some View {
        let optionalInConfig = draft.usesSSHConfig && draft.jumpChannelID == nil && draft.peerNodeID == nil
        let authTitle: String = {
            #if SSHMON_MAS
            return "身份认证（内建引擎）"
            #else
            return draft.sshEngineMode == .native ? "身份认证（原生引擎）" : "身份认证 (OpenSSH)"
            #endif
        }()
        return SettingsInspectorGroup(authTitle) {
            SettingsSegmentedBar(
                options: [
                    (label: "账号密码", value: AuthenticationMethod.password),
                    (label: "SSH 私钥", value: AuthenticationMethod.privateKey),
                    (label: "Agent", value: AuthenticationMethod.agent)
                ],
                selection: $draft.authentication
            )

            SettingsCardDivider()

            SettingsInspectorRow("登录账号") {
                SettingsTextInput(
                    title: optionalInConfig ? "留空则沿用配置" : "例如 ubuntu / root",
                    text: $draft.username,
                    monospaced: true,
                    invalid: invalidInput == .username
                )
                .frame(width: 192)
            }

            if draft.authentication == .password {
                SettingsCardDivider()

                SettingsInspectorRow("登录密码") {
                    SettingsPasswordInput(text: $password, invalid: invalidInput == .password)
                        .frame(width: 192)
                        .disabled(model.isDemo)
                }

                SettingsCardDivider()

                SettingsInspectorRow(
                    "记住密码到钥匙串",
                    subtitle: password.isEmpty
                        ? (model.hasPendingPassword ? "内存已暂存密码" : "留空时优先读取钥匙串")
                        : "认证通过后存入钥匙串"
                ) {
                    Toggle("认证成功后记住密码", isOn: $rememberPassword)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(password.isEmpty || model.isDemo)
                }
            } else if draft.authentication == .privateKey {
                SettingsCardDivider()

                if draft.usesKeychainPrivateKey {
                    SettingsInspectorRow("私钥来源") {
                        HStack(spacing: 8) {
                            HStack(spacing: 5) {
                                Image(systemName: "key.fill")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(MonitorColor.mint)
                                SettingsTagPill(text: "钥匙串内建私钥", tint: MonitorColor.mint)
                            }
                            Button("更换本地文件…") { choosePrivateKey() }
                                .controlSize(.small)
                                .fixedSize()
                        }
                    }

                    SettingsNote(text: "私钥已安全存储在 macOS 钥匙串中，沙盒内免磁盘授权即可持久连接。", icon: "lock.shield")
                } else {
                    SettingsInspectorRow("私钥路径") {
                        HStack(spacing: 6) {
                            SettingsTextInput(
                                title: "~/.ssh/id_ed25519",
                                text: $draft.privateKeyPath,
                                monospaced: true,
                                invalid: invalidInput == .privateKey
                            )
                            .frame(width: 130)

                            Button("选择…") { choosePrivateKey() }
                                .controlSize(.small)
                                .fixedSize()
                        }
                    }

                    if draft.privateKeyBookmarkBase64 != nil {
                        SettingsNote(text: "已为该私钥文件保存安全作用域书签；加密口令首次连接时可存入钥匙串。", icon: "checkmark.shield")
                    } else {
                        SettingsNote(text: "点击「选择…」授权本地私钥文件，或直接在下方生成钥匙串 Ed25519 密钥。", icon: "lock.shield")
                    }
                }
            } else {
                SettingsNote(text: "自动使用当前会话 ssh-agent 密钥或可用身份凭据。", icon: "lock.shield")
            }
        }
    }

    private var sessionRecoveryGroup: some View {
        SettingsInspectorGroup("会话恢复与握手策略") {
            SettingsInspectorRow(
                "启动 App 时自动静默恢复",
                subtitle: editingExisting ? "需人工交互时自动暂停" : "保存服务器后可启用"
            ) {
                Toggle("启动时恢复监控", isOn: Binding(
                    get: { model.selectedID.map { model.restoreHostIDs.contains($0) } ?? false },
                    set: { enabled in if let id = model.selectedID { model.setRestoreAtLaunch(hostID: id, enabled: enabled) } }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!editingExisting || model.isDemo)
            }

            SettingsCardDivider()

            SettingsInspectorRow("建连与首帧超时") {
                HStack(spacing: 6) {
                    SettingsPortInput(value: $draft.connectionTimeoutSeconds, invalid: invalidInput == .timeout, title: "超时秒数")
                        .frame(width: 58)
                    Text("秒")
                        .font(.system(size: 11.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .fixedSize()
                }
            }

            SettingsCardDivider()

            if draft.peerNodeID == nil {
                VStack(alignment: .leading, spacing: 8) {
                    Text("建立 SSH 连接 TUN 策略")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(MonitorColor.text)
                    Text("仅作用于本机建立外层 SSH 通道（跳板机模式下仅影响第一跳），绝不干预连上后远端终端内部的网络与 TUN 配置")
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.secondary)
                    SettingsSegmentedBar(
                        options: [
                            (label: "跟随全局", value: SSHTUNBypassPolicy.inherit),
                            (label: "绕过 TUN", value: SSHTUNBypassPolicy.bypass),
                            (label: "允许走 TUN", value: SSHTUNBypassPolicy.allowTUN)
                        ],
                        selection: $draft.tunBypassPolicy
                    )
                }
            } else {
                SettingsNote(
                    text: "组网节点外层链路遵循「组网与设备中心」中的 TUN 绕过开关；连上后对端终端网络按对端本机配置运行，不干预。",
                    icon: "network"
                )
            }
        }
    }

    private func choosePrivateKey() {
        let picker = NSOpenPanel()
        picker.title = "选择 SSH 私钥"
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.showsHiddenFiles = true
        picker.directoryURL = model.defaultSSHDirectoryURL()
        picker.presentNonBlocking { response in
            guard response == .OK, let url = picker.url else { return }
            draft.privateKeyPath = url.path
            draft.privateKeyBookmarkBase64 = try? CredentialsStore.makeSecurityScopedBookmarkBase64(for: url)
        }
    }
}
