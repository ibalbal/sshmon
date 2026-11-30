import AppKit
import SwiftUI
import SSHMonCore

struct FleetServerRowView: View {
    var model: AppModel
    var state: HostState
    let server: ServerDefinition
    let onEdit: () -> Void
    let onRequestResetTrust: () -> Void
    let onRequestForgetCredentials: () -> Void
    let onRequestDelete: () -> Void

    @State private var hovered = false
    @State private var upgradePhase: SSHTerminalSession.DirectUpgradePhase = .idle
    @State private var upgradeToken = UUID()
    @State private var upgradeTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isPeerSelf: Bool { server.isPeerSelfHost && server.peerNodeID != nil }
    private var boundMeshPeer: MeshPeerRuntimeStatus? { server.peerNodeID.flatMap { model.meshController.peer(for: $0) } }
    private var canOfferDirectUpgrade: Bool {
        guard !model.isUpdatingServers, !model.isShuttingDown, let peer = boundMeshPeer else { return false }
        return peer.node.online && peer.linkType == .relay
    }
    private var detached: Bool { model.detachedHostIDs.contains(server.id) }
    private var starred: Bool { model.dockPreferences.favorites.contains(server.id) }
    private var demoProfile: DemoServerProfile? {
        guard model.isDemo, state.snapshot == nil, !state.connecting, !state.hostKeyChanged else { return nil }
        return DemoServerProfile.resolve(for: server, demoMaximum: model.demoMaximum)
    }
    private var online: Bool { state.isMonitoring || (demoProfile?.online == true) }
    private var cpuPercent: Double? { state.snapshot?.cpu?.overallPercent ?? demoProfile?.cpu }
    private var memPercent: Double? { state.snapshot?.memory?.usedPercent ?? demoProfile?.memory }
    private var cpuWarn: Bool { (cpuPercent ?? 0) >= model.services.options.cpuThreshold || state.alertMessage.contains("CPU") }
    private var memWarn: Bool { (memPercent ?? 0) >= model.services.options.memoryThreshold || state.alertMessage.contains("内存") }
    private var hasAttention: Bool { state.hostKeyChanged || !state.alertMessage.isEmpty || state.connecting || cpuWarn || memWarn }
    private var isFallbackSubtitleActive: Bool {
        if case .fallback = upgradePhase { return true }
        return false
    }

    private var statusDotColor: Color {
        if hasAttention { return MonitorColor.copper }
        return online ? MonitorColor.mint.opacity(0.88) : SettingsPalette.tertiaryText.opacity(0.45)
    }

    private var anomalyPillText: String? {
        let lang = AppLanguageStore.shared
        if state.hostKeyChanged { return lang.tr("指纹变更") }
        if !state.alertMessage.isEmpty {
            return state.alertMessage.contains("演示") ? lang.tr("负载偏高") : cleanLabel(state.alertMessage)
        }
        if cpuWarn { return lang.tr("CPU 持续偏高") }
        if memWarn { return lang.tr("内存偏高") }
        return nil
    }

