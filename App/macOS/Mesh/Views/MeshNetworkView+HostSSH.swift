import AppKit
import SwiftUI
import SSHMonCore

/// Distribution edition of this build (Plan 2 edition clarity).
enum SSHMonEdition: Equatable, Sendable {
    /// Mac App Store build: App Sandbox, in-process engine, no host shell PTY hosting.
    case appStoreSandbox
    /// Developer ID build: non-sandboxed, zero-SSHD host PTY + system OpenSSH.
    case developerIDDirect

    static var current: SSHMonEdition {
        #if SSHMON_MAS
        return .appStoreSandbox
        #else
        return .developerIDDirect
        #endif
    }

    var title: String {
        switch self {
        case .appStoreSandbox: return "App Store 沙盒版"
        case .developerIDDirect: return "Developer ID 完整版"
        }
    }

    var symbol: String {
        switch self {
        case .appStoreSandbox: return "lock.shield"
        case .developerIDDirect: return "checkmark.seal"
        }
    }

    /// Whether zero-SSHD host shell (`allowHostPTY`) hosting is available in this edition.
    var supportsHostPTY: Bool { self == .developerIDDirect }
}

/// Opens System Settings › General › Sharing (Remote Login) with a legacy pane fallback.
enum RemoteLoginSettingsLink {
    static let candidateURLs: [URL] = [
        "x-apple.systempreferences:com.apple.Sharing-Settings.extension",
        "x-apple.systempreferences:com.apple.preferences.sharing",
    ].compactMap(URL.init(string:))

    @MainActor
    @discardableResult
    static func open(using opener: (URL) -> Bool = { NSWorkspace.shared.open($0) }) -> Bool {
        for url in candidateURLs where opener(url) {
            return true
        }
        return false
    }
}

/// Unobtrusive distribution edition badge (`App Store 沙盒版` vs `Developer ID 完整版`).
struct SSHMonEditionBadge: View {
    var edition: SSHMonEdition = .current

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: edition.symbol)
                .font(.system(size: 9.5, weight: .semibold))
            Text(LocalizedStringKey(edition.title))
                .font(.system(size: 10.5, weight: .medium))
        }
        .foregroundStyle(MonitorColor.secondary)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(SettingsPalette.subtleFill, in: Capsule())
        .fixedSize()
        .help(edition == .appStoreSandbox
              ? "App Store 沙盒版：本机终端经系统「远程登录」SSH 隧道提供"
              : "Developer ID 完整版：支持免 SSHD 本机直连终端与系统 OpenSSH")
        .accessibilityElement(children: .combine)
    }
}

extension MeshNetworkView {
    // MARK: - Edition Indicator

    var editionIndicator: some View {
        SSHMonEditionBadge()
    }

    var editionHeaderRow: some View {
        HStack(spacing: 7) {
            Text("当前版本")
                .font(.system(size: 11.5))
                .foregroundStyle(SettingsPalette.tertiaryText)
            editionIndicator
            Spacer()
        }
        .padding(.horizontal, 2)
    }

    func triggerPeerDirectUpgrade(nodeID: String) {
        guard !mesh.upgradingNodeIDs.contains(nodeID) else { return }
        peerUpgradeFeedback.removeValue(forKey: nodeID)
        Task { @MainActor in
            let startedAt = ContinuousClock.now
            let outcome = await mesh.performDirectUpgrade(nodeID: nodeID)
            let elapsed = ContinuousClock.now - startedAt
            if elapsed < .milliseconds(400) {
                try? await Task.sleep(for: .milliseconds(400) - elapsed)
            }
            if outcome.isDirect {
                peerUpgradeFeedback[nodeID] = .succeeded(rttMillis: outcome.rttMillis)
                try? await Task.sleep(for: .milliseconds(2_200))
                if case .succeeded = peerUpgradeFeedback[nodeID] { peerUpgradeFeedback.removeValue(forKey: nodeID) }
            } else {
                let notice = outcome.message.map { AppLanguageStore.shared.tr($0) }
                    ?? AppLanguageStore.shared.tr("当前网络暂不支持直连，已保持稳定中继")
                peerUpgradeFeedback[nodeID] = .fallback(notice)
                try? await Task.sleep(for: .milliseconds(4_500))
                if case .fallback = peerUpgradeFeedback[nodeID] { peerUpgradeFeedback.removeValue(forKey: nodeID) }
            }
        }
    }

    // MARK: - HOST_SSH (macOS Remote Login) Tunnel Policy

