import SwiftUI
import SSHMonCore

/// Dedicated post-password two-factor authentication modal sheet matching `SettingsModalSheet`
/// and `SettingsPalette`, supporting both 6-digit TOTP codes and 8-character recovery codes.
struct MeshTwoFactorModalSheet: View {
    @Bindable var mesh: MeshDaemonController
    let username: String
    let onSubmitCode: (String) -> Void
    let onCancel: () -> Void

    @State private var otpCode = ""
    @State private var recoveryCode = ""
    @State private var useRecoveryMode = false
    @FocusState private var recoveryFocused: Bool

    nonisolated static func sanitizeRecoveryCode(_ raw: String) -> String {
        let trimmed = raw
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: " ", with: "")
            .uppercased()
        return String(trimmed.prefix(16))
    }

    private var displayUsername: String {
        let cleaned = cleanLabel(username.trimmingCharacters(in: .whitespacesAndNewlines))
        return cleaned.isEmpty ? "当前账号" : "@\(cleaned)"
    }

    private var activeCode: String {
        useRecoveryMode
            ? Self.sanitizeRecoveryCode(recoveryCode)
            : MeshOTPPinInput.sanitizeDigits(otpCode)
    }

    private var canSubmit: Bool {
        guard !mesh.isBusy else { return false }
        if useRecoveryMode {
            let alphanumericCount = activeCode.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
            return alphanumericCount >= 8
        }
        return activeCode.count == MeshOTPPinInput.length
    }

    var body: some View {
        SettingsModalSheet(
            title: "两步验证安全核验",
            width: 436,
            onClose: onCancel
        ) {
            identityHeaderCard

            NetdNoticeCallout(mesh: mesh)

            if !mesh.totpModalError.isEmpty {
                SettingsCallout(
                    text: mesh.totpModalError,
                    icon: "exclamationmark.triangle.fill",
                    tint: MonitorColor.copper
                )
            }

            if useRecoveryMode {
                recoveryCodeSection
            } else {
                totpPinSection
            }

            HStack {
                Spacer()
                Button {
                    toggleMode()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: useRecoveryMode ? "iphone.gen3" : "key.horizontal")
                            .font(.system(size: 11, weight: .medium))
                        Text(useRecoveryMode ? "改用 6 位验证器动态码" : "使用 8 位应急恢复码")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(MonitorColor.mint)
                }
                .buttonStyle(.plain)
                .disabled(mesh.isBusy)
                Spacer()
            }
            .padding(.top, 2)
        } footer: {
            HStack(spacing: 10) {
                Button("返回", action: onCancel)
                    .buttonStyle(SettingsNeutralButtonStyle())
                    .disabled(mesh.isBusy)

                Spacer()

                Button(mesh.isBusy ? "正在核验…" : "完成验证并接入") {
                    submitCurrentCode()
                }
                .buttonStyle(SettingsPrimaryButtonStyle())
                .disabled(!canSubmit)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(SettingsPalette.toolbar)
            .overlay(alignment: .top) {
                Rectangle().fill(SettingsPalette.divider).frame(height: 1)
            }
        }
        .onChange(of: mesh.totpModalError) { oldError, newError in
            if oldError.isEmpty && !newError.isEmpty && !useRecoveryMode {
                otpCode = ""
            }
        }
    }

    private var identityHeaderCard: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(MonitorColor.mint.opacity(0.14))
                .frame(width: 38, height: 38)
                .overlay {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(MonitorColor.mint)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(MonitorColor.mint.opacity(0.30), lineWidth: 0.75)
                }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("密码验证已通过")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)

                    Text(displayUsername)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(MonitorColor.mint)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 1.5)
                        .background(MonitorColor.mint.opacity(0.12), in: Capsule())
                        .lineLimit(1)
                }

                Text("该账号已开启双因子保护，请完成二次身份校验以激活组网隧道。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 9.5, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
        }
    }

    private var totpPinSection: some View {
        VStack(alignment: .center, spacing: 10) {
            Text("打开系统「密码」App 或身份验证器，输入当前 6 位动态验证码")
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)

            MeshOTPPinInput(
                code: Binding(
                    get: { otpCode },
                    set: { next in
                        if !mesh.totpModalError.isEmpty && next != otpCode && !next.isEmpty {
                            mesh.totpModalError = ""
                        }
                        otpCode = next
                    }
                ),
                invalid: !mesh.totpModalError.isEmpty,
                isDisabled: mesh.isBusy,
                autofocus: true,
                onComplete: { fullCode in
                    guard !mesh.isBusy else { return }
                    onSubmitCode(fullCode)
                },
                onSubmit: {
                    submitCurrentCode()
                }
            )
            .padding(.vertical, 4)

            Text("支持直接 ⌘V 粘贴 6 位验证码，输入完成后将自动提交核验")
                .font(.system(size: 10.5))
                .foregroundStyle(SettingsPalette.tertiaryText)
        }
        .padding(.vertical, 4)
    }

    private var recoveryCodeSection: some View {
        SettingsInspectorGroup("一次性应急恢复码") {
            VStack(alignment: .leading, spacing: 8) {
                SettingsField(title: "8 位应急恢复码", hint: "格式如 XXXX-XXXX") {
                    TextField(
                        "XXXX-XXXX",
                        text: Binding(
                            get: { recoveryCode },
                            set: { next in
                                let clean = Self.sanitizeRecoveryCode(next)
                                if !mesh.totpModalError.isEmpty && clean != recoveryCode {
                                    mesh.totpModalError = ""
                                }
                                recoveryCode = clean
                            }
                        ),
                        prompt: Text("例如 A1B2-C3D4").foregroundStyle(MonitorColor.secondary.opacity(0.75))
                    )
                    .textFieldStyle(.plain)
                    .labelsHidden()
                    .autocorrectionDisabled(true)
                    .font(.system(size: 13.5, weight: .medium, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .focused($recoveryFocused)
                    .modifier(SettingsInputBorder(focused: recoveryFocused, invalid: !mesh.totpModalError.isEmpty))
                    .onSubmit { submitCurrentCode() }
                }

                Text("每组恢复码成功验证后自动核销作废，建议登录后前往安全中心重新生成备份。")
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)
        }
        .onAppear {
            recoveryFocused = true
        }
    }

    private func toggleMode() {
        useRecoveryMode.toggle()
        otpCode = ""
        recoveryCode = ""
        mesh.totpModalError = ""
        if useRecoveryMode {
            recoveryFocused = true
        }
    }

    private func submitCurrentCode() {
        guard canSubmit else { return }
        onSubmitCode(activeCode)
    }
}
