import SSHMonCore
import SwiftUI
import SSHMonPersistence
import SSHMonShared

/// Grouped card: collapsible containers/processes workloads + SSH channel row.
struct HostDetailOperationsCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let liveMetrics: LinuxMetricsSnapshot?
    let isLiveStreaming: Bool
    let liveStreamStatus: String
    /// Transport of the resolved connection target; `nil` when no SSH target is configured.
    let transport: MobileChannelTransport?
    var canStreamMetrics: Bool? = nil
    var configurationError: String? = nil
    let isDemoMode: Bool
    let onStartStream: () -> Void
    let onStopStream: () -> Void
    let onLoadDemo: () -> Void
    let onConfigureSSH: () -> Void

    @State private var workloadTab: HostWorkloadsBentoCard.WorkloadTab = .containers
    @State private var workloadsExpanded: Bool = false

    private var hasConnectionTarget: Bool {
        transport != nil
    }

    private var hasMetricsTarget: Bool {
        canStreamMetrics ?? hasConnectionTarget
    }

    var body: some View {
        let sshStatusText: String = {
            if let configurationError { return configurationError }
            if let transport {
                return "\(transport.shortBadge) · 已就绪"
            }
            return "未配置 SSH 凭据"
        }()
        let sshStatusColor = configurationError != nil ? MobilePalette.coral
            : (hasConnectionTarget ? MobilePalette.pulse : MobilePalette.secondary)

        return VStack(spacing: 0) {
            DisclosureGroup(
                isExpanded: Binding(
                    get: { workloadsExpanded },
                    set: { newVal in
                        let anim = MobileMotion.resolved(MobileMotion.springInteractive, reduceMotion: reduceMotion)
                        withAnimation(anim) { workloadsExpanded = newVal }
                    }
                )
            ) {
                HostWorkloadsBentoCard(
                    workloadTab: $workloadTab,
                    liveMetrics: liveMetrics,
                    isLiveStreaming: isLiveStreaming,
                    liveStreamStatus: liveStreamStatus,
                    hasConnectionTarget: hasMetricsTarget,
                    isDemoMode: isDemoMode,
                    onStartStream: onStartStream,
                    onStopStream: onStopStream,
                    onLoadDemo: onLoadDemo,
                    onConfigureSSH: onConfigureSSH
                )
                .padding(.top, 6)
                .padding(.bottom, 12)
            } label: {
                HStack {
                    Text("容器与进程")
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.text)
                    Spacer(minLength: 8)
                    Text(HostWorkloadsBentoCard.summaryText(for: liveMetrics))
                        .font(MobileType.monoCaption)
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(1)
                }
                .padding(.vertical, 13)
            }
            .tint(MobilePalette.muted)
            .padding(.horizontal, 16)

            Divider().overlay(MobilePalette.line).padding(.leading, 16)

            Button {
                onConfigureSSH()
            } label: {
                HStack {
                    Text("SSH 通道")
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.text)
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(hasConnectionTarget ? MobilePalette.pulse : MobilePalette.muted)
                            .frame(width: 6, height: 6)
                        Text(sshStatusText)
                            .font(MobileType.monoCaption)
                            .foregroundStyle(sshStatusColor)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(MobilePalette.muted)
                    }
                }
                .padding(.vertical, 13)
                .padding(.horizontal, 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .serverCard()
    }
}
