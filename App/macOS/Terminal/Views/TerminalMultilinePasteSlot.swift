import Foundation
import SwiftUI

/// Compact floating Liquid Glass confirmation capsule for multi-line terminal pastes.
/// Lives in the top-trailing overlay stack (zero terminal height shift, zero `SIGWINCH`),
/// with every action guaranteed a `>= 28×28pt` macOS hit target.
struct TerminalMultilinePasteSlot: View {
    let host: MacTerminalHostBinding
    let isDark: Bool
    let secondary: Color
    let mint: Color
    let lineSeparator: Color

    private var primaryText: Color {
        isDark ? Color.white.opacity(0.93) : Color(red: 0.12, green: 0.15, blue: 0.18)
    }

    var body: some View {
        if let pending = host.overlay.pendingMultilinePaste {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    header(for: pending)
                    HStack(spacing: 4) {
                        pasteButton
                        pasteAlwaysButton
                        cancelButton
                    }
                    .layoutPriority(1)
                }

                VStack(alignment: .leading, spacing: 6) {
                    header(for: pending)
                    HStack(spacing: 4) {
                        pasteButton
                        pasteAlwaysButton
                        cancelButton
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    header(for: pending)
                    HStack(spacing: 4) {
                        pasteButton
                        cancelButton
                    }
                    pasteAlwaysButton
                }
            }
            .padding(.leading, 11)
            .padding(.trailing, 6)
            .padding(.vertical, 5)
            .modifier(TerminalFloatingGlassSurface(isDark: isDark, cornerRadius: 14, tint: Color.orange.opacity(0.30)))
        }
    }

    private func header(for pending: PendingTerminalPaste) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.on.clipboard.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.orange)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text("确认粘贴 \(pending.lineCount) 行内容到终端？")
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(primaryText)
                    .lineLimit(1)
                if !pending.preview.isEmpty {
                    Text(pending.preview)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: 260, alignment: .leading)
        }
    }

    private var pasteButton: some View {
        TerminalFloatingCapsuleButton(
            title: "粘贴",
            systemImage: nil,
            primaryText: primaryText,
            isDark: isDark,
            emphasis: .primary(mint)
        ) {
            host.confirmPendingMultilinePaste()
        }
    }

    private var pasteAlwaysButton: some View {
        TerminalFloatingCapsuleButton(
            title: "粘贴且不再提示",
            systemImage: nil,
            primaryText: primaryText,
            isDark: isDark
        ) {
            host.confirmPendingMultilinePaste(disableFuturePrompts: true)
        }
    }

    private var cancelButton: some View {
        TerminalFloatingCapsuleButton(
            title: "取消",
            systemImage: nil,
            primaryText: secondary,
            isDark: isDark
        ) {
            host.cancelPendingMultilinePaste()
        }
    }
}
