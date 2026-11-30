import AppKit
import SwiftUI
import SSHMonCore

/// Section 2 — Sculptural Security & Identity Showcase Surface (single continuous surface,
/// zero nested boxes): interactive identity band on top + split remote environment / host key trust bar below.
struct SSHJumpChannelIdentityTrustSection: View {
    let channel: SSHJumpChannel
    let linkedIdentity: SSHIdentityProfile?
    let probeReport: SSHConnectionProbeReport?
    let onOpenIdentities: () -> Void
    let onEdit: () -> Void

    @State private var identityHovered = false
    @State private var copyHovered = false
    @State private var copiedFingerprint = false
    @Environment(\.colorScheme) private var colorScheme

    private var effectiveUser: String {
        let own = channel.username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !own.isEmpty { return own }
        return linkedIdentity?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var identityTitle: String {
        let lang = AppLanguageStore.shared
        if let linkedIdentity {
            let name = cleanLabel(linkedIdentity.displayName)
            return name.isEmpty ? lang.tr("共享身份凭证") : name
        }
        switch channel.authentication {
        case .password: return lang.tr("独立账号密码")
        case .privateKey: return lang.tr("独立 SSH 私钥")
        case .automatic: return lang.tr("独立 SSH 代理")
        }
    }

    private var medallionStyle: (symbol: String, tint: Color) {
        if let linkedIdentity {
            switch linkedIdentity.authentication {
            case .privateKey: return ("key.fill", MonitorColor.mint)
            case .password: return ("lock.shield.fill", MonitorColor.blue)
            case .agent: return ("terminal", MonitorColor.secondary)
            }
        }
        switch channel.authentication {
        case .privateKey: return ("key.fill", MonitorColor.mint)
        case .password: return ("lock.shield.fill", MonitorColor.blue)
        case .automatic: return ("terminal", MonitorColor.secondary)
        }
    }

    private var trustBadge: (symbol: String, text: String, tint: Color) {
        let lang = AppLanguageStore.shared
        if let linkedIdentity {
            switch linkedIdentity.authentication {
            case .privateKey:
                if linkedIdentity.usesKeychainPrivateKey {
                    return ("checkmark.shield.fill", lang.tr("钥匙串安全托管"), MonitorColor.mint)
                }
                return ("doc.text", lang.tr("本地私钥"), MonitorColor.secondary)
            case .password:
                if linkedIdentity.hasSavedPassword {
                    return ("lock.fill", lang.tr("钥匙串已加密"), MonitorColor.blue)
                }
                return ("lock", lang.tr("手动输入"), SettingsPalette.tertiaryText)
            case .agent:
                return ("terminal", lang.tr("系统代理"), MonitorColor.secondary)
            }
        }
        if channel.authentication == .privateKey && channel.usesKeychainPrivateKey {
            return ("checkmark.shield.fill", lang.tr("钥匙串安全托管"), MonitorColor.mint)
        }
        return ("key", lang.tr("独立凭据"), SettingsPalette.tertiaryText)
    }

    private var metadataLine: String {
        let lang = AppLanguageStore.shared
        var parts: [String] = []
        if !effectiveUser.isEmpty {
            parts.append("@\(effectiveUser)")
        }
        parts.append(algorithmSummary(lang: lang))
        if let fp = linkedIdentity?.fingerprint, !fp.isEmpty {
            parts.append(Self.abbreviateFingerprint(cleanLabel(fp)))
        }
        return parts.joined(separator: " · ")
    }

    private func algorithmSummary(lang: AppLanguageStore) -> String {
        if let linkedIdentity {
            switch linkedIdentity.authentication {
            case .privateKey:
                let pub = linkedIdentity.publicKey?.lowercased() ?? ""
                if pub.hasPrefix("ssh-ed25519") { return "Ed25519" }
                if pub.hasPrefix("ssh-rsa") { return "RSA" }
                if pub.hasPrefix("ecdsa-") { return "ECDSA" }
                return lang.tr("SSH 私钥")
            case .password:
                return lang.tr("账号密码")
            case .agent:
                return "ssh-agent"
            }
        }
        switch channel.authentication {
        case .privateKey: return lang.tr("SSH 私钥")
        case .password: return lang.tr("账号密码")
        case .automatic: return "ssh-agent"
        }
    }

    private var remoteOSSummary: String {
        guard let report = probeReport else { return "" }
        return cleanLabel(report.remoteSystemSummary)
    }

    private var remoteSSHVersion: String {
        guard let report = probeReport else { return "" }
        return cleanLabel(report.serverVersion).replacingOccurrences(of: "SSH-2.0-", with: "")
    }

    private var hostKeyAlgorithmDisplay: String {
        guard let report = probeReport else { return "" }
        return cleanLabel(report.hostKeyAlgorithm)
    }

    private var hostKeyFingerprintDisplay: String {
        guard let report = probeReport else { return "" }
        return cleanLabel(report.hostKeyFingerprint)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("身份凭证与通道信任")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(MonitorColor.secondary)

            VStack(spacing: 0) {
                topIdentityBand

                Rectangle()
                    .fill(SettingsPalette.divider)
                    .frame(height: 0.5)

                bottomSplitTrustBar
            }
            .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(SettingsPalette.divider, lineWidth: 0.5)
            }
        }
        .onChange(of: channel.id) { _, _ in
            copiedFingerprint = false
        }
        .task(id: copiedFingerprint) {
            guard copiedFingerprint else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copiedFingerprint = false
        }
    }

    private var topIdentityBand: some View {
        let trust = trustBadge
        let medallion = medallionStyle
        let linked = linkedIdentity != nil

        return Button {
            if linked { onOpenIdentities() } else { onEdit() }
        } label: {
            HStack(spacing: 12) {
                Circle()
                    .fill(medallion.tint.opacity(colorScheme == .dark ? 0.16 : 0.11))
                    .frame(width: 36, height: 36)
                    .overlay {
                        Circle()
                            .strokeBorder(medallion.tint.opacity(colorScheme == .dark ? 0.30 : 0.22), lineWidth: 0.75)
                    }
                    .overlay {
                        Image(systemName: medallion.symbol)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(medallion.tint)
                    }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(verbatim: identityTitle)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(MonitorColor.text)
                            .lineLimit(1)

                        HStack(spacing: 3) {
                            Image(systemName: trust.symbol)
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(verbatim: trust.text)
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(trust.tint)
                        .lineLimit(1)
                        .fixedSize()
                    }

                    Text(verbatim: metadataLine)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 3) {
                    Text(linked ? "管理凭证" : "配置认证")
                        .font(.system(size: 11.5, weight: .medium))
                    Image(systemName: linked ? "arrow.up.right" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .foregroundStyle(identityHovered ? MonitorColor.text : SettingsPalette.tertiaryText)
                .fixedSize()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(identityHovered ? SettingsPalette.hover : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { identityHovered = $0 }
        .help(Text(linked ? "点击管理此身份凭证" : "点击编辑通道认证方式"))
    }

    private var bottomSplitTrustBar: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text("远端环境")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(SettingsPalette.tertiaryText)

                if !remoteOSSummary.isEmpty || !remoteSSHVersion.isEmpty {
                    VStack(alignment: .leading, spacing: 1.5) {
                        if !remoteOSSummary.isEmpty {
                            Text(verbatim: remoteOSSummary)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(MonitorColor.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        if !remoteSSHVersion.isEmpty {
                            Text(verbatim: remoteSSHVersion)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(SettingsPalette.tertiaryText)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                } else {
                    Text("待探测获取")
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9.5)
            .frame(maxWidth: .infinity, alignment: .leading)

            Rectangle()
                .fill(SettingsPalette.divider)
                .frame(width: 0.5)

            VStack(alignment: .leading, spacing: 3) {
                Text("主机指纹")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(SettingsPalette.tertiaryText)

                if let report = probeReport, !hostKeyFingerprintDisplay.isEmpty {
                    VStack(alignment: .leading, spacing: 1.5) {
                        HStack(spacing: 5) {
                            Text(verbatim: hostKeyFingerprintDisplay)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(MonitorColor.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer(minLength: 2)

                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(report.hostKeyFingerprint, forType: .string)
                                copiedFingerprint = true
                            } label: {
                                Image(systemName: copiedFingerprint ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 10, weight: copiedFingerprint ? .bold : .medium))
                                    .foregroundStyle(
                                        copiedFingerprint
                                            ? MonitorColor.mint
                                            : (copyHovered ? MonitorColor.text : SettingsPalette.tertiaryText)
                                    )
                                    .frame(width: 20, height: 16)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .fixedSize()
                            .onHover { copyHovered = $0 }
                            .help(Text(copiedFingerprint ? "已复制" : "复制指纹"))
                        }

                        if !hostKeyAlgorithmDisplay.isEmpty {
                            Text(verbatim: hostKeyAlgorithmDisplay)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(SettingsPalette.tertiaryText)
                                .lineLimit(1)
                        }
                    }
                } else {
                    Text("首次探测后显示")
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9.5)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private static func abbreviateFingerprint(_ raw: String) -> String {
        guard raw.count > 17 else { return raw }
        let prefix = raw.prefix(11)
        let suffix = raw.suffix(4)
        return "\(prefix)…\(suffix)"
    }
}