    @ViewBuilder
    var hostSSHPolicyRows: some View {
        let policy = mesh.status.selfPolicy
        SettingsInspectorRow(
            "允许经组网隧道连接本机 SSH（沙盒合规）",
            subtitle: "受信设备经端到端加密隧道连接本机「远程登录」SSH（127.0.0.1），使用 Mac 登录账号与密码或密钥获得完整终端与 SFTP；开启或修改端口时需验证 Touch ID"
        ) {
            Toggle("允许经组网隧道连接本机 SSH", isOn: Binding(
                get: { mesh.status.selfPolicy.allowHostSSH },
                set: { enabled in
                    var next = mesh.status.selfPolicy
                    next.allowHostSSH = enabled
                    Task { await mesh.updateSelfPolicy(next) }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(mesh.isBusy)
        }

        if policy.allowHostSSH {
            SettingsCardDivider()

            SettingsInspectorRow("本机 SSH 端口", subtitle: "默认 22；仅转发到本机回环地址的该端口") {
                HStack(spacing: 6) {
                    SettingsTextInput(title: "22", text: $hostSSHPortText, monospaced: true, invalid: !hostSSHPortInputIsValid)
                        .frame(width: 72)
                        .onSubmit { commitHostSSHPort() }
                    Button("应用") { commitHostSSHPort() }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                        .disabled(mesh.isBusy || !hostSSHPortInputIsValid || parsedHostSSHPort == policy.effectiveHostSSHPort)
                }
            }

            SettingsCardDivider()

            hostSSHReachabilityRow
        }
    }

    var parsedHostSSHPort: Int? {
        Int(hostSSHPortText.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var hostSSHPortInputIsValid: Bool {
        parsedHostSSHPort.map(MeshHostSSHPort.isValid) ?? false
    }

    /// Port edits are committed explicitly (never per keystroke) so Touch ID prompts once per change.
    func commitHostSSHPort() {
        guard let port = parsedHostSSHPort, MeshHostSSHPort.isValid(port) else {
            hostSSHPortText = String(mesh.status.selfPolicy.effectiveHostSSHPort)
            return
        }
        guard port != mesh.status.selfPolicy.effectiveHostSSHPort else { return }
        var next = mesh.status.selfPolicy
        next.hostSSHPort = port == MeshHostSSHPort.defaultPort ? 0 : port
        Task {
            await mesh.updateSelfPolicy(next)
            await mesh.probeHostSSH()
        }
    }

    @ViewBuilder
    var hostSSHReachabilityRow: some View {
        let probe = mesh.hostSSHProbe
        let port = mesh.status.selfPolicy.effectiveHostSSHPort
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                hostSSHProbeBadge(probe: probe, port: port)
                Spacer(minLength: 8)
                Button {
                    Task { await mesh.probeHostSSH() }
                } label: {
                    HStack(spacing: 4) {
                        if mesh.isProbingHostSSH { ProgressView().controlSize(.mini).scaleEffect(0.7) }
                        Text("重新检测")
                    }
                }
                .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                .disabled(mesh.isProbingHostSSH)
            }

            if let probe, !probe.reachable {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.copper)
                    Text("未检测到本机 SSH 服务：请在「系统设置 › 通用 › 共享」中开启「远程登录」，并允许当前用户访问。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    Button("打开系统设置 · 远程登录") {
                        RemoteLoginSettingsLink.open()
                    }
                    .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    .fixedSize()
                }
            }
        }
        .padding(.vertical, 4)
        .task(id: "\(port)-\(mesh.status.selfPolicy.allowHostSSH)") {
            guard mesh.status.selfPolicy.allowHostSSH else { return }
            if mesh.hostSSHProbe?.port != port || mesh.hostSSHProbe == nil {
                await mesh.probeHostSSH()
            }
        }
    }

    func hostSSHProbeBadge(probe: MeshHostSSHProbeResult?, port: Int) -> some View {
        let tint: Color
        let label: Text
        if mesh.isProbingHostSSH && probe == nil {
            tint = SettingsPalette.tertiaryText
            label = Text("正在检测本机 SSH 服务…")
        } else if let probe {
            if probe.reachable {
                tint = MonitorColor.mint
                let banner = probe.banner.trimmingCharacters(in: .whitespacesAndNewlines)
                label = banner.isEmpty
                    ? Text("远程登录已就绪 · 端口 \(probe.port)")
                    : Text("远程登录已就绪 · 端口 \(probe.port) · \(cleanLabel(banner))")
            } else {
                tint = MonitorColor.copper
                label = Text("远程登录未开启 · 端口 \(probe.port)")
            }
        } else {
            tint = SettingsPalette.tertiaryText
            label = Text("尚未检测 · 端口 \(port)")
        }
        return HStack(spacing: 6) {
            Circle().fill(tint).frame(width: 7, height: 7)
            label
                .font(.system(size: 11.5, design: .default))
                .foregroundStyle(MonitorColor.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .accessibilityElement(children: .combine)
    }
}
