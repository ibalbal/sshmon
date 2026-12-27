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
            let requestID = osc52.id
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
                    host.confirmPendingOSC52Clipboard(id: requestID, alwaysAllow: false)
                }
                .buttonStyle(.borderedProminent)
                .tint(mint)
                .controlSize(.mini)

                Button("始终允许") {
                    host.confirmPendingOSC52Clipboard(id: requestID, alwaysAllow: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button("拒绝") {
                    host.dismissPendingOSC52Clipboard(id: requestID)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(secondary)
            }
            .id(requestID)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04))
            .overlay(alignment: .bottom) { lineSeparator.frame(height: 0.5) }
        }
    }
}

/// Actionable top safety/confirmation bars for a This Mac pane (broadcast safety, multiline paste,
/// and OSC 52 confirmation). Transient non-layout-shifting chrome (sticky command banner, copy/toast
/// pills, constrained size HUD) lives in canvas overlays so terminal height never oscillates.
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
        }
    }
}
