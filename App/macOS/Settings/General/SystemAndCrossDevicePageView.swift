import SwiftUI
import SSHMonCore

struct SystemAndCrossDevicePageView: View {
    var model: AppModel
    var meshController: MeshDaemonController
    var options: RuntimeOptions
    private var localNetworkService = LocalNetworkPermissionService.shared
    private var languageStore = AppLanguageStore.shared

    init(model: AppModel, meshController: MeshDaemonController, options: RuntimeOptions) {
        self.model = model
        self.meshController = meshController
        self.options = options
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsCalmHeader(title: "跨端协同与系统") {
                HStack(spacing: 8) {
                    Text("管理 iPhone 与 Apple Watch 多端实时云同步、登录自启与脱敏配置归档")
                        .font(.system(size: 12.5))
                        .foregroundStyle(MonitorColor.secondary)
                    SSHMonEditionBadge()
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    SettingsSection(
                        title: "界面语言",
                        subtitle: nil,
                        badge: nil
                    ) {
                        SettingsRow(
                            title: "应用显示语言",
                            subtitle: "切换后立即应用于管理控制台、菜单栏、监控坞与终端状态栏，无需重启应用。",
                            icon: "globe"
                        ) {
                            SettingsSegmentedBar(
                                options: [
                                    (label: "跟随系统", value: AppLanguage.system),
                                    (label: "简体中文", value: AppLanguage.zhHans),
                                    (label: "English", value: AppLanguage.en)
                                ],
                                selection: Binding(
                                    get: { languageStore.value },
                                    set: { languageStore.set($0) }
                                )
                            )
                            .frame(width: 248)
                        }
                    }

                    WatchBridgeSettingsView(model: model, meshController: meshController)

                    SettingsSection(
                        title: "连接链路与系统 TUN 绕过（macOS）",
                        subtitle: nil,
                        badge: nil
                    ) {
                        SettingsRow(
                            title: "SSH / SFTP / 监控直连绕过系统 TUN 代理",
                            subtitle: "默认开启；仅作用于本机建立外层 SSH 连接（自动跳过 Fake-IP），连上后远端终端内部网络完全按远端本机配置运行，不干预本机或远端网络。单台服务器可在主机设置中单独覆盖；组网链路请在「组网与设备中心」单独控制。",
                            icon: nil
                        ) {
                            Toggle(
                                "SSH 直连绕过系统 TUN",
                                isOn: Binding(
                                    get: { options.sshBypassTUNEnabled },
                                    set: { options.setSSHBypassTUNEnabled($0) }
                                )
                            )
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(options.isDemo)
                        }
                    }

                    SettingsSection(
                        title: "本地网络权限（macOS 15+）",
                        subtitle: nil,
                        badge: nil
                    ) {
                        SettingsRow(
                            title: "局域网 SSH 与组网直连权限",
                            subtitle: localNetworkService.statusSummary,
                            icon: nil
                        ) {
                            HStack(spacing: 8) {
                                Button("检测 / 申请权限") {
                                    localNetworkService.triggerAuthorizationIfNeeded(force: true)
                                }
                                .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                                .disabled(model.isDemo)
                                Button("本地网络设置…") {
                                    localNetworkService.openLocalNetworkSettings()
                                }
                                .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                            }
                        }
                        if localNetworkService.isDenied {
                            SettingsNote(
                                text: "如终端内命令提示「No route to host / 无本地网络权限」，请先在系统设置中开启 SSH Mon 的本地网络权限，然后重连终端或重启应用。",
                                icon: "exclamationmark.triangle",
                                tone: MonitorColor.copper
                            )
                        }
                    }

                    SettingsSection(
                        title: "系统登录启动",
                        subtitle: nil,
                        badge: nil
                    ) {
                        SettingsRow(
                            title: "登录 macOS 时自动启动 SSH Mon",
                            subtitle: options.loginMessage,
                            icon: nil
                        ) {
                            Toggle(
                                "登录时启动",
                                isOn: Binding(
                                    get: { options.launchAtLogin },
                                    set: { options.setLaunchAtLogin($0) }
                                )
                            )
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(options.isDemo || options.loginBusy)
                        }
                        SettingsCardDivider()
                        SettingsRow(
                            title: "登录项与通知授权同步",
                            subtitle: nil,
                            icon: nil
                        ) {
                            HStack(spacing: 8) {
                                Button("系统登录项设置…") { options.openLoginSettings() }
                                    .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                                    .disabled(options.isDemo)
                                Button("刷新状态") {
                                    options.refreshLoginStatus()
                                    Task { await options.refreshNotificationStatus() }
                                }
                                .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                                .disabled(options.isDemo)
                            }
                        }
                    }

                    SettingsSection(
                        title: "配置备份与迁移",
                        subtitle: nil,
                        badge: nil
                    ) {
                        SettingsRow(
                            title: "脱敏 JSON 配置归档",
                            subtitle: "包含服务器、跳板与面板布局，不含任何密码或私钥",
                            icon: nil
                        ) {
                            HStack(spacing: 8) {
                                Button("导入…") { model.importConfigurationInteractive() }
                                    .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                                    .disabled(model.isDemo || model.isUpdatingServers)
                                Button("导出…") { model.exportConfigurationInteractive() }
                                    .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                                    .disabled(model.isDemo)
                            }
                        }
                        if !model.backupMessage.isEmpty {
                            SettingsNote(text: model.backupMessage, icon: "checkmark.circle", tone: MonitorColor.mint)
                        }
                    }
                }
                .frame(maxWidth: SettingsMetrics.maxContentWidth, alignment: .leading)
                .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .background(SettingsPalette.canvas)
    }
}
