import Foundation
import SwiftUI

/// Compact floating OSC 133 sticky command header anchored at top-leading when scrolled inside
/// a long command's output (adaptive width so it never overlaps top-trailing status capsules).
struct TerminalStickyCommandBannerSlot: View {
    let host: MacTerminalHostBinding
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let lineSeparator: Color

    var body: some View {
        if let banner = host.overlay.stickyCommandBanner {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    statusBadge(for: banner)
                    commandButton(for: banner, showDuration: true)
                    TerminalFloatingCapsuleButton(
                        title: "复制输出",
                        systemImage: "doc.on.doc",
                        primaryText: mint,
                        isDark: isDark,
                        accessibilityHintText: "复制当前命令完整输出",
                        action: host.copyStickyBannerCommandOutput
                    )
                    jumpButton
                }

                HStack(spacing: 4) {
                    statusBadge(for: banner)
                    commandButton(for: banner, showDuration: false)
                    Button(action: host.copyStickyBannerCommandOutput) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(mint)
                    }
                    .buttonStyle(WorkbenchPressableStyle(cornerRadius: 8, minWidth: 28, minHeight: 28))
                    .help("复制当前命令完整输出")
                    .accessibilityLabel("复制当前命令完整输出")
                    jumpButton
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 5)
            .padding(.vertical, 3)
            .modifier(TerminalFloatingGlassSurface(isDark: isDark, cornerRadius: 14))
        }
    }

    private func commandButton(for banner: TerminalStickyCommandBanner, showDuration: Bool) -> some View {
        Button(action: host.jumpToStickyBannerPrompt) {
            HStack(spacing: 5) {
                Text(banner.commandText)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if showDuration, let dur = banner.durationText {
                    Text("· \(dur)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(secondary)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
        }
        .buttonStyle(WorkbenchPressableStyle(cornerRadius: 8, minWidth: 28, minHeight: 28))
        .frame(maxWidth: 260, alignment: .leading)
        .help("点击跳转至此命令起始提示符行")
        .accessibilityLabel("跳转到命令 \(banner.commandText) 顶部")
    }

    private var jumpButton: some View {
        Button(action: host.jumpToStickyBannerPrompt) {
            Image(systemName: "arrow.up.to.line")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(secondary)
        }
        .buttonStyle(WorkbenchPressableStyle(cornerRadius: 8, minWidth: 28, minHeight: 28))
        .help("跳至命令顶部")
        .accessibilityLabel("跳至命令顶部")
    }

    @ViewBuilder
    private func statusBadge(for banner: TerminalStickyCommandBanner) -> some View {
        if banner.isRunning {
            Circle()
                .fill(TerminalActivityPalette.warmAmber)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
        } else if let exitCode = banner.exitCode, exitCode != 0 {
            HStack(spacing: 2) {
                Circle()
                    .fill(TerminalActivityPalette.coralRed)
                    .frame(width: 6, height: 6)
                Text("\(exitCode)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(TerminalActivityPalette.coralRed)
            }
            .accessibilityLabel("退出码 \(exitCode)")
        } else {
            Circle()
                .fill(mint)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
        }
    }
}

/// Compact floating safety capsule displayed whenever `⌥⌘I` Broadcast Input is active across splits.
struct TerminalBroadcastSafetySlot<Pane: TerminalSplitPane>: View {
    let splitContainer: TerminalSplitContainer<Pane>
    let isDark: Bool
    let primaryText: Color
    let lineSeparator: Color

    var body: some View {
        if splitContainer.isBroadcastInputEnabled && splitContainer.hasSplits {
            let tint = TerminalActivityPalette.broadcastAmber
            TerminalFloatingCapsuleStrip(
                symbol: "dot.radiowaves.left.and.right",
                tint: tint,
                text: "广播输入已开启 · 同步至 \(splitContainer.paneCount) 个分屏",
                primaryText: primaryText,
                isDark: isDark,
                surfaceTint: tint.opacity(0.45),
                fixedSingleLineHeight: 34
            ) {
                TerminalFloatingCapsuleButton(
                    title: "关闭广播",
                    systemImage: "xmark",
                    primaryText: primaryText,
                    isDark: isDark,
                    accessibilityHintText: "关闭广播输入 (⌥⌘I)"
                ) {
                    splitContainer.setBroadcastInputEnabled(false)
                }
            }
        }
    }
}

/// Compact floating non-modal action capsules for OSC 52 confirmation and 1-Click Localhost Forwarding.
struct TerminalInlineActionPromptsSlot: View {
    let session: SSHTerminalSession
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let lineSeparator: Color

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            MacTerminalOSC52PromptSlot(
                host: session.host,
                isDark: isDark,
                primaryText: primaryText,
                secondary: secondary,
                mint: mint,
                lineSeparator: lineSeparator
            )

            if let localhostReq = session.linkChrome.pendingLocalhostForward {
                HStack(spacing: 8) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(mint)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 1) {
                        Text("远端本地服务 :\(localhostReq.remotePort)")
                            .font(.system(size: 11.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(primaryText)
                            .lineLimit(1)
                        Text(localhostReq.displayURLText)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: 220, alignment: .leading)

                    HStack(spacing: 4) {
                        TerminalFloatingCapsuleButton(
                            title: "转发并打开",
                            systemImage: nil,
                            primaryText: primaryText,
                            isDark: isDark,
                            emphasis: .primary(mint),
                            accessibilityHintText: "一键转发并在浏览器打开"
                        ) {
                            session.confirmPendingLocalhostForward()
                        }

                        TerminalFloatingCapsuleButton(
                            title: "本机打开",
                            systemImage: nil,
                            primaryText: primaryText,
                            isDark: isDark
                        ) {
                            session.openPendingLocalhostDirectly()
                        }

                        TerminalFloatingCapsuleButton(
                            title: "取消",
                            systemImage: nil,
                            primaryText: secondary,
                            isDark: isDark
                        ) {
                            session.dismissPendingLocalhostForward()
                        }
                    }
                    .layoutPriority(1)
                }
                .padding(.leading, 11)
                .padding(.trailing, 6)
                .padding(.vertical, 5)
                .modifier(TerminalFloatingGlassSurface(isDark: isDark, cornerRadius: 14, tint: mint.opacity(0.28)))
            }
        }
    }
}