    private var secondaryMetaLine: String {
        if case .fallback(let reason) = upgradePhase { return reason }
        let lang = AppLanguageStore.shared
        let base: String
        if isPeerSelf {
            if let peer = boundMeshPeer, peer.node.online {
                let rttPart = peer.rttMillis > 0 ? " · \(peer.rttMillis) ms" : ""
                switch peer.linkType {
                case .direct: base = lang.tr("组网直连 · 免 SSHD") + rttPart
                case .relay: base = lang.tr("组网中继 · 免 SSHD") + rttPart
                case .disconnected: base = lang.tr("组网节点 · 免 SSHD")
                }
            } else {
                base = lang.tr("组网节点 · 免 SSHD")
            }
        } else if server.usesPeerHostSSH {
            let userPrefix = server.username.isEmpty ? "" : "\(server.username) · "
            let portSuffix = server.port == 22 ? "" : ":\(String(server.port))"
            let baseHostSSH = "\(userPrefix)\(lang.tr("本机 SSH 隧道"))\(portSuffix)"
            guard let peer = boundMeshPeer, peer.node.online else { return baseHostSSH }
            let rttPart = peer.rttMillis > 0 ? " · \(peer.rttMillis) ms" : ""
            if peer.linkType == .direct { return "\(baseHostSSH) · \(lang.tr("已直连"))\(rttPart)" }
            if peer.linkType == .relay { return "\(baseHostSSH) · \(lang.tr("中继"))\(rttPart)" }
            return baseHostSSH
        } else if let demo = demoProfile {
            base = demo.endpoint.replacingOccurrences(of: ":22", with: "")
        } else if server.username.isEmpty {
            base = server.usesSSHConfig && server.port == 22 ? server.host : "\(server.host):\(String(server.port))"
        } else {
            let portSuffix = server.port == 22 ? "" : ":\(String(server.port))"
            base = "\(server.username)@\(server.host)\(portSuffix)"
        }

        if let jump = model.jumpChannel(for: server) {
            return "\(base) · " + lang.trFormat("经%@", cleanLabel(jump.displayName))
        } else if server.jumpChannelID != nil {
            return "\(base) · " + lang.tr("跳板缺失")
        } else if !isPeerSelf, let peerID = server.peerNodeID {
            let peer = boundMeshPeer
            let peerName = cleanLabel(peer?.node.displayName ?? peerID)
            if let peer, peer.node.online {
                switch peer.linkType {
                case .direct: return "\(base) · " + lang.trFormat("经%@（已直连）", peerName)
                case .relay: return "\(base) · " + lang.trFormat("经%@（中继）", peerName)
                case .disconnected: return "\(base) · " + lang.trFormat("经%@", peerName)
                }
            }
            return "\(base) · " + lang.trFormat("经%@", peerName)
        } else if server.usesSSHConfig && server.host != "demo.invalid" {
            return "\(base) · " + lang.tr("SSH 配置")
        }
        return base
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onEdit) {
                HStack(spacing: 12) {
                    Circle().fill(statusDotColor).frame(width: 7, height: 7)
                        .accessibilityLabel(state.hostKeyChanged ? "指纹变更" : (state.connecting ? "连接中" : (online ? "监控中" : "未连接")))

                    VStack(alignment: .leading, spacing: 2.5) {
                        HStack(spacing: 7) {
                            Text(cleanLabel(server.displayName))
                                .font(.system(size: 13.5, weight: .semibold)).foregroundStyle(MonitorColor.text).lineLimit(1)
                            if let pill = anomalyPillText {
                                Text(pill).font(.system(size: 10, weight: .medium)).foregroundStyle(MonitorColor.copper)
                                    .lineLimit(1).padding(.horizontal, 6).padding(.vertical, 1.5)
                                    .background(MonitorColor.copper.opacity(0.13), in: Capsule())
                            }
                        }
                        Text(secondaryMetaLine).font(.system(size: 11.5))
                            .foregroundStyle(isFallbackSubtitleActive ? MonitorColor.secondary : SettingsPalette.tertiaryText)
                            .lineLimit(1).truncationMode(isFallbackSubtitleActive ? .tail : .middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    restingTelemetryText
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            rowDirectUpgradePill
            inlineActionCluster
        }
        .padding(.horizontal, 14).frame(height: 58)
        .background(hovered ? SettingsPalette.hover : .clear)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: upgradePhase)
        .onChange(of: boundMeshPeer?.linkType) { _, nextLink in
            if nextLink == .direct, case .fallback = upgradePhase { resetRowUpgradeState() }
        }
        .onDisappear { upgradeToken = UUID(); upgradeTask?.cancel(); upgradeTask = nil }
        .contextMenu { rowContextMenu }
    }

    @ViewBuilder
    private var rowDirectUpgradePill: some View {
        switch upgradePhase {
        case .upgrading:
            HStack(spacing: 4.5) {
                ProgressView().controlSize(.mini).scaleEffect(0.65).frame(width: 10, height: 10)
                Text("正在升级协议…").font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(MonitorColor.copper)
            .padding(.horizontal, 8.5).frame(height: 24)
            .background(MonitorColor.copper.opacity(0.12), in: Capsule())
            .overlay { Capsule().strokeBorder(MonitorColor.copper.opacity(0.28), lineWidth: 0.75) }
            .fixedSize().transition(.opacity)
            .help(Text("正在协商点对点加密直连路径，当前连接保持不断流"))

        case .succeeded(let rttMillis):
            HStack(spacing: 4) {
                Image(systemName: "checkmark").font(.system(size: 9, weight: .bold))
                if let rttMillis, rttMillis > 0 { Text("已切换直连 · \(rttMillis) ms").monospacedDigit() }
                else { Text("已切换直连") }
            }
            .font(.system(size: 11, weight: .medium)).foregroundStyle(MonitorColor.mint)
            .padding(.horizontal, 8.5).frame(height: 24)
            .background(MonitorColor.mint.opacity(0.14), in: Capsule())
            .overlay { Capsule().strokeBorder(MonitorColor.mint.opacity(0.42), lineWidth: 0.75) }
            .fixedSize().transition(.opacity)

        case .fallback(let reason):
            HStack(spacing: 4) {
                Image(systemName: "checkmark.shield").font(.system(size: 9.5, weight: .medium))
                Text("已保持中继")
            }
            .font(.system(size: 11, weight: .medium)).foregroundStyle(MonitorColor.secondary)
            .padding(.horizontal, 8.5).frame(height: 24)
            .background(SettingsPalette.elevatedControl.opacity(0.75), in: Capsule())
            .overlay { Capsule().strokeBorder(SettingsPalette.fieldBorder, lineWidth: 0.75) }
            .fixedSize().transition(.opacity).help(reason)

        case .idle:
            if canOfferDirectUpgrade {
                Button(action: triggerRowDirectUpgrade) {
                    HStack(spacing: 3.5) {
                        Image(systemName: "arrow.up.right.circle.fill").font(.system(size: 10, weight: .semibold))
                        Text("升级直连").font(.system(size: 11, weight: .medium))
                    }
                }
                .buttonStyle(FleetDirectUpgradePillButtonStyle(reduceMotion: reduceMotion))
                .fixedSize().transition(.opacity)
                .help(Text("尝试建立点对点加密直连以降低延迟，不断开当前会话"))
            }
        }
    }

    private func resetRowUpgradeState() {
        upgradeToken = UUID(); upgradeTask?.cancel(); upgradeTask = nil
        if upgradePhase != .idle { upgradePhase = .idle }
    }

    private func triggerRowDirectUpgrade() {
        if case .upgrading = upgradePhase { return }
        guard let peerID = server.peerNodeID else { return }
        upgradeTask?.cancel()
        let token = UUID(); upgradeToken = token
        upgradePhase = .upgrading
        let startedAt = ContinuousClock.now

        upgradeTask = Task { @MainActor in
            let outcome = await model.performPeerDirectUpgrade(nodeID: peerID)
            guard !Task.isCancelled, upgradeToken == token else { return }
            let elapsed = ContinuousClock.now - startedAt
            if elapsed < .milliseconds(400) { try? await Task.sleep(for: .milliseconds(400) - elapsed) }
            guard !Task.isCancelled, upgradeToken == token else { return }

            if outcome.isDirect {
                upgradePhase = .succeeded(rttMillis: outcome.rttMillis)
                try? await Task.sleep(for: .milliseconds(2_200))
                guard !Task.isCancelled, upgradeToken == token else { return }
                upgradePhase = .idle
            } else {
                upgradePhase = .fallback(outcome.fallbackReason ?? AppLanguageStore.shared.tr("当前网络暂不支持直连，已保持稳定中继"))
                try? await Task.sleep(for: .milliseconds(4_500))
                guard !Task.isCancelled, upgradeToken == token else { return }
                upgradePhase = .idle
            }
        }
    }

    @ViewBuilder
    private var restingTelemetryText: some View {
        if state.hostKeyChanged {
            Text("待核对指纹").font(.system(size: 11.5, weight: .medium)).foregroundStyle(MonitorColor.copper).fixedSize()
        } else if state.connecting {
            Text("连接中…").font(.system(size: 11.5)).foregroundStyle(MonitorColor.copper).fixedSize()
        } else if online {
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Text("CPU").font(.system(size: 10.5)).foregroundStyle(SettingsPalette.tertiaryText)
                    Text(cpuPercent.map { String(format: "%2d%%", Int($0.rounded())) } ?? "—")
                        .font(.system(size: 12, weight: cpuWarn ? .semibold : .medium, design: .monospaced))
                        .monospacedDigit().foregroundStyle(cpuWarn ? MonitorColor.copper : MonitorColor.secondary)
                }.frame(width: 60, alignment: .trailing)

                HStack(spacing: 4) {
                    Text("内存").font(.system(size: 10.5)).foregroundStyle(SettingsPalette.tertiaryText)
                    Text(memPercent.map { String(format: "%2d%%", Int($0.rounded())) } ?? "—")
                        .font(.system(size: 12, weight: memWarn ? .semibold : .medium, design: .monospaced))
                        .monospacedDigit().foregroundStyle(memWarn ? MonitorColor.copper : MonitorColor.secondary)
                }.frame(width: 62, alignment: .trailing)
            }.fixedSize()
        } else {
            Text("未连接").font(.system(size: 11.5)).foregroundStyle(SettingsPalette.tertiaryText).fixedSize()
        }
    }

