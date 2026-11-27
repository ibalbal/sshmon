import SwiftUI
import SSHMonCore

struct AuthenticationView: View {
    private static let rememberDefaultsKey = "auth.rememberInKeychain.v1"
    let request: SSHAuthenticationRequest
    let complete: (SSHAuthenticationResponse) -> Void
    @State private var secret = ""
    @State private var revealSecret: Bool
    @State private var remember: Bool
    @FocusState private var plainFieldFocused: Bool

    init(request: SSHAuthenticationRequest, complete: @escaping (SSHAuthenticationResponse) -> Void) {
        self.request = request
        self.complete = complete
        let savedRemember = UserDefaults.standard.object(forKey: Self.rememberDefaultsKey) as? Bool ?? true
        let allowRemember = request.kind != .oneTimeCode && request.canRemember
        _remember = State(initialValue: allowRemember ? savedRemember : false)
        _revealSecret = State(initialValue: request.echo)
    }

    private var headerTitle: String {
        switch request.kind {
        case .hostTrust:
            return request.isHostKeyChanged ? "服务器主机密钥已变更" : "确认首次连接的服务器"
        case .oneTimeCode:
            if let title = request.promptTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                return sanitized(title)
            }
            return "双重验证（2FA / 验证码）"
        default:
            if let title = request.promptTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                return sanitized(title)
            }
            return "完成 SSH 认证"
        }
    }

    private var headerSymbol: String {
        switch request.kind {
        case .hostTrust:
            return request.isHostKeyChanged ? "exclamationmark.shield.fill" : "checkmark.shield"
        case .oneTimeCode:
            return "key.horizontal.fill"
        default:
            return "lock.shield"
        }
    }

    private var inputPlaceholder: String {
        switch request.kind {
        case .privateKeyPassphrase: return "私钥口令"
        case .oneTimeCode: return "输入 6 位动态验证码或一次性口令"
        default: return "密码或认证响应"
        }
    }

    private var allowsRemembering: Bool {
        request.kind != .oneTimeCode && request.canRemember
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(LocalizedStringKey(headerTitle), systemImage: headerSymbol)
                .font(.title3.weight(.semibold))
                .foregroundStyle(request.kind == .hostTrust && request.isHostKeyChanged ? Color.orange : Color.primary)

            Text(request.target)
                .fontWeight(.medium)
                .textSelection(.enabled)

            promptBody

            if request.kind == .hostTrust {
                hostTrustContent
            } else {
                credentialInputContent
            }

            HStack {
                Spacer()
                Button("取消") { secret = ""; complete(.cancel) }.keyboardShortcut(.cancelAction)
                Button(request.kind == .hostTrust ? "信任并继续" : "继续") { submit() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(request.kind == .hostTrust && request.fingerprint == nil)
            }
        }
        .padding(24)
        .frame(width: 440)
        .onAppear {
            if request.kind != .hostTrust && (request.echo || revealSecret) {
                plainFieldFocused = true
            }
        }
        .environment(\.locale, AppLanguageStore.shared.resolvedLocale)
    }

    @ViewBuilder
    private var promptBody: some View {
        let instruction = request.instruction?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let promptText = request.promptText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if request.kind == .oneTimeCode && (!instruction.isEmpty || !promptText.isEmpty) {
            VStack(alignment: .leading, spacing: 6) {
                if !instruction.isEmpty {
                    Text(sanitized(instruction))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !promptText.isEmpty {
                    Text(sanitized(promptText))
                        .font(.callout.weight(.medium))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            Text(sanitized(request.prompt))
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var hostTrustContent: some View {
        if let fingerprint = request.fingerprint {
            VStack(alignment: .leading, spacing: 4) {
                if let algo = request.hostKeyAlgorithm, !algo.isEmpty {
                    Text(sanitized(algo))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Text(fingerprint)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        }
        Text(request.isHostKeyChanged
            ? "警告：远端主机密钥与历史记录不一致。请务必先核实是否重装或更换主机密钥，以防中间人攻击。"
            : "请通过可信渠道与服务器管理员核对指纹。已知主机密钥变化不会在此自动覆盖。")
            .font(.caption)
            .foregroundStyle(request.isHostKeyChanged ? Color.orange : .secondary)
    }

    @ViewBuilder
    private var credentialInputContent: some View {
        let forcePlainEcho = (request.kind == .oneTimeCode && request.echo)
        HStack(spacing: 8) {
            if forcePlainEcho || revealSecret {
                TextField(LocalizedStringKey(inputPlaceholder), text: $secret)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13, design: .monospaced))
                    .focused($plainFieldFocused)
                    .onSubmit { submit() }
            } else {
                PasteableSecureField(AppLanguageStore.shared.tr(inputPlaceholder), text: $secret, onSubmit: submit, autofocus: true)
                    .frame(height: 24)
            }
            if !forcePlainEcho {
                Button {
                    revealSecret.toggle()
                } label: {
                    Image(systemName: revealSecret ? "eye.slash" : "eye")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 24)
                }
                .buttonStyle(.borderless)
                .help(revealSecret ? "隐藏输入内容" : "显示输入内容以便核对")
                .accessibilityLabel(revealSecret ? "隐藏内容" : "显示内容")
            }
        }
        if allowsRemembering {
            Toggle("保存到 macOS 钥匙串（下次自动登录）", isOn: $remember)
                .onChange(of: remember) { _, next in
                    UserDefaults.standard.set(next, forKey: Self.rememberDefaultsKey)
                }
        }
        Text(LocalizedStringKey(footerHintText))
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private var footerHintText: String {
        if request.kind == .oneTimeCode {
            return "动态验证码仅用于本次身份验证，不会保存到钥匙串。"
        }
        return allowsRemembering
            ? "凭据加密存入系统钥匙串；取消勾选则仅本次生效。"
            : "此认证响应不会保存。"
    }

    private func submit() {
        if request.kind == .hostTrust {
            complete(request.fingerprint == nil ? .cancel : .approveHost)
        } else {
            let value = secret
            secret = ""
            complete(.provide(value, remember: allowsRemembering && remember))
        }
    }

    private func sanitized(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\t" }.prefix(3000))
    }
}
