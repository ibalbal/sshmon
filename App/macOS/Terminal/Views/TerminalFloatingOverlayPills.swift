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
    let connect: () -> Void

    private var overlayState: SSHTerminalSession.ViewportOverlayState { session.overlayState }
    private var tabState: TerminalTabState { session.tabState }
    private var canvasState: SSHTerminalSession.CanvasViewState { session.canvasState }

    private var isDisconnectedAfterStart: Bool {
        !session.isDemo && canvasState.hasStarted && (tabState.status == .ended || tabState.status == .failed)
    }

    private var directFallbackNotice: String? {
        if case .fallback(let reason) = overlayState.directUpgradePhase {
            return reason
        }
        return nil
    }

    private var hasAnyVisiblePill: Bool {
        overlayState.isScrolledBack
            || isDisconnectedAfterStart
            || overlayState.copiedBannerVisible
            || overlayState.statusToastMessage != nil
            || overlayState.isAutoReconnecting
            || directFallbackNotice != nil
    }

    var body: some View {
        Group {
            if hasAnyVisiblePill {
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

                    if let fallbackNotice = directFallbackNotice {
                        HStack(spacing: 5.5) {
                            Image(systemName: "checkmark.shield")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(TerminalActivityPalette.warmAmber)
                            Text(fallbackNotice)
                                .lineLimit(1)
                        }
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .foregroundStyle(primaryText.opacity(0.92))
                        .background(pillBackground, in: Capsule())
                        .overlay { Capsule().strokeBorder(lineSeparator, lineWidth: 0.75) }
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

                    if overlayState.isAutoReconnecting {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("自动重连中 (\(max(1, overlayState.autoReconnectAttempt))/5)…")
                            Button("取消") {
                                session.cancelAutoReconnect()
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(mint)
                        }
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .foregroundStyle(primaryText)
                        .background(pillBackground, in: Capsule())
                        .overlay { Capsule().strokeBorder(lineSeparator, lineWidth: 0.75) }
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

                    if isDisconnectedAfterStart {
                        Button(action: connect) {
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
                        .help("立即重新连接 SSH 终端（或直接按回车键）")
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
                .padding(.trailing, 16)
                .padding(.bottom, 8)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: hasAnyVisiblePill)
    }
}
