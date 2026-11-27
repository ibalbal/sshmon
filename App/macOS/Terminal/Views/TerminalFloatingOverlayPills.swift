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

    private var isDisconnectedAfterStart: Bool {
        !session.isDemo && session.hasStarted && (session.status == .ended || session.status == .failed)
    }

    private var directFallbackNotice: String? {
        if case .fallback(let reason) = session.directUpgradePhase {
            return reason
        }
        return nil
    }

    var body: some View {
        HStack(spacing: 8) {
            if let fallbackNotice = directFallbackNotice {
                HStack(spacing: 5.5) {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color(red: 0.98, green: 0.62, blue: 0.22))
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

            if session.copiedBannerVisible {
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

            if session.isAutoReconnecting {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("自动重连中 (\(max(1, session.autoReconnectAttempt))/5)…")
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

            if isDisconnectedAfterStart && LocalNetworkPermissionService.isLikelyLocalNetworkPermissionError(session.message) {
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
                        Text(session.status == .failed ? "连接已中断 · 点击重连" : "会话已结束 · 点击重连")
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

            if session.historyOffset > 0 {
                Button(action: session.returnToLatest) {
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.down")
                        Text(session.hasNewOutput ? "有新输出 · 返回最新" : "返回最新")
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
                .accessibilityLabel(session.hasNewOutput ? "有新输出，返回最新" : "返回最新输出")
                .transition(.opacity)
            }
        }
        .padding(.trailing, 16)
        .padding(.bottom, 8)
        .animation(
            reduceMotion ? nil : .easeOut(duration: 0.16),
            value: session.historyOffset > 0 || isDisconnectedAfterStart || session.copiedBannerVisible || session.isAutoReconnecting || directFallbackNotice != nil
        )
    }
}
