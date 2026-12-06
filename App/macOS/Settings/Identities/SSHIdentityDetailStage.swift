import SwiftUI
import SSHMonCore

struct SSHIdentityDetailStage: View {
    let item: SSHIdentityProfile
    let boundServers: [ServerDefinition]
    let boundJumps: [SSHJumpChannel]
    let bannerMessage: String
    let busy: Bool
    let isUsernameCopied: Bool
    let isPublicKeyCopied: Bool
    let isFingerprintCopied: Bool
    let isServerMonitoring: (UUID) -> Bool
    let onDismissBanner: () -> Void
    let onEdit: () -> Void
    let onCopyUsername: (String) -> Void
    let onCopyPublicKey: (String) -> Void
    let onExportPublicKey: (String) -> Void
    let onCopyFingerprint: (String) -> Void
    let onRequestClearSecrets: () -> Void
    let onRequestDelete: () -> Void
    let onSelectServer: (UUID) -> Void
    let onSelectJumpChannel: (UUID) -> Void

    @State private var usernameHovered = false
    @State private var menuHovered = false
    @State private var fpCopyHovered = false
    @State private var clearSecretHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !bannerMessage.isEmpty {
                SettingsResourceNoticeBar(message: bannerMessage, onDismiss: onDismissBanner)
            }

            heroHeader
                .padding(.horizontal, 28)
                .padding(.top, 24)
                .padding(.bottom, 18)

