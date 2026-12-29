import SwiftUI

/// Compact floating Liquid Glass OSC 52 clipboard confirmation capsule shared by SSH and This Mac.
/// Lives in the top-trailing overlay stack so terminal canvas height never shifts.
struct MacTerminalOSC52PromptSlot: View {
    let host: MacTerminalHostBinding
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let lineSeparator: Color

    var body: some View {
        if let osc52 = host.overlay.pendingOSC52Clipboard {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    header(for: osc52)
                    HStack(spacing: 4) {
                        allowOnceButton
                        alwaysAllowButton
                        denyButton
                    }
                    .layoutPriority(1)
                }

                VStack(alignment: .leading, spacing: 6) {
                    header(for: osc52)
                    HStack(spacing: 4) {
                        allowOnceButton
                        alwaysAllowButton
                        denyButton
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    header(for: osc52)
                    HStack(spacing: 4) {
                        allowOnceButton
                        denyButton
                    }
                    alwaysAllowButton
                }
            }
            .padding(.leading, 11)
            .padding(.trailing, 6)
            .padding(.vertical, 5)
            .modifier(TerminalFloatingGlassSurface(isDark: isDark, cornerRadius: 14))
        }
    }

    private func header(for osc52: PendingOSC52ClipboardRequest) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(mint)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text("远程请求写入剪贴板 (\(osc52.byteCount) B)")
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(primaryText)
                    .lineLimit(1)
                if !osc52.preview.isEmpty {
                    Text(osc52.preview)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: 240, alignment: .leading)
        }
    }

    private var allowOnceButton: some View {
        TerminalFloatingCapsuleButton(
            title: "写入剪贴板",
            systemImage: nil,
            primaryText: primaryText,
            isDark: isDark,
            emphasis: .primary(mint)
        ) {
            host.confirmPendingOSC52Clipboard(alwaysAllow: false)
        }
    }

    private var alwaysAllowButton: some View {
        TerminalFloatingCapsuleButton(
            title: "始终允许",
            systemImage: nil,
            primaryText: primaryText,
            isDark: isDark
        ) {
            host.confirmPendingOSC52Clipboard(alwaysAllow: true)
        }
    }

    private var denyButton: some View {
        TerminalFloatingCapsuleButton(
            title: "拒绝",
            systemImage: nil,
            primaryText: secondary,
            isDark: isDark
        ) {
            host.dismissPendingOSC52Clipboard()
        }
    }
}
