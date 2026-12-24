import SwiftUI

/// OSC 52 confirmation shared by SSH and This Mac. Localhost forwarding stays on the SSH slot.
struct MacTerminalOSC52PromptSlot: View {
    let host: MacTerminalHostBinding
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let lineSeparator: Color

    var body: some View {
        if let osc52 = host.overlay.pendingOSC52Clipboard {
            HStack(spacing: 8) {
                Image(systemName: "doc.on.clipboard")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(mint)
                Text("远程请求写入剪贴板 (\(osc52.byteCount) B)：")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(primaryText)
                    .fixedSize()
                Text(osc52.preview)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 6)
                Button("写入剪贴板") {
                    host.confirmPendingOSC52Clipboard(alwaysAllow: false)
                }
                .buttonStyle(.borderedProminent)
                .tint(mint)
                .controlSize(.mini)

                Button("始终允许") {
                    host.confirmPendingOSC52Clipboard(alwaysAllow: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button("拒绝") {
                    host.dismissPendingOSC52Clipboard()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04))
            .overlay(alignment: .bottom) { lineSeparator.frame(height: 0.5) }
        }
    }
}

/// Paste, copy, toast, and sticky chrome for a This Mac pane.
///
/// Lives beside `WorkbenchLocalTerminalPane`, not inside it: that pane is wrapped in
/// `.equatable()` and only republishes when the session identity changes.
struct LocalTerminalHostChrome: View {
    let host: MacTerminalHostBinding
    let splitContainer: TerminalSplitContainer<LocalPTYSession>

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let primaryText = isDark ? Color.white.opacity(0.93) : Color(red: 0.12, green: 0.15, blue: 0.18)
        let secondary = isDark ? Color(red: 0.68, green: 0.71, blue: 0.74) : Color(red: 0.35, green: 0.39, blue: 0.42)
        let mint = MonitorColor.mint
        let lineSeparator = isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.10)
        VStack(spacing: 0) {
            TerminalBroadcastSafetySlot(
                splitContainer: splitContainer,
                isDark: isDark,
                primaryText: primaryText,
                lineSeparator: lineSeparator
            )
            TerminalMultilinePasteSlot(
                host: host,
                isDark: isDark,
                secondary: secondary,
                mint: mint,
                lineSeparator: lineSeparator
            )
            MacTerminalOSC52PromptSlot(
                host: host,
                isDark: isDark,
                primaryText: primaryText,
                secondary: secondary,
                mint: mint,
                lineSeparator: lineSeparator
            )
            TerminalStickyCommandBannerSlot(
                host: host,
                isDark: isDark,
                primaryText: primaryText,
                secondary: secondary,
                mint: mint,
                lineSeparator: lineSeparator
            )
            if host.overlay.statusToastMessage != nil || host.overlay.copiedBannerVisible {
                HStack(spacing: 8) {
                    if let toast = host.overlay.statusToastMessage {
                        Text(toast)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(primaryText)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    if host.overlay.copiedBannerVisible {
                        Label("已复制", systemImage: "checkmark")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(mint)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04))
                .overlay(alignment: .bottom) { lineSeparator.frame(height: 0.5) }
            }
        }
    }
}