    private var inlineActionCluster: some View {
        let running = state.isMonitoring || state.connecting
        return HStack(spacing: 5) {
            if !model.isDemo {
                SettingsInlineIconButton(
                    symbol: running ? "stop.fill" : "play.fill",
                    tint: running ? MonitorColor.copper : MonitorColor.mint,
                    active: running,
                    help: running ? "断开监控连接" : "开始实时监控"
                ) { if running { model.stop(server.id) } else { model.start(server.id) } }
                .disabled(model.isUpdatingServers || model.isShuttingDown)
            }
            SettingsInlineIconButton(symbol: "terminal", tint: MonitorColor.mint, help: "打开交互式终端与监控") {
                model.openTerminal(for: server.id)
            }.disabled(model.isUpdatingServers || model.isShuttingDown)

            SettingsInlineIconButton(symbol: "folder", tint: MonitorColor.mint, help: "打开 SFTP 文件管理") {
                model.openSFTP(for: server.id)
            }.disabled(model.isUpdatingServers || model.isShuttingDown)

            SettingsInlineIconButton(
                symbol: "macwindow.on.rectangle", tint: MonitorColor.mint, active: detached,
                help: detached ? "收纳独立浮窗" : "独立显示悬浮面板"
            ) { if detached { model.hidePanel(for: server.id) } else { model.showPanel(for: server.id) } }
        }.fixedSize()
    }

