import SwiftUI
import SSHMonCore

struct SSHJumpChannelIndexRail: View {
    let channels: [SSHJumpChannel]
    let selectedChannelID: UUID?
    @Binding var searchQuery: String
    @Binding var filter: SSHJumpChannelsView.ChannelFilter
    let busy: Bool
    let isDemo: Bool
    let probeState: (UUID) -> JumpChannelProbeState
    let boundCount: (UUID) -> Int
    let onSelect: (UUID) -> Void
    let onEdit: (SSHJumpChannel) -> Void
    let onProbe: (SSHJumpChannel) -> Void
    let onOpenTrustList: () -> Void
    let onForgetCredentials: (SSHJumpChannel) -> Void
    let onDelete: (SSHJumpChannel) -> Void
    let onResetFilter: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            railHeader
            Rectangle()
                .fill(SettingsPalette.divider)
                .frame(height: 1)

            if channels.isEmpty {
                railEmptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(channels) { channel in
                            SSHJumpChannelIndexRow(
                                channel: channel,
                                isSelected: selectedChannelID == channel.id,
                                probeState: probeState(channel.id),
                                boundCount: boundCount(channel.id),
                                busy: busy,
                                isDemo: isDemo,
                                onSelect: { onSelect(channel.id) },
                                onEdit: { onEdit(channel) },
                                onProbe: { onProbe(channel) },
                                onOpenTrustList: onOpenTrustList,
                                onForgetCredentials: { onForgetCredentials(channel) },
                                onDelete: { onDelete(channel) }
                            )
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsPalette.inspector)
    }

    private var railHeader: some View {
        VStack(alignment: .leading, spacing: 7) {
            SettingsSearchInput(text: $searchQuery, placeholder: "搜索通道、地址或主机")
                .withFindShortcut()
            Picker("筛选", selection: $filter) {
                ForEach(SSHJumpChannelsView.ChannelFilter.allCases, id: \.self) { tab in
                    Text(verbatim: tab.title).tag(tab)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var railEmptyState: some View {
        VStack(spacing: 8) {
            Text("无匹配通道")
                .font(.system(size: 12))
                .foregroundStyle(SettingsPalette.tertiaryText)
            Button("重置筛选", action: onResetFilter)
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(MonitorColor.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 16)
    }
}

private struct SSHJumpChannelIndexRow: View {
    let channel: SSHJumpChannel
    let isSelected: Bool
    let probeState: JumpChannelProbeState
    let boundCount: Int
    let busy: Bool
    let isDemo: Bool
    let onSelect: () -> Void
    let onEdit: () -> Void
    let onProbe: () -> Void
    let onOpenTrustList: () -> Void
    let onForgetCredentials: () -> Void
    let onDelete: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 9) {
                healthDot
                    .frame(width: 10, height: 10)

                VStack(alignment: .leading, spacing: 2) {
                    Text(cleanLabel(channel.displayName))
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)

                    Text(verbatim: "\(channel.host):\(channel.port)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                statusReadout
                    .fixedSize()
            }
            .padding(.horizontal, 10)
            .frame(height: 54)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? SettingsPalette.selectedRow : (hovered ? SettingsPalette.hover : Color.clear),
                in: RoundedRectangle(cornerRadius: 7.5, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovered = $0 }
        .contextMenu {
            Button("编辑通道", action: onEdit)
            Button("探测连通性", action: onProbe).disabled(busy || probeState.isProbing)
            Divider()
            Button("管理受信任主机指纹", action: onOpenTrustList).disabled(isDemo || busy)
            Button("清除保存的凭据", role: .destructive, action: onForgetCredentials).disabled(isDemo || busy)
            Divider()
            Button("删除此通道", role: .destructive, action: onDelete).disabled(busy || boundCount > 0)
        }
    }

    @ViewBuilder
    private var healthDot: some View {
        switch probeState {
        case .probing:
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.6)
        case .reachable:
            Circle()
                .fill(MonitorColor.mint)
                .frame(width: 7, height: 7)
        case .failed:
            Circle()
                .fill(MonitorColor.coral)
                .frame(width: 7, height: 7)
        case .untested:
            Circle()
                .fill(SettingsPalette.tertiaryText.opacity(0.45))
                .frame(width: 7, height: 7)
        }
    }

    @ViewBuilder
    private var statusReadout: some View {
        switch probeState {
        case .reachable(nil, _, _):
            Text("可达").foregroundStyle(MonitorColor.mint)
        case .reachable(let ms?, _, _):
            Text("\(ms) ms")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(SSHJumpRouteVectorDiagram.latencyColor(ms))
        case .failed:
            Text("失败")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(MonitorColor.coral)
        case .probing:
            Text("…")
                .font(.system(size: 11))
                .foregroundStyle(MonitorColor.blue)
        case .untested:
            Text("—")
                .font(.system(size: 11))
                .foregroundStyle(SettingsPalette.tertiaryText)
        }
    }
}
