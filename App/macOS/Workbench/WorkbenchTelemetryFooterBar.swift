import Foundation
import SwiftUI
import SSHMonCore

/// Single `26pt` read-only bottom status bar shared across both `This Mac` and remote SSH nodes.
///
/// Design invariants (`windows.md › Desktop`):
/// - Latency / RTT and live CPU / RAM / Disk telemetry live strictly here (never in the top bar).
/// - Local `This Mac` metrics come exclusively from `LocalMacTelemetrySnapshot` (sampled off `@MainActor`
///   by `LocalMacTelemetrySampler`; zero synchronous `statfs` or `FileManager` I/O inside `body`).
/// - Hides `GPU —` and `自动批: 0` noise unconditionally.
/// - Critical blocking actions (approvals, reconnect) stay in floating/top-stage overlays, never here.
struct WorkbenchTelemetryFooterBar: View {
    let node: WorkbenchNodeItem
    let hostState: HostState?
    let localTelemetry: LocalMacTelemetrySnapshot
    let sidebarVisible: Bool
    let activeRemoteTerminal: SSHTerminalSession?
    let activeLocalPTY: LocalPTYSession?
    var primaryQuotaSnapshot: AgentQuotaSnapshot? = nil
    var allQuotaSnapshots: [AgentQuotaSnapshot] = []
    var detectedCLIs: [DetectedAgentCLI] = []
    var isRefreshingQuota: Bool = false
    var isProbingCLIs: Bool = false
    var activeBot: WorkbenchBot? = nil
    var globalAutonomyDefaults: GlobalAutonomyDefaults = .lockedDefault
    var suggestedAlternateEngine: String? = nil
    @Binding var quotaPopoverPresented: Bool
    var onRefreshQuota: () -> Void = {}
    var onChangeBotQuotaStrategy: ((QuotaExhaustedStrategy?) -> Void)? = nil
    var onSwitchBotEngineNow: ((String) -> Void)? = nil
    var onTapTelemetryDrawer: (() -> Void)? = nil

    private var focusedRemotePane: SSHTerminalSession? {
        activeRemoteTerminal?.splitContainer.activeSession(fallback: activeRemoteTerminal!)
    }

    private var splitPaneCount: Int {
        activeRemoteTerminal?.splitContainer.paneCount ?? 1
    }

    private var isBroadcastActive: Bool {
        guard let remote = activeRemoteTerminal else { return false }
        return remote.splitContainer.hasSplits && remote.splitContainer.isBroadcastInputEnabled
    }

    private var hasCrossServerSplit: Bool {
        guard let remote = activeRemoteTerminal else { return false }
        return remote.splitContainer.allServerIDs.count > 1
    }

    private var showsNodeName: Bool {
        !sidebarVisible || hasCrossServerSplit
    }