    @ViewBuilder
    private var rowContextMenu: some View {
        Button("编辑服务器配置…") { onEdit() }
        let running = state.isMonitoring || state.connecting
        Button(running ? "断开监控连接" : "开始实时监控") {
            if running { model.stop(server.id) } else { model.start(server.id) }
        }.disabled(model.isDemo || model.isUpdatingServers || model.isShuttingDown)
        Button("打开交互式终端") { model.openTerminal(for: server.id) }.disabled(model.isUpdatingServers || model.isShuttingDown)
        Button("打开 SFTP 文件管理") { model.openSFTP(for: server.id) }.disabled(model.isUpdatingServers || model.isShuttingDown)
        if upgradePhase == .upgrading {
            Button("正在升级协议…") {}.disabled(true)
        } else if canOfferDirectUpgrade {
            Button("升级直连") { triggerRowDirectUpgrade() }
        }
        Button(detached ? "收纳独立浮窗" : "独立显示悬浮面板") {
            if detached { model.hidePanel(for: server.id) } else { model.showPanel(for: server.id) }
        }
        Button(starred ? "取消监控坞星标" : "设为监控坞星标置顶") {
            model.updateDockPreferences { if starred { $0.favorites.remove(server.id) } else { $0.favorites.insert(server.id) } }
        }
        Divider()
        if !isPeerSelf {
            Button("重置信任的主机指纹…") { onRequestResetTrust() }.disabled(model.isDemo || model.isUpdatingServers || model.isShuttingDown)
            Button("清除已保存凭据…", role: .destructive) { onRequestForgetCredentials() }.disabled(model.isDemo || model.isUpdatingServers || model.isShuttingDown)
            Divider()
        }
        Button("删除此服务器…", role: .destructive) { onRequestDelete() }.disabled(model.isUpdatingServers || model.isShuttingDown)
    }
}

private struct FleetDirectUpgradePillButtonStyle: ButtonStyle {
    let reduceMotion: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(MonitorColor.copper)
            .padding(.horizontal, 8.5).frame(height: 24)
            .background(MonitorColor.copper.opacity(configuration.isPressed ? 0.22 : (hovered ? 0.16 : 0.10)), in: Capsule())
            .overlay { Capsule().strokeBorder(MonitorColor.copper.opacity(configuration.isPressed ? 0.48 : (hovered ? 0.38 : 0.24)), lineWidth: 0.75) }
            .scaleEffect(!reduceMotion && configuration.isPressed && isEnabled ? 0.96 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.45)
            .contentShape(Capsule())
            .onHover { hovering in
                hovered = isEnabled && hovering
                if isEnabled && hovering { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
            }
            .onDisappear { if hovered { hovered = false; NSCursor.arrow.set() } }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: configuration.isPressed)
    }
}
