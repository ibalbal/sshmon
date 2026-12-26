import Foundation
import SwiftUI

struct TerminalFloatingOverlayPills: View {
    let session: SSHTerminalSession
    let isDark: Bool
    let primaryText: Color
    let mint: Color
    let pillBackground: Color
    let lineSeparator: Color
    let reduceMotion: Bool
    let focusPane: () -> Void

    private var hostOverlay: MacTerminalOverlayState { session.host.overlay }
    private var tabState: TerminalTabState { session.tabState }
    private var canvasState: SSHTerminalSession.CanvasViewState { session.canvasState }

    private var isDisconnectedAfterStart: Bool {
        !session.isDemo && canvasState.hasStarted && (tabState.status == .ended || tabState.status == .failed)
    }

    private var hasAnyVisiblePill: Bool {
        isDisconnectedAfterStart
            || hostOverlay.copiedBannerVisible
            || hostOverlay.statusToastMessage != nil
            || session.recoveryNotice != nil
            || session.streamDenial != nil
            || session.discardedInputNotice != nil
    }

    var body: some View {
        let secondary = isDark ? Color(red: 0.68, green: 0.71, blue: 0.74) : Color(red: 0.35, green: 0.39, blue: 0.42)
        VStack(alignment: .trailing, spacing: 0) {
            TerminalViewportFitHUD(
                fit: session.viewportFit,
                isDark: isDark,
                primaryText: primaryText,
                secondary: secondary,
                lineSeparator: lineSeparator,
                reduceMotion: reduceMotion
            )
            .padding(.trailing, 16)
            .padding(.bottom, 6)

            feedbackPills
            JumpToLatestOverlay(hint: .init(count: session.core?.historyOutputCount)) {
                focusPane()
                session.returnToLatest()
            }
        }
    }

    private var feedbackPills: some View {
        Group {
            if hasAnyVisiblePill {
                VStack(alignment: .trailing, spacing: 8) {
                    connectionFeedback
                    HStack(spacing: 8) {
                        if let toast = hostOverlay.statusToastMessage {
                            HStack(spacing: 5.5) {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(mint)
                                Text(toast)
                                    .lineLimit(1)
                            }
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .foregroundStyle(primaryText.opacity(0.95))
                            .background(pillBackground, in: Capsule())
                            .overlay { Capsule().strokeBorder(mint.opacity(0.45), lineWidth: 0.75) }
                            .transition(.opacity)
                        }

                        if hostOverlay.copiedBannerVisible {
                            HStack(spacing: 5) {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .bold))
                                Text("已复制")
                            }
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .foregroundStyle(isDark ? Color.white : primaryText)
                            .background(mint.opacity(isDark ? 0.24 : 0.16), in: Capsule())
                            .overlay { Capsule().strokeBorder(mint.opacity(0.55), lineWidth: 0.75) }
                            .transition(.opacity)
                        }

                        if isDisconnectedAfterStart && LocalNetworkPermissionService.isLikelyLocalNetworkPermissionError(tabState.message) {
                            Button {
                                LocalNetworkPermissionService.shared.openLocalNetworkSettings()
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "network.badge.shield.half.filled")
                                    Text("打开本地网络设置…")
                                }
                                .font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .foregroundStyle(isDark ? Color.white : primaryText)
                                .background(Color.orange.opacity(isDark ? 0.24 : 0.15), in: Capsule())
                                .overlay { Capsule().strokeBorder(Color.orange.opacity(0.55), lineWidth: 0.75) }
                            }
                            .buttonStyle(.plain)
                            .help("在 macOS 系统设置中授予 SSH Mon「本地网络」访问权限")
                            .transition(.opacity)
                        }

                        if isDisconnectedAfterStart, let command = session.terminal.resumeCommand {
                            Button {
                                focusPane()
                                command.perform()
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.clockwise")
                                    Text(command.title)
                                }
                                .font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .foregroundStyle(isDark ? Color.white : primaryText)
                                .background(mint.opacity(isDark ? 0.22 : 0.14), in: Capsule())
                                .overlay { Capsule().strokeBorder(mint.opacity(0.55), lineWidth: 0.75) }
                            }
                            .buttonStyle(.plain)
                            .help(command.title)
                            .accessibilityLabel(command.title)
                            .transition(.opacity)
                        }

                    }
                }
                .padding(.trailing, 16)
                .padding(.bottom, 8)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: hasAnyVisiblePill)
    }

    @ViewBuilder
    private var connectionFeedback: some View {
        if let denial = session.streamDenial {
            AirTTYConnectionStatusView(
                state: .streamDenied(denial.reason ?? .notPermitted, .terminal),
                host: session.server.displayName, denialDetail: denial.detail
            )
            .frame(maxWidth: 420)
        } else if tabState.status == .daemonRestarting, let notice = session.recoveryNotice {
            reconnectBanner(notice)
        } else if session.isAutoReconnecting {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if let notice = session.recoveryNotice { reconnectBanner(notice) }
            }
        }
        if let notice = session.discardedInputNotice {
            AirTTYConnectionStatusView(state: notice, host: session.server.displayName)
                .frame(maxWidth: 420)
        }
    }

    private func reconnectBanner(_ state: AirTTYConnectionStatus) -> some View {
        AirTTYConnectionStatusView(state: state, host: session.server.displayName) { action in
            if action == .reconnectNow { session.retryTransport() }
        }
        .frame(maxWidth: 420)
    }
}