    var body: some View {
            HStack(spacing: 8) {
                leftLinkSegment
                    .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 6)

                telemetrySegment

                AirTTYPalette.Border.divider
                    .frame(width: 1, height: 11)
                    .opacity(0.7)

                QuotaFooterSlotView(
                    primarySnapshot: primaryQuotaSnapshot,
                    allSnapshots: allQuotaSnapshots,
                    detectedCLIs: detectedCLIs,
                    isRefreshing: isRefreshingQuota,
                    isProbingCLIs: isProbingCLIs,
                    isLocalNode: node.isLocal,
                    isDemo: hostState?.isDemo == true,
                    activeBot: activeBot,
                    globalDefaults: globalAutonomyDefaults,
                    suggestedAlternateEngine: suggestedAlternateEngine,
                    isPopoverPresented: $quotaPopoverPresented,
                    onRefresh: onRefreshQuota,
                    onChangeBotQuotaStrategy: onChangeBotQuotaStrategy,
                    onSwitchBotEngineNow: onSwitchBotEngineNow
                )
                .layoutPriority(1)

                Spacer(minLength: 6)

                rightDimensionsSegment
                    .fixedSize(horizontal: true, vertical: false)
            }
        .font(.system(size: 10.5))
        .padding(.horizontal, 12)
        .frame(height: WorkbenchLayoutMetrics.footerBarHeight)
        .background(AirTTYPalette.Surface.toolbar)
        .overlay(alignment: .top) {
            AirTTYPalette.Border.divider.frame(height: 1)
        }
    }

    // MARK: - Left: Status Dot + Link Type & RTT

    private var leftLinkSegment: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusDotTint)
                .frame(width: 6, height: 6)

            if showsNodeName {
                Text(verbatim: activeDisplayNodeName)
                    .fontWeight(.medium)
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                Text(verbatim: "·")
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
            }

            Text(verbatim: linkAndRTTText)
                .monospacedDigit()
                .foregroundStyle(linkTextTint)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    private var activeDisplayNodeName: String {
        if let pane = focusedRemotePane {
            return cleanLabel(pane.server.displayName)
        }
        return node.name
    }

    private var statusDotTint: Color {
        if node.isLocal { return MonitorColor.mint }
        if let pane = focusedRemotePane {
            switch pane.tabState.status {
            case .connected, .preview: return pane.isRelayFallback ? MonitorColor.copper : MonitorColor.mint
            case .connecting, .daemonRestarting: return MonitorColor.copper
            case .failed, .ended: return MonitorColor.coral
            case .idle: return node.isOnline ? MonitorColor.mint : AirTTYPalette.Ink.tertiary
            }
        }
        return node.hasAlert ? MonitorColor.copper : (node.isOnline ? MonitorColor.mint : AirTTYPalette.Ink.tertiary)
    }

    private var resolvedRTTMillis: Int? {
        guard !node.isLocal else { return nil }
        if let paneRTT = focusedRemotePane?.tabState.latencyMilliseconds, paneRTT > 0 { return paneRTT }
        if let live = hostState?.liveRTTMillis, live > 0 { return live }
        if let fallback = node.rttMillis, fallback > 0 { return fallback }
        return hostState?.isDemo == true ? (node.isPeerDirect ? 12 : 18) : nil
    }

    private var linkAndRTTText: String {
        if node.isLocal { return "本机" }
        let label: String
        if let pane = focusedRemotePane {
            switch pane.tabState.status {
            case .connecting: return "连接中…"
            case .daemonRestarting: return AppLanguageStore.shared.tr("连接服务重启中…")
            case .failed: return "连接失败"
            case .ended: return "已断开"
            case .connected, .preview, .idle:
                switch pane.linkDisplayKind {
                case .meshDirect: label = "直连"
                case .meshRelay: label = "中继"
                case .jumpSSH: label = "跳板 SSH"
                case .directSSH: label = "SSH"
                }
            }
        } else if !node.isOnline && hostState?.isDemo != true {
            return "离线"
        } else if node.isPeerDirect {
            label = node.isRelayFallback ? "中继" : "直连"
        } else {
            label = node.isJump ? "跳板 SSH" : "SSH"
        }
        return resolvedRTTMillis.map { "\(label) \(min($0, 9999))ms" } ?? label
    }

    private var linkTextTint: Color {
        if node.isLocal { return MonitorColor.secondary }
        if let pane = focusedRemotePane {
            if pane.tabState.status == .failed || pane.tabState.status == .ended { return MonitorColor.coral }
            if pane.isRelayFallback || pane.tabState.status == .connecting { return MonitorColor.copper }
        }
        return (resolvedRTTMillis ?? 0) >= 150 ? MonitorColor.copper : MonitorColor.secondary
    }

    // MARK: - Middle: Concise Telemetry (`CPU · RAM · Disk`)

    @ViewBuilder
    private var telemetrySegment: some View {
        let content = ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                metricReadout("CPU", cpuText, tint: cpuTint)
                dotSeparator
                metricReadout("RAM", ramText, tint: MonitorColor.secondary)
                dotSeparator
                metricReadout("Disk", diskText, tint: MonitorColor.secondary)
            }
            HStack(spacing: 6) {
                metricReadout("CPU", cpuText, tint: cpuTint)
                dotSeparator
                metricReadout("RAM", ramText, tint: MonitorColor.secondary)
            }
            metricReadout("CPU", cpuText, tint: cpuTint)
        }
        .lineLimit(1)

        if !node.isLocal, let onTapTelemetryDrawer {
            Button(action: onTapTelemetryDrawer) {
                content
                    .padding(.horizontal, 6)
                    .frame(height: 20)
            }
            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 4, minHeight: 20))
            .help("查看 \(node.name) 实时遥测 (⌃⌘S)")
            .accessibilityLabel("CPU \(cpuText)，RAM \(ramText)，Disk \(diskText)")
        } else {
            content
                .accessibilityElement(children: .combine)
                .accessibilityLabel("CPU \(cpuText)，RAM \(ramText)，Disk \(diskText)")
        }
    }

    private var dotSeparator: some View {
        Text(verbatim: "·")
            .foregroundStyle(AirTTYPalette.Ink.tertiary.opacity(0.65))
            .accessibilityHidden(true)
    }

    private func metricReadout(_ label: String, _ value: String, tint: Color) -> some View {
        HStack(spacing: 3) {
            Text(verbatim: label)
                .foregroundStyle(AirTTYPalette.Ink.tertiary)
            Text(verbatim: value)
                .fontWeight(.medium)
                .monospacedDigit()
                .foregroundStyle(tint)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var cpuValue: Double? {
        if node.isLocal { return localTelemetry.cpuPercent ?? node.cpuPercent }
        if hostState?.isDemo == true { return hostState?.demoMaximum == true ? 100.0 : 24.0 }
        return hostState?.snapshot?.cpu?.overallPercent ?? node.cpuPercent
    }

    private var cpuText: String {
        guard let cpuValue else { return "—" }
        return String(format: "%.0f%%", cpuValue)
    }

    private var cpuTint: Color {
        guard let cpuValue else { return MonitorColor.secondary }
        return cpuValue >= 85 ? MonitorColor.copper : MonitorColor.secondary
    }

    private var ramText: String {
        if node.isLocal {
            let total = localTelemetry.memoryTotalBytes
            guard total > 0 else { return "—" }
            if let used = localTelemetry.memoryUsedBytes {
                return "\(Self.compactGigabytes(used))/\(Self.compactGigabytes(total))"
            }
            return Self.compactGigabytes(total)
        }
        if hostState?.isDemo == true {
            return hostState?.demoMaximum == true ? "32/32G" : "12.2/32G"
        }
        guard let mem = hostState?.snapshot?.memory, mem.totalBytes > 0 else { return "—" }
        return "\(Self.compactGigabytes(mem.usedBytes))/\(Self.compactGigabytes(mem.totalBytes))"
    }

    private var diskText: String {
        if node.isLocal {
            if let pct = localTelemetry.diskUsedPercent {
                return String(format: "%.0f%%", pct)
            }
            return "—"
        }
        if hostState?.isDemo == true {
            return hostState?.demoMaximum == true ? "100%" : "62%"
        }
        guard let vol = hostState?.selectedVolume else { return "—" }
        return String(format: "%.0f%%", vol.capacityPercent)
    }

    private static func compactGigabytes(_ bytes: UInt64) -> String {
        let gib = Double(bytes) / 1_073_741_824.0
        if gib >= 100 || abs(gib.rounded() - gib) < 0.05 {
            return String(format: "%.0fG", gib)
        }
        if gib >= 1 {
            return String(format: "%.1fG", gib)
        }
        let mib = Double(bytes) / 1_048_576.0
        return String(format: "%.0fM", mib)
    }

    // MARK: - Right: Dimensions, Split/Broadcast, Quota (Zero GPU — / Auto-Approve 0)

    private var rightDimensionsSegment: some View {
        HStack(spacing: 8) {
            if isBroadcastActive {
                HStack(spacing: 3) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 10, weight: .semibold))
                    Text("广播")
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(MonitorColor.copper)
            }

            if splitPaneCount > 1 {
                HStack(spacing: 3) {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.system(size: 10, weight: .medium))
                    Text("\(splitPaneCount) 分屏")
                        .monospacedDigit()
                }
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(MonitorColor.secondary)
            }

            if let pane = focusedRemotePane, pane.canvasState.hasStarted {
                FooterRemoteDimensionsText(dimensionsState: pane.dimensionsState)
            } else if let local = activeLocalPTY {
                Text(verbatim: "\(local.columns)×\(local.rows)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
            }
        }
    }
}

private struct FooterRemoteDimensionsText: View {
    let dimensionsState: SSHTerminalSession.ViewportDimensionsState

    var body: some View {
        Text(verbatim: "\(dimensionsState.columns)×\(dimensionsState.rows)")
            .font(.system(size: 10.5, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(AirTTYPalette.Ink.tertiary)
            .fixedSize(horizontal: true, vertical: false)
    }
}
