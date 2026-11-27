import SwiftUI

struct TwoFactorPromptModal: View {
    let prompt: MobileSSHPromptItem
    let onSubmit: (String) -> Void
    let onCancel: () -> Void

    @State private var code: String = ""
    @State private var revealSecret: Bool = false
    @FocusState private var isFieldFocused: Bool

    private var resolvedTitle: String {
        let trimmed = prompt.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        switch prompt.kind {
        case "oneTimeCode": return "二次验证 (2FA / OTP)"
        case "passphrase": return "输入私钥口令"
        case "password": return "输入 SSH 密码"
        default: return "SSH 交互式验证"
        }
    }

    private var iconName: String {
        switch prompt.kind {
        case "oneTimeCode": return "lock.shield.fill"
        case "passphrase": return "key.horizontal.fill"
        default: return "person.badge.key.fill"
        }
    }

    private var targetLine: String {
        let hostPart = prompt.targetDisplay
        if prompt.username.isEmpty { return hostPart }
        return "\(prompt.username)@\(hostPart)"
    }

    private var fieldPlaceholder: String {
        switch prompt.kind {
        case "oneTimeCode": return "输入动态验证码 (TOTP / OTP)"
        case "passphrase": return "输入私钥保护口令"
        case "password": return "输入 SSH 登录密码"
        default: return "请输入验证内容"
        }
    }

    private var shouldShowPlainInput: Bool {
        prompt.echo || revealSecret
    }

    var body: some View {
        NavigationStack {
            ZStack {
                MobileAmbientCanvas(ambientTint: MobilePalette.accent)

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(spacing: 12) {
                            Image(systemName: iconName)
                                .font(MobileType.tileMetric)
                                .foregroundStyle(MobilePalette.accent)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(resolvedTitle)
                                    .font(MobileType.headline)
                                    .foregroundStyle(MobilePalette.text)
                                if !targetLine.isEmpty {
                                    Text(targetLine)
                                        .font(MobileType.monoCaption)
                                        .foregroundStyle(MobilePalette.secondary)
                                }
                            }
                        }

                        if !prompt.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text(prompt.instruction)
                                .font(MobileType.footnote)
                                .foregroundStyle(MobilePalette.secondary)
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        MobileGlassCard(cornerRadius: 14, padding: 14) {
                            VStack(alignment: .leading, spacing: 10) {
                                if !prompt.promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Text(prompt.promptText)
                                        .font(MobileType.footnoteMedium)
                                        .foregroundStyle(MobilePalette.text)
                                }

                                HStack(spacing: 8) {
                                    Group {
                                        if shouldShowPlainInput {
                                            TextField(fieldPlaceholder, text: $code)
                                        } else {
                                            SecureField(fieldPlaceholder, text: $code)
                                        }
                                    }
                                    .font(prompt.isOneTimeCode ? MobileType.monoHeadline : MobileType.body)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .textContentType(prompt.isOneTimeCode ? .oneTimeCode : .password)
                                    .submitLabel(.done)
                                    .focused($isFieldFocused)
                                    .onSubmit { submitIfValid() }

                                    if !prompt.echo {
                                        Button {
                                            revealSecret.toggle()
                                        } label: {
                                            Image(systemName: revealSecret ? "eye.slash" : "eye")
                                                .font(MobileType.footnoteStrong)
                                                .foregroundStyle(MobilePalette.secondary)
                                                .frame(minWidth: 32, minHeight: 32)
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(revealSecret ? "隐藏输入内容" : "显示输入内容")
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(MobilePalette.line, lineWidth: 1)
                                )
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        HStack(spacing: 12) {
                            Button(role: .cancel) {
                                onCancel()
                            } label: {
                                Text("取消")
                                    .font(MobileType.subheadlineStrong)
                                    .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize)
                                    .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .foregroundStyle(MobilePalette.text)
                            }
                            .buttonStyle(.plain)

                            Button {
                                submitIfValid()
                            } label: {
                                Text("提交验证")
                                    .font(MobileType.subheadlineStrong)
                                    .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize)
                                    .background(
                                        code.isEmpty ? MobilePalette.ctaFill.opacity(0.45) : MobilePalette.ctaFill,
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    )
                                    .foregroundStyle(MobilePalette.ctaForeground)
                            }
                            .buttonStyle(.plain)
                            .disabled(code.isEmpty)
                        }
                    }
                    .padding(18)
                }
            }
            .navigationTitle(prompt.isOneTimeCode ? "二次验证" : "安全认证")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled()
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    isFieldFocused = true
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func submitIfValid() {
        let trimmed = prompt.isOneTimeCode ? code.trimmingCharacters(in: .whitespacesAndNewlines) : code
        guard !trimmed.isEmpty else { return }
        onSubmit(trimmed)
    }
}
