import Foundation
import SwiftUI
import SSHMonCore

/// Compact single-line companion host telemetry strip embedded at the bottom of MainStage.
/// Embodies "Monitoring as Companion Highlight": low visual weight, always glanceable.
struct WorkbenchTelemetryFooterBar: View {
    let node: WorkbenchNodeItem
    let hostState: HostState?
    let autoApprovedCount: Int
    var gpuPercent: Double? = nil
    var quotaSnapshot: AgentQuotaSnapshot? = nil
    var onTapAutoApprovalAudit: (() -> Void)? = nil
    var onTapTelemetryDrawer: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 10) {
            nodeBadge

            divider

            metricSlot(label: "CPU", value: cpuText, tint: cpuTint)
            metricSlot(label: "RAM", value: ramText, tint: MonitorColor.blue)
            metricSlot(label: "GPU", value: gpuText, tint: MonitorColor.secondary)
            metricSlot(label: "Disk", value: diskText, tint: MonitorColor.secondary)

            divider

            metricSlot(label: "RTT", value: rttText, tint: rttTint)

            Spacer(minLength: 6)

            if let quotaSnapshot {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    quotaChip(quotaSnapshot, now: context.date)
                }
            }

            autoApprovalChip

            if let onTapTelemetryDrawer {
                Button(action: onTapTelemetryDrawer) {
                    HStack(spacing: 3) {
                        Image(systemName: "waveform.path.ecg")
                            .font(.system(size: 10, weight: .medium))
                        Text(verbatim: "遥测")
                    }
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(SettingsPalette.subtleFill, in: Capsule())
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 999, minHeight: 20))
                .help("展开右侧实时遥测抽屉")
                .accessibilityLabel("展开实时遥测抽屉")
            }
        }
        .font(.system(size: 10.5))
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(SettingsPalette.toolbar)
        .overlay(alignment: .top) {
            SettingsPalette.divider.frame(height: 0.75)
        }
    }

    private var nodeBadge: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(node.isOnline ? MonitorColor.mint : SettingsPalette.tertiaryText)
                .frame(width: 6, height: 6)
            Text(node.name)
                .fontWeight(.medium)
                .foregroundStyle(MonitorColor.text)
                .lineLimit(1)
            Text("· \(node.tier.badgeLabel)")
                .foregroundStyle(MonitorColor.secondary)
                .lineLimit(1)
        }
    }

    private func quotaChip(_ snapshot: AgentQuotaSnapshot, now: Date) -> some View {
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let countdown = snapshot.formattedResetCountdown(nowUnixMs: nowMs)
        let label = countdown.map { "\(snapshot.shortBadgeText) · ↻\($0)" } ?? snapshot.shortBadgeText
        let remaining = snapshot.remainingPercent ?? 100
        let tint: Color = remaining <= 0 ? MonitorColor.coral : (remaining <= 20 ? MonitorColor.copper : MonitorColor.blue)

        return HStack(spacing: 4) {
            Image(systemName: "gauge.with.dots.needle.33percent")
                .font(.system(size: 10, weight: .medium))
            Text(verbatim: label)
                .monospacedDigit()
                .lineLimit(1)
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(0.12), in: Capsule())
        .help(Text(verbatim: Self.quotaTooltip(for: snapshot, countdown: countdown)))
    }

    private static func quotaTooltip(for snapshot: AgentQuotaSnapshot, countdown: String?) -> String {
        var parts = [snapshot.modelName.isEmpty ? snapshot.agentKind.rawValue : snapshot.modelName]
        if let tokens = snapshot.formattedTokenUsage() { parts.append("上下文 \(tokens)") }
        if let pct = snapshot.remainingPercent { parts.append("剩余 \(pct)%") }
        if let countdown { parts.append("重置倒计时 \(countdown)") }
        if !snapshot.sourceLabel.isEmpty { parts.append(snapshot.sourceLabel) }
        return parts.joined(separator: " · ")
    }

    private var autoApprovalChip: some View {
        Button {
            onTapAutoApprovalAudit?()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "checkmark.shield")
                    .font(.system(size: 10, weight: .medium))
                Text("自动批: \(autoApprovedCount)")
                    .monospacedDigit()
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(autoApprovedCount > 0 ? MonitorColor.mint : MonitorColor.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(SettingsPalette.subtleFill, in: Capsule())
        }
        .buttonStyle(WorkbenchPressableStyle(cornerRadius: 999, minHeight: 20))
        .help("已由分级自动审批引擎静默放行的安全操作数")
    }

    private var divider: some View {
        SettingsPalette.divider.frame(width: 1, height: 11)
    }

    private func metricSlot(label: String, value: String, tint: Color) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .foregroundStyle(MonitorColor.secondary)
            Text(value)
                .fontWeight(.medium)
                .monospacedDigit()
                .foregroundStyle(tint)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var cpuValue: Double? {
        if node.isLocal { return node.cpuPercent }
        if hostState?.isDemo == true { return hostState?.demoMaximum == true ? 100.0 : 24.6 }
        return hostState?.snapshot?.cpu?.overallPercent ?? node.cpuPercent
    }

    private var cpuText: String {
        cpuValue.map { MetricFormat.percent($0) } ?? "—"
    }

    private var cpuTint: Color {
        guard let cpuValue else { return MonitorColor.secondary }
        return cpuValue >= 85 ? MonitorColor.copper : MonitorColor.mint
    }

    private var ramText: String {
        if node.isLocal {
            let total = ProcessInfo.processInfo.physicalMemory
            return total > 0 ? MetricFormat.bytes(total) : "—"
        }
        if hostState?.isDemo == true {
            return hostState?.demoMaximum == true ? "100%" : "38.2%"
        }
        guard let mem = hostState?.snapshot?.memory, mem.totalBytes > 0 else { return "—" }
        return "\(MetricFormat.bytes(mem.usedBytes))/\(MetricFormat.bytes(mem.totalBytes))"
    }

    private var gpuText: String {
        gpuPercent.map { MetricFormat.percent($0) } ?? "—"
    }

    private var diskText: String {
        if node.isLocal {
            if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: "/"),
               let free = attrs[.systemFreeSize] as? NSNumber {
                return "\(MetricFormat.bytes(free.uint64Value)) 可用"
            }
            return "—"
        }
        if hostState?.isDemo == true { return "62%" }
        guard let vol = hostState?.selectedVolume else { return "—" }
        return MetricFormat.percent(vol.capacityPercent)
    }

    private var rttText: String {
        if node.isLocal { return "0ms" }
        if let ms = hostState?.liveRTTMillis ?? node.rttMillis {
            return "\(ms)ms"
        }
        return "—"
    }

    private var rttTint: Color {
        if node.isLocal { return MonitorColor.mint }
        guard let ms = hostState?.liveRTTMillis ?? node.rttMillis else { return MonitorColor.secondary }
        return ms >= 150 ? MonitorColor.copper : MonitorColor.text
    }
}
