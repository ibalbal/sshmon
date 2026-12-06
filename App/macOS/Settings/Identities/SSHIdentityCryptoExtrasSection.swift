import AppKit
import SwiftUI
import SSHMonCore
import SSHMonSSHMac

/// Reusable OpenSSH User Certificate (`-cert.pub`) and custom `IdentityAgent` controls
/// for `SSHIdentityEditorSheet`.
struct SSHIdentityCertificateRow: View {
    var model: AppModel
    @Binding var certificatePath: String?
    @Binding var certificateBookmarkBase64: String?
    @Environment(\.settingsCreationLayout) private var layout

    private var bindingText: Binding<String> {
        Binding(
            get: { certificatePath ?? "" },
            set: { next in
                let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
                certificatePath = trimmed.isEmpty ? nil : next
                if trimmed.isEmpty { certificateBookmarkBase64 = nil }
            }
        )
    }

    var body: some View {
        SettingsInspectorRow("SSH 用户证书（选填）", subtitle: "留空时自动探测同名 -cert.pub 证书") {
            HStack(spacing: 6) {
                SettingsTextInput(title: layout.isForm ? "id_ed25519-cert.pub" : "~/.ssh/id_ed25519-cert.pub", text: bindingText, monospaced: true)
                    .frame(width: layout.isForm ? nil : 150)
                Button("选择…", action: chooseCertificateFile)
                    .controlSize(.small)
                    .fixedSize()
                if !(certificatePath?.isEmpty ?? true) {
                    Button {
                        certificatePath = nil
                        certificateBookmarkBase64 = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(SettingsPalette.tertiaryText)
                    }
                    .buttonStyle(.plain)
                    .help("清除证书路径")
                }
            }
        }
    }

    private func chooseCertificateFile() {
        let picker = NSOpenPanel()
        picker.title = "选择 OpenSSH 用户证书 (-cert.pub)"
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.showsHiddenFiles = true
        picker.directoryURL = model.defaultSSHDirectoryURL()
        picker.presentNonBlocking { response in
            guard response == .OK, let url = picker.url else { return }
            certificatePath = url.path
            certificateBookmarkBase64 = try? CredentialsStore.makeSecurityScopedBookmarkBase64(for: url)
        }
    }
}

struct SSHIdentityPublicKeyBox: View {
    var model: AppModel
    let identityID: UUID
    let publicKey: String
    let fingerprint: String?
    let onFeedback: (Bool, String) -> Void

    @State private var copiedPublicKey = false

    var body: some View {
        let shortID = String(identityID.uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("公钥 (.pub)").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(MonitorColor.secondary)
                if let fp = fingerprint, !fp.isEmpty { SettingsTagPill(text: cleanLabel(fp), tint: MonitorColor.blue) }
                Spacer(minLength: 4)
                Button {
                    model.exportSSHKeyToDisk(content: publicKey, suggestedFilename: "sshmon_identity_\(shortID).pub") { res in
                        switch res {
                        case .success(let url): onFeedback(true, "已导出公钥至：\(cleanLabel(url.lastPathComponent))")
                        case .failure(let err): onFeedback(false, "导出失败：\(SSHOutputSanitizer.clean(err.localizedDescription))")
                        }
                    }
                } label: { Text("导出…").font(.system(size: 10.5, weight: .medium)).foregroundStyle(MonitorColor.secondary) }.buttonStyle(.plain)

                Button {
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(publicKey, forType: .string)
                    copiedPublicKey = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copiedPublicKey = false }
                } label: {
                    Text(copiedPublicKey ? "✓ 已复制" : "复制公钥")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(copiedPublicKey ? MonitorColor.mint : MonitorColor.blue)
                }.buttonStyle(.plain)
            }
            Text(publicKey).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(MonitorColor.text.opacity(0.88))
                .lineLimit(2).truncationMode(.middle).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(SettingsPalette.cardBorder, lineWidth: 1) }
    }
}

struct SSHIdentityAgentRow: View {
    @Binding var identityAgent: String?
    @Environment(\.settingsCreationLayout) private var layout

    private enum AgentPreset: String {
        case automatic
        case onePassword
        case secretive
        case disabled
        case custom
    }

    private var currentPreset: AgentPreset {
        guard let raw = identityAgent?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .automatic
        }
        if raw.caseInsensitiveCompare("none") == .orderedSame { return .disabled }
        if raw == "1password" || raw.contains("2BUA8C4S2C.com.1password") { return .onePassword }
        if raw == "secretive" || raw.contains("com.maxgoedjen.Secretive") { return .secretive }
        return .custom
    }

    private var presetLabel: String {
        switch currentPreset {
        case .automatic: return "自动检测 (SSH_AUTH_SOCK / 1Password)"
        case .onePassword: return "1Password SSH Agent"
        case .secretive: return "Secretive (安全隔区代理)"
        case .disabled: return "禁用代理 (none)"
        case .custom: return "自定义套接字…"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingsInspectorRow("SSH Agent 代理源", subtitle: "支持 1Password、Secretive、FIDO2 sk-* 硬件代理") {
                Menu {
                    Button("自动检测 (SSH_AUTH_SOCK / 1Password)") { identityAgent = nil }
                    Button("1Password SSH Agent") { identityAgent = SSHConfigImporter.onePasswordAgentSocketPath }
                    Button("Secretive (安全隔区代理)") { identityAgent = SSHConfigImporter.secretiveAgentSocketPath }
                    Button("禁用外部代理 (none)") { identityAgent = "none" }
                    Divider()
                    Button("自定义 UNIX 套接字路径…") {
                        if currentPreset != .custom {
                            identityAgent = "~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"
                        }
                    }
                } label: {
                    Text(presetLabel)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                        .frame(width: 196, alignment: .leading)
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
            }

            if currentPreset == .custom {
                SettingsInspectorRow("代理套接字路径") {
                    SettingsTextInput(
                        title: "/path/to/agent.sock",
                        text: Binding(
                            get: { identityAgent ?? "" },
                            set: { identityAgent = $0.isEmpty ? nil : $0 }
                        ),
                        monospaced: true
                    )
                    .frame(width: layout.isForm ? nil : 218)
                }
            }
        }
    }
}
