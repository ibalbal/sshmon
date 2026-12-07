import SwiftUI
import SSHMonShared

enum AccountAuthField: Hashable {
    case url
    case user
    case pass
}

/// Crafted Apple-native Server Ops login / register card stack consistent with `MobilePalette` & `MobileType`.
struct AccountAuthFormCard: View {
    let defaultServerURL: String
    @Binding var serverURLInput: String
    @Binding var usernameInput: String
    @Binding var passwordInput: String
    @Binding var isRegisterMode: Bool
    @Binding var isPasswordVisible: Bool

    let isReloginBannerVisible: Bool
    let isAuthenticating: Bool
    let errorMessage: String
    let urlValidation: ServerAddressValidationResult
    let canSubmitAuth: Bool
    var focusedField: FocusState<AccountAuthField?>.Binding

    let onModeChanged: () -> Void
    let onExitRelogin: () -> Void
    let onSubmit: () -> Void

    private var effectiveIsRegister: Bool {
        isRegisterMode && !isReloginBannerVisible
    }

    private var isServerCustomized: Bool {
        serverURLInput.trimmingCharacters(in: .whitespacesAndNewlines) != defaultServerURL
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerCard
            credentialsCard
            serverCardSection
            if !errorMessage.isEmpty {
                inlineErrorBanner
            }
            submitButton
        }
    }

    // MARK: - 1. Hero Header & Mode Switcher

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 13) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [MobilePalette.avatarGradientTop, MobilePalette.avatarGradientBottom],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 48, height: 48)
                    Image(systemName: isReloginBannerVisible ? "lock.rotation" : "lock.shield.fill")
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundStyle(isReloginBannerVisible ? MobilePalette.amber : Color.white)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(
                        isReloginBannerVisible
                            ? "改用 HTTPS 重新登录"
                            : (effectiveIsRegister ? "创建组网账号" : "登录组网账号")
                    )
                    .font(MobileType.headline)
                    .foregroundStyle(isReloginBannerVisible ? MobilePalette.amber : MobilePalette.text)

                    Text(
                        isReloginBannerVisible
                            ? "升级加密传输以恢复小组件与云端快照同步"
                            : "同步多机实时快照、桌面小组件与 APNs 告警"
                    )
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 4)

                if isReloginBannerVisible {
                    Button("返回", action: onExitRelogin)
                        .font(MobileType.footnoteStrong)
                        .foregroundStyle(MobilePalette.accentText)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(MobilePalette.elevated, in: Capsule())
                        .buttonStyle(.plain)
                }
            }

            if !isReloginBannerVisible {
                Picker("模式", selection: $isRegisterMode) {
                    Text("账号登录").tag(false)
                    Text("注册新账号").tag(true)
                }
                .pickerStyle(.segmented)
                .onChange(of: isRegisterMode) { _, _ in
                    onModeChanged()
                }
            }
        }
        .padding(16)
        .serverCard()
    }

    // MARK: - 2. Username & Password Inputs

    private var credentialsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            MobileBentoHeader(
                icon: "person.badge.key.fill",
                title: "账号凭据",
                trailing: effectiveIsRegister ? "ARGON2ID" : "TLS / 2FA"
            )

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "person.fill")
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.secondary)
                        .frame(width: 20, alignment: .center)
                        .accessibilityHidden(true)

                    TextField("用户名", text: $usernameInput)
                        .font(MobileType.body)
                        .foregroundStyle(MobilePalette.text)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused(focusedField, equals: .user)
                        .submitLabel(.next)
                        .onSubmit { focusedField.wrappedValue = .pass }
                        .frame(maxWidth: .infinity)

                    if !usernameInput.isEmpty && focusedField.wrappedValue == .user {
                        Button {
                            usernameInput = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(MobileType.subheadline)
                                .foregroundStyle(MobilePalette.muted)
                                .frame(minWidth: 28, minHeight: 28)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空用户名")
                    }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 46)

                Divider()
                    .overlay(MobilePalette.line)
                    .padding(.leading, 42)

                HStack(spacing: 10) {
                    Image(systemName: "key.fill")
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.secondary)
                        .frame(width: 20, alignment: .center)
                        .accessibilityHidden(true)

                    Group {
                        if isPasswordVisible {
                            TextField("密码", text: $passwordInput)
                        } else {
                            SecureField("密码", text: $passwordInput)
                        }
                    }
                    .font(MobileType.body)
                    .foregroundStyle(MobilePalette.text)
                    .textContentType(effectiveIsRegister ? .newPassword : .password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused(focusedField, equals: .pass)
                    .submitLabel(.go)
                    .onSubmit {
                        if canSubmitAuth { onSubmit() }
                    }
                    .onChange(of: passwordInput) { _, newValue in
                        let clean = MobileBridgeClient.sanitizePassword(newValue)
                        if clean != newValue {
                            passwordInput = clean
                        }
                    }
                    .frame(maxWidth: .infinity)

                    Button {
                        let wasFocused = (focusedField.wrappedValue == .pass)
                        isPasswordVisible.toggle()
                        if wasFocused {
                            focusedField.wrappedValue = .pass
                        }
                    } label: {
                        Image(systemName: isPasswordVisible ? "eye.slash" : "eye")
                            .font(MobileType.subheadlineStrong)
                            .foregroundStyle(MobilePalette.secondary)
                            .frame(minWidth: 36, minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isPasswordVisible ? "隐藏密码" : "显示密码")
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 46)
            }
            .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(MobilePalette.line, lineWidth: 1)
            )

            if effectiveIsRegister {
                let count = passwordInput.count
                let satisfied = count >= 8
                HStack(spacing: 6) {
                    Image(systemName: satisfied ? "checkmark.circle.fill" : "info.circle")
                        .font(MobileType.captionStrong)
                    Text(count == 0 ? "注册密码至少需要 8 位字符" : (satisfied ? "密码长度符合要求（\(count) 位）" : "密码至少需要 8 位字符（当前 \(count) 位）"))
                        .font(MobileType.caption)
                }
                .foregroundStyle(satisfied ? MobilePalette.pulse : (count == 0 ? MobilePalette.secondary : MobilePalette.amber))
            }
        }
        .padding(16)
        .serverCard()
    }

    // MARK: - 3. Coordination Server Endpoint

    private var serverCardSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                MobileBentoHeader(icon: "server.rack", title: "协调服务器")
                Spacer(minLength: 8)
                if isServerCustomized {
                    Button {
                        serverURLInput = defaultServerURL
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.counterclockwise")
                                .font(MobileType.micro)
                            Text("恢复默认")
                                .font(MobileType.captionStrong)
                        }
                        .foregroundStyle(MobilePalette.accentText)
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 10) {
                Image(systemName: serverLeadingIcon)
                    .font(MobileType.subheadlineStrong)
                    .foregroundStyle(serverLeadingColor)
                    .frame(width: 20, alignment: .center)
                    .accessibilityHidden(true)

                TextField(defaultServerURL, text: $serverURLInput)
                    .font(MobileType.monoSubheadline)
                    .foregroundStyle(MobilePalette.text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .focused(focusedField, equals: .url)
                    .submitLabel(.next)
                    .onSubmit { focusedField.wrappedValue = .user }
                    .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 46)
            .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(MobilePalette.line, lineWidth: 1)
            )

            serverStatusHint
        }
        .padding(16)
        .serverCard()
    }

    private var serverLeadingIcon: String {
        switch urlValidation {
        case .empty:
            return "globe"
        case .valid(let normalized, _):
            return HostSnapshotEndpoint.isEncrypted(normalized) ? "lock.fill" : "network"
        case .invalid:
            return "exclamationmark.triangle.fill"
        }
    }

    private var serverLeadingColor: Color {
        switch urlValidation {
        case .empty:
            return MobilePalette.muted
        case .valid(let normalized, _):
            return HostSnapshotEndpoint.isEncrypted(normalized) ? MobilePalette.pulse : MobilePalette.cyan
        case .invalid:
            return MobilePalette.amber
        }
    }

    @ViewBuilder
    private var serverStatusHint: some View {
        switch urlValidation {
        case .empty:
            Label("输入域名将自动补全 https://；局域网与 Tailscale 支持 http://。", systemImage: "info.circle")
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.muted)
        case .valid(let normalized, let autoPrepended):
            if HostSnapshotEndpoint.isEncrypted(normalized) {
                Label(
                    autoPrepended ? "TLS 加密传输 · 将自动使用 \(normalized)" : "HTTPS 加密连接 · 符合 iOS ATS 安全要求",
                    systemImage: "checkmark.shield.fill"
                )
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.pulse)
            } else {
                Label("内网 / Tailscale HTTP 通道 · \(normalized)", systemImage: "network")
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.cyan)
            }
        case .invalid(let reason):
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.amber)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 4. Error Banner & Primary Submit CTA

    private var inlineErrorBanner: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "exclamationmark.octagon.fill")
                .font(MobileType.subheadlineStrong)
                .foregroundStyle(MobilePalette.coral)
                .padding(.top, 1)
            Text(errorMessage)
                .font(MobileType.footnoteMedium)
                .foregroundStyle(MobilePalette.coral)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(13)
        .background(MobilePalette.coral.opacity(0.10), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(MobilePalette.coral.opacity(0.28), lineWidth: 0.9)
        )
    }

    private var submitButton: some View {
        Button(action: onSubmit) {
            HStack(spacing: 8) {
                if isAuthenticating {
                    ProgressView()
                        .tint(MobilePalette.ctaForeground)
                } else {
                    Image(systemName: effectiveIsRegister ? "person.badge.plus" : "arrow.right.circle.fill")
                        .font(MobileType.headline)
                }
                Text(
                    isAuthenticating
                        ? "正在验证凭据…"
                        : (effectiveIsRegister ? "注册并接入" : "登录并同步")
                )
                .font(MobileType.headline)
            }
            .foregroundStyle(MobilePalette.ctaForeground)
            .frame(maxWidth: .infinity, minHeight: MobileMetrics.ctaButtonHeight)
            .background(
                canSubmitAuth ? MobilePalette.ctaFill : MobilePalette.ctaFill.opacity(0.45),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(!canSubmitAuth)
    }
}
