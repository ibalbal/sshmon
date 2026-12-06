import SwiftUI
import SSHMonCore

struct SSHIdentityMethodPicker: View {
    @Binding var selection: AuthenticationMethod

    var body: some View {
        VStack(spacing: 8) {
            option(.privateKey, symbol: "key.horizontal", title: "SSH 密钥", detail: "生成新密钥，或导入已有的私钥文件。")
            option(.password, symbol: "lock", title: "账号密码", detail: "将 SSH 登录密码保存在此 Mac 的钥匙串。")
            option(.agent, symbol: "terminal", title: "SSH 代理", detail: "由 ssh-agent、1Password 或其他代理提供密钥。")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("认证方式"))
    }

    private func option(_ method: AuthenticationMethod, symbol: String, title: LocalizedStringKey,
                        detail: LocalizedStringKey) -> some View {
        let selected = method == selection
        return Button {
            selection = method
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 32, height: 34)
                    .foregroundStyle(selected ? MonitorColor.mint : Color.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.body.weight(.semibold)).foregroundStyle(.primary)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(selected ? MonitorColor.mint : Color.secondary)
                    .accessibilityHidden(true)
            }
            .padding(12)
            .contentShape(Rectangle())
            .background(selected ? MonitorColor.mint.opacity(0.08) : SettingsPalette.card, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? MonitorColor.mint : SettingsPalette.cardBorder) }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct SSHIdentityKeyActions: View {
    let isGenerating: Bool
    let supportsSecureEnclave: Bool
    let isCreating: Bool
    let onGenerate: () -> Void
    let onGenerateSecureEnclave: () -> Void
    let onImport: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { actions }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 8) { actions }
        }
        .controlSize(isCreating ? .regular : .small)
    }

    @ViewBuilder private var actions: some View {
        Button(action: onImport) { Label("导入本地私钥…", systemImage: "folder") }
        Button(action: onGenerate) {
            if isGenerating { ProgressView().controlSize(.mini) }
            else { Label("生成 Ed25519", systemImage: "key.fill") }
        }
        if supportsSecureEnclave {
            Button(action: onGenerateSecureEnclave) { Label("安全隔区密钥", systemImage: "touchid") }
                .help("在 Apple 安全隔区生成不可导出的 P-256 硬件私钥（Touch ID 签名）")
        }
    }
}
