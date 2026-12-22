import AppKit
import Foundation
import SwiftUI
import SSHMonCore

struct TerminalTabChip: View {
    let tab: SSHTerminalSession
    let chipWidth: CGFloat
    let totalTabCount: Int
    let sameServerTabCount: Int
    let sameServerOrdinal: Int
    let isWorkspaceServer: Bool
    let hasMultipleServersInBar: Bool
    let shortcutLabel: String?
    let isSelected: Bool
    let isDark: Bool
    let mint: Color
    let primaryText: Color
    let secondary: Color
    let reduceMotion: Bool
    let select: () -> Void
    let openTabInCurrentDirectory: () -> Void
    let addSameServerTab: () -> Void
    let reconnectTab: () -> Void
    let closeOtherTabs: () -> Void
    let close: () -> Void
    @State private var hovered = false
    @State private var closeHovered = false

    private var displayPane: SSHTerminalSession {
        tab.splitContainer.displaySession
    }
    private var activityState: SSHTerminalSession.TabActivityState {
        if tab.splitContainer.anyWaitingApproval {
            return .waitingApproval
        }
        return displayPane.tabActivityState
    }
    private var isAbnormal: Bool { activityState == .abnormal }
    private var isWaitingApproval: Bool { activityState == .waitingApproval }
    private var showsUnreadCompletionHighlight: Bool {
        !isSelected
            && tab.splitContainer.anyCompletedUnreadTask
            && activityState.isReadyForInput
    }
    private var tooltipServerTitle: String {
        guard sameServerTabCount > 1 else { return tab.tabServerTitle }
        let badgeIndex = tab.instanceNumber > 1 ? tab.instanceNumber : sameServerOrdinal
        return "\(tab.tabServerTitle) #\(badgeIndex)"
    }
    private func isPathLabel(_ primary: String) -> Bool {
        guard displayPane.activeCommand.isEmpty else { return false }
        return primary.hasPrefix("~/") || primary.hasPrefix("/") || primary.contains("\\")
    }
    private var surfaceFill: Color {
        if isWaitingApproval && !isSelected {
            return hovered ? TerminalActivityPalette.warmAmber.opacity(0.18) : TerminalActivityPalette.warmAmber.opacity(0.11)
        }
        if isSelected {
            return isDark ? Color.white.opacity(0.095) : Color.black.opacity(0.065)
        }
        if showsUnreadCompletionHighlight {
            return hovered ? mint.opacity(0.12) : mint.opacity(0.08)
        }
        if hovered {
            return isDark ? Color.white.opacity(0.048) : Color.black.opacity(0.038)
        }
        return .clear
    }
    private var borderStroke: Color {
        if isWaitingApproval {
            return TerminalActivityPalette.warmAmber.opacity(isSelected ? 0.50 : 0.36)
        }
        if showsUnreadCompletionHighlight {
            return mint.opacity(0.24)
        }
        guard isSelected else { return .clear }
        if isAbnormal {
            return TerminalActivityPalette.coralRed.opacity(0.32)
        }
        return isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.075)
    }
    private var activeUnderlineTint: Color {
        activityState.accentTint(mint: mint)
    }

    var body: some View {
        let pane = displayPane
        let label = pane.tabDisplayLabel(
            ordinal: sameServerOrdinal,
            sameServerCount: sameServerTabCount,
            isWorkspaceServer: isWorkspaceServer,
            hasMultipleServersInBar: hasMultipleServersInBar
        )

        HStack(spacing: 4) {
            Button(action: select) {
                HStack(spacing: 5) {
                    statusIndicator
                        .frame(width: 14, height: 14, alignment: .center)

                    HStack(spacing: 3.5) {
                        if let badge = label.badge {
                            Text(badge)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(secondary.opacity(0.75))
                                .fixedSize()
                        }

                        if let serverPrefix = label.serverPrefix {
                            Text(serverPrefix)
                                .font(.system(size: 10.5, weight: .regular))
                                .foregroundStyle(secondary.opacity(0.72))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text("·")
                                .font(.system(size: 10))
                                .foregroundStyle(secondary.opacity(0.45))
                                .fixedSize()
                        }

                        Text(label.primary)
                            .font(.system(size: 11.5, weight: (isSelected || isWaitingApproval) ? .medium : .regular, design: label.isMonospaced ? .monospaced : .default))
                            .foregroundStyle((isSelected || isWaitingApproval) ? primaryText : secondary.opacity(0.92))
                            .lineLimit(1)
                            .truncationMode(isPathLabel(label.primary) ? .middle : .tail)
                            .layoutPriority(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, 7)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tooltipText)

            ZStack {
                if hovered {
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(closeHovered ? primaryText : secondary.opacity(0.78))
                            .frame(width: 20, height: 20)
                            .background(
                                Circle()
                                    .fill(closeHovered ? (isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.09)) : .clear)
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .onHover { closeHovered = $0 }
                    .help("关闭标签页并断开此连接（⌘W）")
                    .accessibilityLabel("关闭并断开 \(tab.tabServerTitle) 标签页")
                } else if let shortcutLabel {
                    Text(shortcutLabel)
                        .font(.system(size: 10, weight: .regular, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(secondary.opacity(isSelected ? 0.55 : 0.40))
                        .lineLimit(1)
                }
            }
            .frame(width: 20, height: 20, alignment: .center)
            .padding(.trailing, 4)
        }
        .frame(width: chipWidth, height: 27)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(surfaceFill))
        .overlay { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(borderStroke, lineWidth: 0.65) }
        .overlay(alignment: .bottom) {
            if isSelected {
                Capsule()
                    .fill(activeUnderlineTint.opacity(isDark ? 0.85 : 0.92))
                    .frame(height: 1.5)
                    .padding(.horizontal, 9)
            }
        }
        .onHover { isHovering in
            hovered = isHovering
            if !isHovering { closeHovered = false }
        }
        .contextMenu {
            Button(action: openTabInCurrentDirectory) {
                Label("在当前路径新开标签页", systemImage: "plus.rectangle.on.folder")
            }
            .disabled(!pane.canvasState.hasStarted)
            Button(action: addSameServerTab) {
                Label("新建空白标签页", systemImage: "plus.square.on.square")
            }
            Divider()
            if let currentPath = tab.currentWorkingDirectoryForNewTab, !currentPath.isEmpty {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(currentPath, forType: .string)
                } label: {
                    Label("复制当前远程路径", systemImage: "doc.on.doc")
                }
            }
            Button(action: pane.clearScreen) {
                Label("清屏并清空回滚", systemImage: "eraser")
            }
            .disabled(!pane.canvasState.hasStarted)
            if pane.isObserverReadOnly {
                Button {
                    Task { _ = await pane.requestControl() }
                } label: {
                    Label("申请控制权", systemImage: "hand.raised")
                }
                .disabled(pane.isRequestingControl)
            }
            if pane.reconnectAction == .start {
                Button(action: reconnectTab) {
                    Label("重新连接", systemImage: "arrow.clockwise")
                }
            }
            Divider()
            if !pane.isDemo && !pane.isHistoryOnly && (pane.status == .connected || pane.status == .connecting || pane.status == .daemonRestarting) {
                Button {
                    tab.onDetachRequested?()
                } label: {
                    Label("分离会话（保留后台运行）", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
            if !pane.isDemo {
                Button(role: .destructive) {
                    tab.onForgetRequested?()
                } label: {
                    Label("忘记会话…", systemImage: "trash")
                }
            }
            if totalTabCount > 1 {
                Button(role: .destructive, action: closeOtherTabs) {
                    Label("关闭其他标签页", systemImage: "xmark.square")
                }
            }
            Button(role: .destructive, action: close) {
                Label("结束并关闭标签页", systemImage: "xmark.circle")
            }
        }
    }

    @ViewBuilder
    private var statusIndicator: some View {
        let tint = activityState.accentTint(mint: mint)
        if tab.splitContainer.anyBellActive {
            Image(systemName: "bell.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(TerminalActivityPalette.warmAmber)
        } else {
            switch activityState {
            case .connecting, .runningCommand:
                ITermMicroSpinner(tint: tint, paused: reduceMotion)

            case .waitingApproval:
                AmberApprovalPulsingDot(tint: tint, paused: reduceMotion)
                    .help("AI 待拍板 · 点击处理")

            case .interactiveIdle:
                if !isSelected && tab.splitContainer.anyCompletedUnreadTask {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(mint)
                        .help("后台任务已完成，等待输入")
                } else {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(tint)
                        .help("交互式 CLI 空闲等待输入")
                }

            case .interactiveTUI:
                Image(systemName: "apple.terminal")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(tint)

            case .idlePrompt:
                if !isSelected && tab.splitContainer.anyCompletedUnreadTask {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(mint)
                        .help("后台命令已执行完成")
                } else if !isSelected && tab.splitContainer.anyUnreadOutput {
                    Circle()
                        .fill(TerminalActivityPalette.skyBlue)
                        .frame(width: 6, height: 6)
                        .shadow(color: TerminalActivityPalette.skyBlue.opacity(0.45), radius: 2)
                        .help("后台终端有新输出")
                } else {
                    Circle()
                        .fill(isSelected ? mint.opacity(0.9) : secondary.opacity(0.40))
                        .frame(width: 5.5, height: 5.5)
                }

            case .abnormal:
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(tint)

            case .unstarted:
                Circle()
                    .strokeBorder(secondary.opacity(0.45), lineWidth: 1.2)
                    .frame(width: 6, height: 6)
            }
        }
    }

    private var tooltipText: String {
        let pane = tab.splitContainer.firstWaitingApprovalPane ?? displayPane
        var parts = [tooltipServerTitle, pane.tabActivitySubtitle]
        if !pane.remoteDirectory.isEmpty && !pane.tabActivitySubtitle.contains(pane.remoteDirectory) {
            parts.append(pane.remoteDirectory)
        }
        return parts.joined(separator: " · ")
    }
}

private struct AmberApprovalPulsingDot: View {
    let tint: Color
    let paused: Bool

    var body: some View {
        if paused {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(tint)
        } else {
            TimelineView(.periodic(from: .now, by: 0.7)) { context in
                let phase = Int(context.date.timeIntervalSinceReferenceDate / 0.7).isMultiple(of: 2)
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(tint)
                    .opacity(phase ? 1.0 : 0.52)
                    .scaleEffect(phase ? 1.04 : 0.92)
                    .animation(.easeInOut(duration: 0.55), value: phase)
            }
        }
    }
}