            Rectangle()
                .fill(SettingsPalette.divider)
                .frame(height: 1)
                .padding(.horizontal, 28)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    propertiesSection
                    if let pub = item.publicKey, !pub.isEmpty {
                        SSHIdentityPublicKeySection(
                            publicKey: pub, onExport: { onExportPublicKey(pub) }
                        )
                        .padding(.top, 20)
                    }
                    sectionDivider
                    SSHIdentityBoundAssetsSection(
                        boundServers: boundServers,
                        boundJumps: boundJumps,
                        isServerMonitoring: isServerMonitoring,
                        onSelectServer: onSelectServer,
                        onSelectJumpChannel: onSelectJumpChannel
                    )
                }
                .padding(.horizontal, 28)
                .padding(.top, 18)
                .padding(.bottom, 28)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsPalette.canvas)
    }

    private var heroHeader: some View {
        let eyebrow = heroEyebrow
        return HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Image(systemName: eyebrow.symbol)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(eyebrow.tint)
                    Text(verbatim: eyebrow.text)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(eyebrow.tint)
                }

                Text(verbatim: cleanLabel(item.displayName))
                    .font(.system(size: 22, weight: .bold))
                    .tracking(-0.3)
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                usernameHandle
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if let key = item.publicKey, !key.isEmpty {
                    Button(isPublicKeyCopied ? "✓ 已复制" : "复制公钥") { onCopyPublicKey(key) }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                        .fixedSize()
                }
                Button("编辑", action: onEdit)
                    .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    .fixedSize()
                    .disabled(busy)

                moreMenu
            }
            .padding(.top, 2)
        }
    }

    @ViewBuilder
    private var usernameHandle: some View {
        if item.username.isEmpty {
            Text("未预设默认账号")
                .font(.system(size: 12.5, design: .monospaced))
                .foregroundStyle(SettingsPalette.tertiaryText)
        } else {
            Button {
                onCopyUsername(item.username)
            } label: {
                HStack(spacing: 5) {
                    Text(verbatim: "@\(item.username)")
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(usernameHovered ? MonitorColor.text : MonitorColor.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if isUsernameCopied {
                        HStack(spacing: 3) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text("已复制")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(MonitorColor.mint)
                    } else if usernameHovered {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(SettingsPalette.tertiaryText)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text("点击复制默认用户名"))
            .onHover { usernameHovered = $0 }
        }
    }

    private var moreMenu: some View {
        Menu {
            Button(action: onEdit) { Label("编辑身份凭证…", systemImage: "pencil") }
            if let pub = item.publicKey, !pub.isEmpty {
                Button { onCopyPublicKey(pub) } label: { Label("复制公钥 (.pub)", systemImage: "doc.on.doc") }
            }
            if item.hasSavedPassword || item.hasSavedPassphrase {
                Divider()
                Button(role: .destructive, action: onRequestClearSecrets) {
                    Label("清除已存密码/口令…", systemImage: "eraser")
                }
                .disabled(busy)
            }
            Divider()
            Button(role: .destructive, action: onRequestDelete) {
                Label("删除此身份凭证…", systemImage: "trash")
            }
            .disabled(busy)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(menuHovered ? MonitorColor.text : MonitorColor.secondary)
                .frame(width: 26, height: 26)
                .background(
                    menuHovered ? SettingsPalette.hover : .clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .tint(menuHovered ? MonitorColor.text : MonitorColor.secondary)
        .frame(width: 26, height: 26)
        .fixedSize()
        .help(Text("更多操作"))
        .accessibilityLabel(Text("更多操作"))
        .onHover { menuHovered = $0 }
    }

    private var propertiesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            propertyRow("认证方式") {
                Text(verbatim: item.authentication.title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(MonitorColor.text)
            }

            propertyRow("存储策略") {
                Text(verbatim: storagePolicyText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(MonitorColor.text)
            }

            if item.authentication == .privateKey, let fp = item.fingerprint, !fp.isEmpty {
                propertyRow("SHA256 指纹") {
                    HStack(spacing: 8) {
                        Text(verbatim: fp)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(MonitorColor.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Button {
                            onCopyFingerprint(fp)
                        } label: {
                            Text(isFingerprintCopied ? "✓ 已复制" : "复制")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(isFingerprintCopied ? MonitorColor.mint : (fpCopyHovered ? MonitorColor.text : MonitorColor.blue))
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .onHover { fpCopyHovered = $0 }
                    }
                }
            }

            if item.authentication == .privateKey, !item.usesKeychainPrivateKey, !item.privateKeyPath.isEmpty {
                propertyRow("私钥路径") {
                    Text(verbatim: item.privateKeyPath)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }

            if item.authentication == .privateKey, item.hasSavedPassphrase {
                propertyRow("私钥口令") {
                    HStack(spacing: 10) {
                        Text("口令已加密存入钥匙串")
                            .font(.system(size: 12.5))
                            .foregroundStyle(MonitorColor.text)
                        Button("清除口令", action: onRequestClearSecrets)
                            .buttonStyle(.plain)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(clearSecretHovered ? MonitorColor.coral : MonitorColor.secondary)
                            .disabled(busy)
                            .onHover { clearSecretHovered = $0 }
                    }
                }
            }

            if item.authentication == .password {
                propertyRow("保存状态") {
                    HStack(spacing: 10) {
                        Text(item.hasSavedPassword ? "密码已加密存入钥匙串" : "未预存（连接时按需输入）")
                            .font(.system(size: 12.5))
                            .foregroundStyle(item.hasSavedPassword ? MonitorColor.text : MonitorColor.copper)
                        if item.hasSavedPassword {
                            Button("清除密码", action: onRequestClearSecrets)
                                .buttonStyle(.plain)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(clearSecretHovered ? MonitorColor.coral : MonitorColor.secondary)
                                .disabled(busy)
                                .onHover { clearSecretHovered = $0 }
                        }
                    }
                }
            }

            propertyRow("最近更新") {
                Text(verbatim: formattedUpdatedDate)
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(SettingsPalette.tertiaryText)
            }
        }
    }

    private func propertyRow<Content: View>(_ label: LocalizedStringKey, @ViewBuilder value: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(SettingsPalette.tertiaryText)
                .frame(width: 84, alignment: .leading)
            value()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var sectionDivider: some View {
        Rectangle()
            .fill(SettingsPalette.divider)
            .frame(height: 1)
            .padding(.vertical, 18)
    }

    private var heroEyebrow: (symbol: String, text: String, tint: Color) {
        let lang = AppLanguageStore.shared
        switch item.authentication {
        case .privateKey:
            if item.usesKeychainPrivateKey {
                let algo = detectedKeyAlgorithm(from: item.publicKey)
                let text = algo.map { "\($0) · \(lang.tr("钥匙串安全托管"))" } ?? lang.tr("SSH 密钥 · 钥匙串安全托管")
                return ("checkmark.shield.fill", text, MonitorColor.mint)
            }
            let text = item.privateKeyBookmarkBase64 != nil ? lang.tr("本地私钥 · 安全书签") : lang.tr("本地私钥 · 路径引用")
            return ("doc.text", text, MonitorColor.secondary)
        case .password:
            if item.hasSavedPassword {
                return ("checkmark.shield.fill", lang.tr("账号密码 · 钥匙串已加密"), MonitorColor.blue)
            }
            return ("lock.open", lang.tr("账号密码 · 未存钥匙串"), MonitorColor.copper)
        case .agent:
            return ("terminal", lang.tr("SSH 代理 · 系统会话"), MonitorColor.secondary)
        }
    }

    private var storagePolicyText: String {
        let lang = AppLanguageStore.shared
        switch item.authentication {
        case .privateKey:
            if item.usesKeychainPrivateKey { return lang.tr("macOS 钥匙串（ThisDeviceOnly）") }
            return item.privateKeyBookmarkBase64 != nil ? lang.tr("本地私钥文件（安全书签）") : lang.tr("本地私钥文件（路径引用）")
        case .password:
            return item.hasSavedPassword ? lang.tr("macOS 钥匙串（ThisDeviceOnly）") : lang.tr("连接时按需输入")
        case .agent:
            return lang.tr("系统 ssh-agent 会话")
        }
    }

    private var formattedUpdatedDate: String {
        guard item.updatedAt.timeIntervalSince1970 > 0 else { return "—" }
        return item.updatedAt.formatted(date: .abbreviated, time: .shortened)
    }

    private func detectedKeyAlgorithm(from publicKey: String?) -> String? {
        guard let trimmed = publicKey?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("ssh-ed25519") { return "Ed25519" }
        if trimmed.hasPrefix("sk-ssh-ed25519") { return "FIDO2 Ed25519" }
        if trimmed.hasPrefix("ssh-rsa") { return "RSA" }
        if trimmed.hasPrefix("ecdsa-sha2-") { return "ECDSA" }
        return nil
    }
}
