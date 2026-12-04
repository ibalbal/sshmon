import Foundation
import SwiftUI
import SSHMonCore

struct TerminalBottomStatusBar: View {
    let session: SSHTerminalSession
    var splitPaneCount: Int = 1
    var isBroadcastInputEnabled: Bool = false
    let hostState: HostState
    let monitorCollapsed: Bool
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let lineSeparator: Color
    let reduceMotion: Bool

    var body: some View {
        HStack(spacing: 8) {
            SSHLightningStatusIndicator(
                session: session,
                primaryText: primaryText,
                mint: mint,
                secondary: secondary,
                reduceMotion: reduceMotion
            )

            if let muxBadge = session.persistentSessionMode.shortBadge, !session.isPeerDirect {
                Text(muxBadge)
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(mint)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(mint.opacity(0.14), in: RoundedRectangle(cornerRadius: 3.5))
                    .help("持久化远程会话模式已启用（重连自动附着，免受 SIGHUP 中断）")
            }

            if monitorCollapsed {
                Spacer(minLength: 6)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    CollapsedMonitorTelemetryStrip(
                        hostState: hostState,
                        now: context.date,
                        isDark: isDark,
                        primaryText: primaryText,
                        secondary: secondary,
                        mint: mint,
                        lineSeparator: lineSeparator
                    )
                }
                .transition(.opacity)
            }

            Spacer(minLength: 6)

            HStack(spacing: 8) {
                TerminalActivityStatusPill(
                    tabState: session.tabState,
                    mint: mint,
                    secondary: secondary
                )

                if isBroadcastInputEnabled && splitPaneCount > 1 {
                    HStack(spacing: 3) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.system(size: 8.5, weight: .semibold))
                        Text("广播输入")
                    }
                    .foregroundStyle(TerminalActivityPalette.broadcastAmber)
                    .fixedSize(horizontal: true, vertical: false)
                }

                if splitPaneCount > 1 {
                    HStack(spacing: 3) {
                        Image(systemName: "rectangle.split.2x1")
                            .font(.system(size: 8.5, weight: .medium))
                        Text("\(splitPaneCount) 分屏")
                            .monospacedDigit()
                    }
                    .foregroundStyle(mint.opacity(0.9))
                    .fixedSize(horizontal: true, vertical: false)
                }

                TerminalScrollOffsetReadout(
                    overlayState: session.overlayState,
                    mint: mint
                )

                TerminalBottomDimensionsSlot(
                    canvasState: session.canvasState,
                    dimensionsState: session.dimensionsState
                )
            }
        }
        .font(.system(size: 10))
        .foregroundStyle(secondary)
        .padding(.horizontal, 14)
        .frame(height: 26)
        .overlay(alignment: .top) { lineSeparator.frame(height: 0.5) }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: monitorCollapsed)
    }
}

private struct TerminalActivityStatusPill: View {
    let tabState: TerminalTabState
    let mint: Color
    let secondary: Color

    var body: some View {
        let state = tabState.activityState
        let tint = state.accentTint(mint: mint)
        let suffix = SSHTerminalSession.TabActivityState.commandSuffix(for: tabState.activeCommand)

        switch state {
        case .runningCommand:
            HStack(spacing: 4) {
                Circle()
                    .fill(tint)
                    .frame(width: 5.5, height: 5.5)
                Text("运行中\(suffix)")
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: 190, alignment: .trailing)

        case .waitingApproval:
            HStack(spacing: 3.5) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(tint)
                Text("AI 待拍板\(suffix)")
                    .fontWeight(.medium)
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: 205, alignment: .trailing)

        case .interactiveIdle:
            HStack(spacing: 3.5) {
                Text("✦")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(tint)
                Text("待输入\(suffix)")
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: 190, alignment: .trailing)

        case .interactiveTUI:
            HStack(spacing: 4) {
                Image(systemName: "apple.terminal")
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(tint)
                Text("全屏交互\(suffix)")
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: 190, alignment: .trailing)

        case .idlePrompt:
            Text("空闲")
                .foregroundStyle(secondary)
                .fixedSize(horizontal: true, vertical: false)

        case .unstarted, .connecting, .abnormal:
            EmptyView()
        }
    }
}

private struct TerminalScrollOffsetReadout: View {
    let overlayState: SSHTerminalSession.ViewportOverlayState
    let mint: Color

    var body: some View {
        if overlayState.historyOffset > 0 {
            Text("历史 · 距最新 \(overlayState.historyOffset) 行")
                .foregroundStyle(mint)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

private struct TerminalBottomDimensionsSlot: View {
    let canvasState: SSHTerminalSession.CanvasViewState
    let dimensionsState: SSHTerminalSession.ViewportDimensionsState

    var body: some View {
        if canvasState.hasStarted {
            TerminalDimensionsReadout(dimensionsState: dimensionsState)
        }
    }
}
