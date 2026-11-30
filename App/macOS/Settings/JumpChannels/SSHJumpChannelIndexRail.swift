import SwiftUI
import SSHMonCore

/// Calm 224pt left index rail for「跳板通道」matching「身份凭证」to the exact pixel.
struct SSHJumpChannelIndexRail: View {
    let channels: [SSHJumpChannel]
    @Binding var selectedChannelID: UUID?
    @Binding var searchQuery: String
    @Binding var filter: SSHJumpChannelsView.ChannelFilter
    let anyProbing: Bool
    let busy: Bool
    let isDemo: Bool
    let probeState: (UUID) -> JumpChannelProbeState
    let boundCount: (UUID) -> Int
    let onProbeAll: () -> Void
    let onCreateChannel: () -> Void
    let onEdit: (SSHJumpChannel) -> Void
    let onProbe: (SSHJumpChannel) -> Void
    let onResetHostTrust: (SSHJumpChannel) -> Void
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
                                onSelect: { selectedChannelID = channel.id },
                                onEdit: { onEdit(channel) },
                                onProbe: { onProbe(channel) },
                                onResetHostTrust: { onResetHostTrust(channel) },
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
        .frame(width: 224)
        .frame(maxHeight: .infinity)
        .background(SettingsPalette.inspector)
    }

    private var railHeader: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text("跳板通道")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
                SSHJumpRailIconButton(
                    symbol: "bolt.horizontal.fill",
                    isLoading: anyProbing,
                    help: "全部探测",
                    disabled: busy || anyProbing,
                    action: onProbeAll
                )
                SSHJumpRailIconButton(
                    symbol: "plus",
                    isLoading: false,
                    help: "新建跳板通道",
                    disabled: busy,
                    action: onCreateChannel
                )
            }

            SettingsSearchInput(text: $searchQuery, placeholder: "搜索通道、地址或主机")
                .padding(.top, 10)

            filterStrip
                .padding(.top, 8)
        }
        .padding(.horizontal, 14)
        .padding(.top, 18)
        .padding(.bottom, 10)
    }

    private var filterStrip: some View {
        HStack(spacing: 2) {
            ForEach(SSHJumpChannelsView.ChannelFilter.allCases, id: \.self) { tab in
                SSHJumpRailFilterTab(
                    title: tab.title,
                    isActive: filter == tab,
                    action: { filter = tab }
                )
            }
            Spacer(minLength: 0)
        }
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

private struct SSHJumpRailIconButton: View {
    let symbol: String
    let isLoading: Bool
    let help: LocalizedStringKey
    let disabled: Bool
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Group {
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.72)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(hovered && !disabled ? MonitorColor.text : MonitorColor.secondary)
                }
            }
            .frame(width: 26, height: 26)
            .background(
                hovered && !disabled ? SettingsPalette.hover : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled && !isLoading ? 0.42 : 1)
        .help(Text(help))
        .accessibilityLabel(Text(help))
        .onHover { hovered = !disabled && $0 }
    }
}

private struct SSHJumpRailFilterTab: View {
    let title: String
    let isActive: Bool
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                .foregroundStyle(isActive ? MonitorColor.text : (hovered ? MonitorColor.secondary : SettingsPalette.tertiaryText))
                .padding(.horizontal, 7.5)
                .padding(.vertical, 3.5)
                .background(
                    isActive ? SettingsPalette.selectedRow : (hovered ? SettingsPalette.hover : Color.clear),
                    in: Capsule()
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovered = $0 }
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
    let onResetHostTrust: () -> Void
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
        .onHover { hovered = $0 }
        .contextMenu {
            Button("编辑通道", action: onEdit)
            Button("探测连通性", action: onProbe).disabled(busy || probeState.isProbing)
            Divider()
            Button("重置跳板主机指纹", action: onResetHostTrust).disabled(isDemo || busy)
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
        case .reachable(let ms, _, _):
            let clamped = max(1, ms)
            Text("\(clamped) ms")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(SSHJumpRouteVectorDiagram.latencyColor(clamped))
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
