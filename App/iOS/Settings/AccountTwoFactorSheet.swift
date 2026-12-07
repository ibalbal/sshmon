import SwiftUI
import UIKit
import SSHMonShared

/// Native iOS Two-Factor Authentication (TOTP / Recovery Code) sheet presented on Step-2 login challenge.
struct AccountTwoFactorSheet: View {
    private enum FocusedInput: Hashable {
        case otp
        case recovery
    }

    @Environment(AuthStore.self) private var authStore

    let username: String
    let serverAddress: String
    let onVerify: (String) async -> Void
    let onCancel: () -> Void

    @State private var otpDigits: String = ""
    @State private var recoveryInput: String = ""
    @State private var useRecoveryCode: Bool = false
    @State private var isDispatchingSubmit: Bool = false
    @FocusState private var focusedInput: FocusedInput?

    private var cleanUsername: String {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "user" : trimmed
    }

    private var serverHostLabel: String {
        let host = HostSnapshotEndpoint.displayHost(from: serverAddress)
        return host.isEmpty ? serverAddress : host
    }

    private var normalizedRecoveryAlnum: String {
        String(
            recoveryInput
                .uppercased()
                .unicodeScalars
                .filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII }
        )
    }

    private var isBusy: Bool {
        authStore.isAuthenticating || isDispatchingSubmit
    }

    private var canSubmitCurrentCode: Bool {
        guard !isBusy else { return false }
        if useRecoveryCode {
            return normalizedRecoveryAlnum.count == 8
        }
        return otpDigits.count == 6
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 18) {
                    shieldHeader

                    if useRecoveryCode {
                        recoveryCodeCard
                    } else {
                        otpCellsCard
                    }

                    if !authStore.totpErrorMessage.isEmpty {
                        inlineErrorView
                    }

                    primaryVerifyButton

                    modeToggleButton
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(MobilePalette.groupedBackground.ignoresSafeArea())
            .navigationTitle("两步验证")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        onCancel()
                    }
                    .disabled(isBusy)
                }
            }
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                    focusedInput = useRecoveryCode ? .recovery : .otp
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(isBusy)
    }

    // MARK: - Header

    private var shieldHeader: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(MobilePalette.accentSoft)
                    .frame(width: 58, height: 58)
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 27, weight: .semibold))
                    .foregroundStyle(MobilePalette.accent)
            }
            .accessibilityHidden(true)

            VStack(spacing: 5) {
                Text(useRecoveryCode ? "输入应急恢复码" : "输入两步验证码")
                    .font(MobileType.title3)
                    .foregroundStyle(MobilePalette.text)

                HStack(spacing: 6) {
                    Text("@\(cleanUsername)")
                        .font(MobileType.monoCaptionStrong)
                        .foregroundStyle(MobilePalette.accentText)
                    if !serverHostLabel.isEmpty {
                        Text("·")
                            .foregroundStyle(MobilePalette.muted)
                        Text(serverHostLabel)
                            .font(MobileType.monoCaption)
                            .foregroundStyle(MobilePalette.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(MobilePalette.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(MobilePalette.line, lineWidth: 1))

                Text(
                    useRecoveryCode
                        ? "密码已验证通过，请输入 8 位一次性恢复码完成登录"
                        : "密码已验证通过，请输入身份验证器生成的 6 位动态码"
                )
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 6-Digit Monospaced OTP Cells

    private var otpCellsCard: some View {
        VStack(spacing: 12) {
            ZStack {
                TextField("", text: $otpDigits)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedInput, equals: .otp)
                    .foregroundStyle(.clear)
                    .tint(.clear)
                    .opacity(0.02)
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .accessibilityLabel("6 位动态验证码")
                    .onChange(of: otpDigits) { _, newValue in
                        handleOTPInputChange(newValue)
                    }

                HStack(spacing: 8) {
                    ForEach(0..<6, id: \.self) { index in
                        otpDigitCell(at: index)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    focusedInput = .otp
                }
            }

            HStack {
                Label("支持短信 / 密码器自动填充与粘贴", systemImage: "sparkles")
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.muted)
                Spacer(minLength: 8)
                Button {
                    pasteFromClipboard()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.on.clipboard")
                            .font(MobileType.micro)
                        Text("粘贴")
                            .font(MobileType.captionStrong)
                    }
                    .foregroundStyle(MobilePalette.accentText)
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
            }
        }
        .padding(16)
        .serverCard()
    }

    private func otpDigitCell(at index: Int) -> some View {
        let chars = Array(otpDigits)
        let charString = index < chars.count ? String(chars[index]) : ""
        let isActiveSlot = focusedInput == .otp && index == min(chars.count, 5)
        let hasError = !authStore.totpErrorMessage.isEmpty && chars.isEmpty

        let borderColor: Color = {
            if isActiveSlot { return MobilePalette.accent }
            if hasError { return MobilePalette.coral.opacity(0.65) }
            if !charString.isEmpty { return MobilePalette.strongLine }
            return MobilePalette.line
        }()

        return ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(MobilePalette.elevated)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: isActiveSlot ? 1.8 : 1.0)
                )

            if !charString.isEmpty {
                Text(charString)
                    .font(.system(.title2, design: .monospaced, weight: .bold))
                    .foregroundStyle(MobilePalette.text)
            } else if isActiveSlot && chars.count < 6 {
                RoundedRectangle(cornerRadius: 1)
                    .fill(MobilePalette.accent)
                    .frame(width: 2, height: 22)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 54)
        .accessibilityHidden(true)
    }

    // MARK: - 8-Character Emergency Recovery Code

    private var recoveryCodeCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            MobileBentoHeader(icon: "key.horizontal.fill", title: "8 位应急恢复码", trailing: "XXXX-XXXX")

            HStack(spacing: 10) {
                TextField("XXXX-XXXX", text: $recoveryInput)
                    .font(.system(.title3, design: .monospaced, weight: .bold))
                    .foregroundStyle(MobilePalette.text)
                    .keyboardType(.asciiCapable)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .focused($focusedInput, equals: .recovery)
                    .submitLabel(.go)
                    .onSubmit {
                        if canSubmitCurrentCode {
                            submitRecoveryCode()
                        }
                    }
                    .onChange(of: recoveryInput) { _, newValue in
                        let formatted = Self.formatRecoveryCode(newValue)
                        if formatted != newValue {
                            recoveryInput = formatted
                        }
                        if !formatted.isEmpty && !authStore.totpErrorMessage.isEmpty {
                            authStore.totpErrorMessage = ""
                        }
                    }

                Button {
                    pasteFromClipboard()
                } label: {
                    Text("粘贴")
                        .font(MobileType.captionStrong)
                        .foregroundStyle(MobilePalette.accentText)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(MobilePalette.surface, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 52)
            .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        focusedInput == .recovery ? MobilePalette.accent : MobilePalette.line,
                        lineWidth: focusedInput == .recovery ? 1.6 : 1.0
                    )
            )

            Text("每个应急恢复码仅可使用一次，验证通过后将自动核销。")
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.muted)
        }
        .padding(16)
        .serverCard()
    }

    // MARK: - Inline Error, Primary Button & Mode Switch

    private var inlineErrorView: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.coral)
                .padding(.top, 1)
            Text(authStore.totpErrorMessage)
                .font(MobileType.footnoteMedium)
                .foregroundStyle(MobilePalette.coral)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(MobilePalette.coral.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(MobilePalette.coral.opacity(0.28), lineWidth: 0.9)
        )
    }

    private var primaryVerifyButton: some View {
        Button {
            if useRecoveryCode {
                submitRecoveryCode()
            } else {
                submitOTP(otpDigits)
            }
        } label: {
            HStack(spacing: 8) {
                if isBusy {
                    ProgressView()
                        .tint(MobilePalette.ctaForeground)
                } else {
                    Image(systemName: "lock.open.fill")
                        .font(MobileType.subheadlineStrong)
                }
                Text(isBusy ? "正在验证…" : "验证并登录")
                    .font(MobileType.headline)
            }
            .foregroundStyle(MobilePalette.ctaForeground)
            .frame(maxWidth: .infinity, minHeight: MobileMetrics.ctaButtonHeight)
            .background(
                canSubmitCurrentCode ? MobilePalette.ctaFill : MobilePalette.ctaFill.opacity(0.45),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(!canSubmitCurrentCode)
    }

    private var modeToggleButton: some View {
        Button {
            authStore.totpErrorMessage = ""
            useRecoveryCode.toggle()
            if useRecoveryCode {
                otpDigits = ""
                focusedInput = .recovery
            } else {
                recoveryInput = ""
                focusedInput = .otp
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: useRecoveryCode ? "number.square" : "key.horizontal")
                    .font(MobileType.footnoteStrong)
                Text(useRecoveryCode ? "返回 6 位动态验证码" : "使用 8 位应急恢复码")
                    .font(MobileType.footnoteStrong)
            }
            .foregroundStyle(MobilePalette.accentText)
            .frame(minHeight: 38)
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
    }

    // MARK: - Input Helpers & Auto-Submit

    private func handleOTPInputChange(_ raw: String) {
        let digitsOnly = String(raw.filter { $0.isNumber && $0.isASCII }.prefix(6))
        if digitsOnly != raw {
            otpDigits = digitsOnly
            return
        }
        if !digitsOnly.isEmpty && digitsOnly.count < 6 && !authStore.totpErrorMessage.isEmpty {
            authStore.totpErrorMessage = ""
        }
        if digitsOnly.count == 6 && !isBusy {
            submitOTP(digitsOnly)
        }
    }

    private func pasteFromClipboard() {
        guard let raw = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return }
        if useRecoveryCode {
            recoveryInput = Self.formatRecoveryCode(raw)
            return
        }
        let digits = String(raw.filter { $0.isNumber && $0.isASCII }.prefix(6))
        let hasASCIIAlpha = raw.unicodeScalars.contains { CharacterSet.letters.contains($0) && $0.isASCII }
        if digits.count == 6 && !hasASCIIAlpha {
            otpDigits = digits
        } else if hasASCIIAlpha {
            authStore.totpErrorMessage = ""
            useRecoveryCode = true
            recoveryInput = Self.formatRecoveryCode(raw)
            focusedInput = .recovery
        } else if !digits.isEmpty {
            otpDigits = digits
        }
    }

    private func submitOTP(_ code: String) {
        guard code.count == 6, !isBusy else { return }
        isDispatchingSubmit = true
        Task {
            await onVerify(code)
            isDispatchingSubmit = false
            if authStore.isTOTPChallengePresented && !authStore.totpErrorMessage.isEmpty {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                otpDigits = ""
                focusedInput = .otp
            }
        }
    }

    private func submitRecoveryCode() {
        let formatted = Self.formatRecoveryCode(recoveryInput)
        guard normalizedRecoveryAlnum.count == 8, !isBusy else { return }
        isDispatchingSubmit = true
        Task {
            await onVerify(formatted)
            isDispatchingSubmit = false
            if authStore.isTOTPChallengePresented && !authStore.totpErrorMessage.isEmpty {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                focusedInput = .recovery
            }
        }
    }

    static func formatRecoveryCode(_ raw: String) -> String {
        let clean = String(
            raw.uppercased()
                .unicodeScalars
                .filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII }
                .prefix(8)
        )
        guard clean.count > 4 else { return clean }
        let prefix = clean.prefix(4)
        let suffix = clean.dropFirst(4)
        return "\(prefix)-\(suffix)"
    }
}
