import SSHMonCore
import SwiftUI

struct TerminalSessionManagementManagedRow: View {
    let item: TerminalSessionManagementItem
    let showHostName: Bool
    var isSelected: Bool = false
    var onSelect: (() -> Void)? = nil
    let onPrimaryAction: () -> Void
    let onReconnect: () -> Void
    let onRename: () -> Void
    let onTerminate: () -> Void
    let onForget: () -> Void
    let onRevokeShare: () -> Void
    let onRetryRemoval: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false

    private var cap: TerminalSessionManagementCapabilities { item.capabilities }
    private var canTriggerPrimary: Bool { cap.canAttachOrFocus || cap.canViewLastScreen }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) {
                    identityColumn
                    Spacer(minLength: 10)
                    trailingControls
                }
                VStack(alignment: .leading, spacing: 6) {
                    identityColumn
                    trailingControls
                }
            }

            if item.pendingRemovalRetry {
                inlineRemovalError
            }

            if let deniedNotice = item.deniedNotice {
                Label {
                    Text(verbatim: deniedNotice)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.circle")
                        .accessibilityHidden(true)
                }
                .airttyConnectionPromptFont(.caption, weight: .medium)
                .foregroundStyle(TerminalSessionManagementStyle.destructiveForeground(colorScheme))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowBackground)
        .contentShape(.rect)
        .onHover { isHovering = $0 }
        .onTapGesture(count: 2) {
            if canTriggerPrimary { onPrimaryAction() }
        }
        .onTapGesture {
            onSelect?()
        }
        .contextMenu {
            menuItems
        }
        .accessibilityElement(children: .contain)
    }

    private var rowBackground: Color {
        if isSelected { return TerminalSessionManagementStyle.selectionFill(colorScheme) }
        if isHovering { return .primary.opacity(0.04) }
        return .clear
    }

    private var identityColumn: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: item.name)
                    .airttyConnectionPromptFont(.body, weight: .semibold)
                    .fixedSize(horizontal: false, vertical: true)
                if let openTabLabel = item.openTabLabel {
                    Text(verbatim: openTabLabel)
                        .airttyConnectionPromptFont(.caption2, weight: .medium)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                }
            }

            let meta = item.metadataLine(includeHost: showHostName)
            if !meta.isEmpty {
                Text(verbatim: meta)
                    .airttyConnectionPromptFont(.caption, design: .monospaced)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var trailingControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 10) {
                controlStatusLabel
                routeBadge
                hoverPrimaryButton
                moreMenuButton
            }
            .fixedSize(horizontal: true, vertical: false)

            VStack(alignment: .leading, spacing: 6) {
                controlStatusLabel
                HStack(spacing: 8) {
                    routeBadge
                    hoverPrimaryButton
                    moreMenuButton
                }
            }
        }
    }

    private var controlStatusLabel: some View {
        Label {
            Text(verbatim: item.controlRole.statusText)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: item.controlRole.symbolName)
                .accessibilityHidden(true)
        }
        .labelStyle(.titleAndIcon)
        .airttyConnectionPromptFont(.caption, weight: item.controlRole == .localController ? .medium : .regular)
        .foregroundStyle(
            item.controlRole == .localController
                ? TerminalSessionManagementStyle.liveForeground(colorScheme)
                : .secondary
        )
    }

    @ViewBuilder
    private var routeBadge: some View {
        if item.routeState != .hidden {
            RouteBadgeView(
                route: item.route,
                state: item.routeState,
                detailContext: .init(destination: item.hostLabel)
            )
        }
    }

    @ViewBuilder
    private var hoverPrimaryButton: some View {
        if isHovering, let primaryTitle = item.primaryActionTitle {
            Button(action: onPrimaryAction) {
                Text(verbatim: primaryTitle)
                    .airttyConnectionPromptFont(.caption, weight: .semibold)
                    .padding(.horizontal, 8)
                    .frame(minWidth: TerminalSessionManagementStyle.minTarget, minHeight: TerminalSessionManagementStyle.minTarget)
            }
            .buttonStyle(.bordered)
            .tint(TerminalSessionManagementStyle.actionForeground(colorScheme))
        }
    }

    @ViewBuilder
    private var moreMenuButton: some View {
        if cap.hasMenuActions {
            Menu {
                menuItems
            } label: {
                Image(systemName: "ellipsis")
                    .airttyConnectionPromptFont(.callout, weight: .medium)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: TerminalSessionManagementStyle.minTarget, minHeight: TerminalSessionManagementStyle.minTarget)
                    .contentShape(.rect)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("更多操作，\(item.name)")
        }
    }

    @ViewBuilder
    private var menuItems: some View {
        if let primaryTitle = item.primaryActionTitle {
            Button(action: onPrimaryAction) {
                Label(
                    primaryTitle,
                    systemImage: cap.canAttachOrFocus ? "arrow.uturn.left.circle" : "clock.arrow.circlepath"
                )
            }
        }
        if cap.canReconnectNewShell {
            Button(action: onReconnect) {
                Label("重新连接", systemImage: "arrow.clockwise")
            }
        }
        if cap.canRename {
            Button(action: onRename) {
                Label("重命名", systemImage: "pencil")
            }
        }
        if cap.canRevokeShare || cap.canTerminate || cap.canForget {
            Divider()
        }
        if cap.canRevokeShare {
            Button(role: .destructive, action: onRevokeShare) {
                Label("撤销共享", systemImage: "person.2.slash")
            }
        }
        if cap.canTerminate {
            Button(role: .destructive, action: onTerminate) {
                Label("结束会话", systemImage: "stop.circle")
            }
        }
        if cap.canForget {
            Button(role: .destructive, action: onForget) {
                Label("忘记", systemImage: "trash")
            }
        }
    }

    private var inlineRemovalError: some View {
        let errorColor = TerminalSessionManagementStyle.destructiveForeground(colorScheme)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                errorMessage(errorColor)
                Spacer(minLength: 8)
                inlineRetryButton
            }
            VStack(alignment: .leading, spacing: 6) {
                errorMessage(errorColor)
                inlineRetryButton
            }
        }
        .padding(.top, 2)
    }

    private func errorMessage(_ color: Color) -> some View {
        Label {
            Text(verbatim: item.removalErrorDetail ?? "删除历史失败")
                .airttyConnectionPromptFont(.caption, weight: .medium)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.circle")
                .accessibilityHidden(true)
        }
        .foregroundStyle(color)
    }

    private var inlineRetryButton: some View {
        Button(action: onRetryRemoval) {
            Text(verbatim: "重试")
                .airttyConnectionPromptFont(.caption, weight: .semibold)
                .padding(.horizontal, 10)
                .frame(minWidth: TerminalSessionManagementStyle.minTarget, minHeight: TerminalSessionManagementStyle.minTarget)
        }
        .buttonStyle(.bordered)
    }
}
