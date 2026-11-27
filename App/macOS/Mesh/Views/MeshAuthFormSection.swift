import Foundation
import SwiftUI
import SSHMonCore

/// Shared vertical login & registration form used across `MeshNetworkView` and `SidebarAccountModalSheet`.
struct MeshAuthFormSection: View {
    @Bindable var mesh: MeshDaemonController
    @Binding var isRegisterMode: Bool
    @Binding var username: String
    @Binding var password: String
    @Binding var deviceName: String
    var showsInlineSubmitRow: Bool = false
    let onSubmit: () -> Void

    @State private var showConnectionOptions: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        mesh: MeshDaemonController,
        isRegisterMode: Binding<Bool>,
        username: Binding<String>,
        password: Binding<String>,
        deviceName: Binding<String>,
        showsInlineSubmitRow: Bool = false,
        onSubmit: @escaping () -> Void
    ) {
        self.mesh = mesh
        self._isRegisterMode = isRegisterMode
        self._username = username
        self._password = password
        self._deviceName = deviceName
        self.showsInlineSubmitRow = showsInlineSubmitRow
        self.onSubmit = onSubmit
        let trimmed = mesh.serverURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        self._showConnectionOptions = State(
            initialValue: !trimmed.isEmpty
                && trimmed.caseInsensitiveCompare(MeshDaemonController.defaultServerURL) != .orderedSame
        )
    }

    private var serverSummaryLabel: String {
        let trimmed = mesh.serverURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "api.sshmon.com" }
        if let url = URL(string: trimmed), let host = url.host, !host.isEmpty {
            if let port = url.port {
                return "\(host):\(port)"
            }
            return host
        }
        return trimmed
    }

    var body: some View {
        SettingsInspectorGroup(isRegisterMode ? "注册组网与云同步账号" : "登录组网与云同步账号") {
            VStack(alignment: .leading, spacing: 11) {
                SettingsSegmentedBar(
                    options: [
                        (label: "账号登录", value: false),
                        (label: "注册新账号", value: true)
                    ],
                    selection: $isRegisterMode
                )
                .frame(maxWidth: .infinity)

                SettingsField(
                    title: "用户名",
                    hint: isRegisterMode ? "字母、数字或下划线" : nil
                ) {
                    SettingsTextInput(
                        title: "输入组网账号名，如 admin",
                        text: $username,
                        monospaced: true
                    )
                    .onSubmit(onSubmit)
                }

                SettingsField(
                    title: isRegisterMode ? "设置登录密码" : "登录密码",
                    hint: isRegisterMode ? "至少 8 位字符" : nil
                ) {
                    SettingsPasswordInput(
                        text: $password,
                        placeholder: isRegisterMode ? "输入至少 8 位登录密码" : "输入登录密码",
                        onSubmit: onSubmit
                    )
                }

                SettingsCardDivider()

                connectionOptionsDisclosure

                if showsInlineSubmitRow {
                    SettingsCardDivider()

                    HStack(spacing: 10) {
                        Text(
                            isRegisterMode
                                ? "密码至少 8 位 · 本机自动生成 Ed25519 密钥对，私钥永不上传。"
                                : "QUIC TLS 1.3 双向公钥绑定 · 私钥永不离开本机。"
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .lineLimit(1)

                        Spacer(minLength: 8)

                        Button(mesh.isBusy ? "正在验证…" : (isRegisterMode ? "注册并接入" : "登录并接入")) {
                            onSubmit()
                        }
                        .buttonStyle(SettingsPrimaryButtonStyle())
                        .disabled(mesh.isBusy)
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.vertical, 3)
        }
        .onChange(of: isRegisterMode) { _, _ in
            mesh.clearBanner()
            if mesh.isTOTPModalPresented {
                mesh.cancelTOTPChallenge()
            }
        }
    }

    private var connectionOptionsDisclosure: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button {
                if reduceMotion {
                    showConnectionOptions.toggle()
                } else {
                    withAnimation(.easeOut(duration: 0.14)) {
                        showConnectionOptions.toggle()
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showConnectionOptions ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .frame(width: 11)

                    Text("连接与设备选项")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(MonitorColor.secondary)

                    Spacer(minLength: 8)

                    Text(serverSummaryLabel)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("连接与设备选项")

            if showConnectionOptions {
                VStack(alignment: .leading, spacing: 9) {
                    SettingsField(title: "协调服务器地址") {
                        HStack(spacing: 6) {
                            SettingsTextInput(
                                title: "https://api.sshmon.com",
                                text: $mesh.serverURLInput,
                                monospaced: true
                            )
                            .onSubmit(onSubmit)

                            Button("默认") {
                                mesh.serverURLInput = MeshDaemonController.defaultServerURL
                            }
                            .buttonStyle(SettingsNeutralButtonStyle(compact: true))

                            Button("本地") {
                                mesh.serverURLInput = MeshDaemonController.localDevServerURL
                            }
                            .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                        }
                    }

                    SettingsField(title: "本机设备名称", hint: "显示在组网节点列表中") {
                        SettingsTextInput(title: "MacBook Pro", text: $deviceName)
                            .onSubmit(onSubmit)
                    }
                }
                .padding(.top, 2)
            }
        }
    }
}
