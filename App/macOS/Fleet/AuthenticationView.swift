import SwiftUI
import SSHMonCore

struct AuthenticationView: View {
    private static let rememberDefaultsKey = "auth.rememberInKeychain.v1"
    let request: SSHAuthenticationRequest
    let complete: (SSHAuthenticationResponse) -> Void
    @State private var secret = ""
    @State private var revealSecret = false
    @State private var remember: Bool

    init(request: SSHAuthenticationRequest, complete: @escaping (SSHAuthenticationResponse) -> Void) {
        self.request = request
        self.complete = complete
        let savedRemember = UserDefaults.standard.object(forKey: Self.rememberDefaultsKey) as? Bool ?? true
        _remember = State(initialValue: request.canRemember ? savedRemember : false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(request.kind == .hostTrust ? "确认首次连接的服务器" : "完成 SSH 认证", systemImage: request.kind == .hostTrust ? "checkmark.shield" : "lock.shield")
                .font(.title3.weight(.semibold))
            Text(request.target).fontWeight(.medium).textSelection(.enabled)
            Text(sanitized(request.prompt)).font(.callout).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if request.kind == .hostTrust {
                if let fingerprint = request.fingerprint {
                    Text(fingerprint).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }
                Text("请通过可信渠道与服务器管理员核对指纹。已知主机密钥变化不会在此自动覆盖。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                let placeholder = request.kind == .privateKeyPassphrase ? "私钥口令" : "密码或认证响应"
                HStack(spacing: 8) {
                    if revealSecret {
                        TextField(placeholder, text: $secret)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 13, design: .monospaced))
                            .onSubmit { submit() }
                    } else {
                        PasteableSecureField(placeholder, text: $secret, onSubmit: submit, autofocus: true)
                            .frame(height: 24)
                    }
                    Button {
                        revealSecret.toggle()
                    } label: {
                        Image(systemName: revealSecret ? "eye.slash" : "eye")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 24)
                    }
                    .buttonStyle(.borderless)
                    .help(revealSecret ? "隐藏密码内容" : "显示输入的密码以便核对")
                    .accessibilityLabel(revealSecret ? "隐藏密码" : "显示密码")
                }
                if request.canRemember {
                    Toggle("保存到 macOS 钥匙串（下次自动登录）", isOn: $remember)
                        .onChange(of: remember) { _, next in
                            UserDefaults.standard.set(next, forKey: Self.rememberDefaultsKey)
                        }
                }
                Text(request.canRemember ? "凭据加密存入系统钥匙串；取消勾选则仅本次生效。" : "此认证响应不会保存。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("取消") { secret = ""; complete(.cancel) }.keyboardShortcut(.cancelAction)
                Button(request.kind == .hostTrust ? "信任并继续" : "继续") { submit() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(request.kind == .hostTrust && request.fingerprint == nil)
            }
        }
        .padding(24).frame(width: 440)
    }

    private func submit() {
        if request.kind == .hostTrust { complete(request.fingerprint == nil ? .cancel : .approveHost) }
        else {
            let value = secret
            secret = ""
            complete(.provide(value, remember: request.canRemember && remember))
        }
    }

    private func sanitized(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\t" }.prefix(3000))
    }
}
