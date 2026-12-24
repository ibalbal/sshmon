import Foundation
import SwiftUI

/// Sticky OSC 133 command header rendered when scrolled inside a long command's output.
struct TerminalStickyCommandBannerSlot: View {
    let host: MacTerminalHostBinding
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let lineSeparator: Color

    var body: some View {
        if let banner = host.overlay.stickyCommandBanner {
            HStack(spacing: 7) {
                statusBadge(for: banner)

                Button(action: host.jumpToStickyBannerPrompt) {
                    HStack(spacing: 5) {
                        Text(banner.commandText)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(primaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if let dur = banner.durationText {
                            Text("· \(dur)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(secondary)
                                .fixedSize()
                        }
                    }
                }
                .buttonStyle(.plain)
                .help("点击跳转至此命令起始提示符行")

                Spacer(minLength: 6)

                Button(action: host.copyStickyBannerCommandOutput) {
                    Label("复制输出", systemImage: "doc.on.doc")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(mint)
                }
                .buttonStyle(.plain)
                .help("复制当前正在查看的命令完整输出")

                Button(action: host.jumpToStickyBannerPrompt) {
                    Image(systemName: "arrow.up.to.line")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(secondary)
                }
                .buttonStyle(.plain)
                .help("跳至命令顶部")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(
                (isDark ? Color(red: 0.11, green: 0.13, blue: 0.16).opacity(0.94) : Color(red: 0.94, green: 0.96, blue: 0.98).opacity(0.95))
            )
            .overlay(alignment: .bottom) {
                lineSeparator.frame(height: 0.65)
            }
        }
    }

    @ViewBuilder
    private func statusBadge(for banner: TerminalStickyCommandBanner) -> some View {
        if banner.isRunning {
            Circle()
                .fill(TerminalActivityPalette.warmAmber)
                .frame(width: 6, height: 6)
        } else if let exitCode = banner.exitCode, exitCode != 0 {
            HStack(spacing: 2) {
                Circle()
                    .fill(TerminalActivityPalette.coralRed)
                    .frame(width: 6, height: 6)
                Text("\(exitCode)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(TerminalActivityPalette.coralRed)
            }
        } else {
            Circle()
                .fill(mint)
                .frame(width: 6, height: 6)
        }
    }
}

/// Prominent safety banner displayed whenever `⌥⌘I` Broadcast Input is active across split panes.
struct TerminalBroadcastSafetySlot<Pane: TerminalSplitPane>: View {
    let splitContainer: TerminalSplitContainer<Pane>
    let isDark: Bool
    let primaryText: Color
    let lineSeparator: Color

    var body: some View {
        if splitContainer.isBroadcastInputEnabled && splitContainer.hasSplits {
            let tint = TerminalActivityPalette.broadcastAmber
            HStack(spacing: 8) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(tint)
                Text("广播输入已开启 · 键盘与粘贴将同步发送至全部 \(splitContainer.paneCount) 个分屏")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(primaryText)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Button("关闭广播 (⌥⌘I)") {
                    splitContainer.setBroadcastInputEnabled(false)
                }
                .buttonStyle(.bordered)
                .tint(tint)
                .controlSize(.mini)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5.5)
            .background(tint.opacity(isDark ? 0.16 : 0.11))
            .overlay(alignment: .bottom) {
                tint.opacity(0.45).frame(height: 0.75)
            }
        }
    }
}

/// Inline non-modal action bars for OSC 52 Toast Confirmation and 1-Click Localhost Port Forwarding.
struct TerminalInlineActionPromptsSlot: View {
    let session: SSHTerminalSession
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let lineSeparator: Color

    var body: some View {
        VStack(spacing: 0) {
            MacTerminalOSC52PromptSlot(
                host: session.host,
                isDark: isDark,
                primaryText: primaryText,
                secondary: secondary,
                mint: mint,
                lineSeparator: lineSeparator
            )

            if let localhostReq = session.overlayState.pendingLocalhostForward {
                HStack(spacing: 8) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(mint)
                    Text("远端本地服务 :\(localhostReq.remotePort)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(primaryText)
                        .fixedSize()
                    Text(localhostReq.displayURLText)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                    Button("一键转发并在浏览器打开") {
                        session.confirmPendingLocalhostForward()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(mint)
                    .controlSize(.mini)

                    Button("直接本机打开") {
                        session.openPendingLocalhostDirectly()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    Button("取消") {
                        session.dismissPendingLocalhostForward()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(mint.opacity(isDark ? 0.12 : 0.08))
                .overlay(alignment: .bottom) { lineSeparator.frame(height: 0.5) }
            }
        }
    }
}
