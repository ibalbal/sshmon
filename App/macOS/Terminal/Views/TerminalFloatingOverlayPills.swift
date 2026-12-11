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

    private var overlayState: SSHTerminalSession.ViewportOverlayState { session.overlayState }
    private var tabState: TerminalTabState { session.tabState }
    private var canvasState: SSHTerminalSession.CanvasViewState { session.canvasState }

    private var isDisconnectedAfterStart: Bool {
        !session.isDemo && canvasState.hasStarted && (tabState.status == .ended || tabState.status == .failed)
    }

    private var hasAnyVisiblePill: Bool {
        overlayState.isScrolledBack
            || isDisconnectedAfterStart
            || overlayState.copiedBannerVisible
            || overlayState.statusToastMessage != nil
            || session.recoveryNotice != nil
            || session.streamDenial != nil
            || session.discardedInputNotice != nil
    }

    var body: some View {
        Group {
            if hasAnyVisiblePill {
                VStack(alignment: .trailing, spacing: 8) {
                    connectionFeedback
                    HStack(spacing: 8) {
                        if let toast = overlayState.statusToastMessage {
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

                        if overlayState.copiedBannerVisible {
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

                        if isDisconnectedAfterStart && session.reconnectAction == .start {
                            Button {
                                focusPane()
                                session.reconnect()
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.clockwise")
                                    Text(tabState.status == .failed ? "连接已中断 · 点击重连" : "会话已结束 · 点击重连")
                                }
                                .font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .foregroundStyle(isDark ? Color.white : primaryText)
                                .background(mint.opacity(isDark ? 0.22 : 0.14), in: Capsule())
                                .overlay { Capsule().strokeBorder(mint.opacity(0.55), lineWidth: 0.75) }
                            }
                            .buttonStyle(.plain)
                            .help("重新连接终端")
                            .accessibilityLabel("重新连接终端")
                            .transition(.opacity)
                        }

                        if overlayState.isScrolledBack {
                            Button(action: session.returnToLatest) {
                                HStack(spacing: 7) {
                                    Image(systemName: "arrow.down")
                                    Text(overlayState.hasNewOutput ? "有新输出 · 返回最新" : "返回最新")
                                }
                                .font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .foregroundStyle(primaryText)
                                .background(pillBackground, in: Capsule())
                                .overlay { Capsule().strokeBorder(lineSeparator, lineWidth: 0.75) }
                            }
                            .buttonStyle(.plain)
                            .help("返回最新输出并恢复跟随")
                            .accessibilityLabel(overlayState.hasNewOutput ? "有新输出，返回最新" : "返回最新输出")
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
        } else if overlayState.isAutoReconnecting {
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
            if action == .reconnectNow { session.reconnect() }
        }
        .frame(maxWidth: 420)
    }
}
