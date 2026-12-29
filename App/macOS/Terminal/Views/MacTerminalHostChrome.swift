import SwiftUI

/// Compact floating Liquid Glass OSC 52 clipboard confirmation capsule shared by SSH and This Mac.
/// Lives in the top-trailing overlay stack so terminal canvas height never shifts, with every action
/// bound to the immutable `osc52.id` (TOCTOU protection) and adaptive 3-tier `ViewThatFits` stacking.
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
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    header(for: osc52)
                    HStack(spacing: 4) {
                        allowOnceButton(requestID: requestID)
                        alwaysAllowButton(requestID: requestID)
                        denyButton(requestID: requestID)
                    }
                    .layoutPriority(1)
                }

                VStack(alignment: .leading, spacing: 6) {
                    header(for: osc52)
                    HStack(spacing: 4) {
                        allowOnceButton(requestID: requestID)
                        alwaysAllowButton(requestID: requestID)
                        denyButton(requestID: requestID)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    header(for: osc52)
                    HStack(spacing: 4) {
                        allowOnceButton(requestID: requestID)
                        denyButton(requestID: requestID)
                    }
                    alwaysAllowButton(requestID: requestID)
                }
            }
            .id(requestID)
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

    private func allowOnceButton(requestID: UUID) -> some View {
        TerminalFloatingCapsuleButton(
            title: "写入剪贴板",
            systemImage: nil,
            primaryText: primaryText,
            isDark: isDark,
            emphasis: .primary(mint)
        ) {
            host.confirmPendingOSC52Clipboard(id: requestID, alwaysAllow: false)
        }
    }

    private func alwaysAllowButton(requestID: UUID) -> some View {
        TerminalFloatingCapsuleButton(
            title: "始终允许",
            systemImage: nil,
            primaryText: primaryText,
            isDark: isDark
        ) {
            host.confirmPendingOSC52Clipboard(id: requestID, alwaysAllow: true)
        }
    }

    private func denyButton(requestID: UUID) -> some View {
        TerminalFloatingCapsuleButton(
            title: "拒绝",
            systemImage: nil,
            primaryText: secondary,
            isDark: isDark
        ) {
            host.dismissPendingOSC52Clipboard(id: requestID)
        }
    }
}
