import SSHMonCore
import SwiftUI

/// Compact, non-interactive floating HUD displaying the authoritative remote PTY dimensions
/// strictly when a writable session settles into `.constrained(_, reason: .differentGrid)`.
///
/// Design invariants:
/// - Never participates in `VStack` layout (zero terminal height change, zero resize feedback loop).
/// - Hidden during `.matched`, `.converging`, `.inactive`, and `.notResizable` (read-only observers
///   already surface remote dimensions inside their role bar).
/// - `.allowsHitTesting(false)` so terminal clicks, selection drags, and scrolling pass through.
/// - Opacity animation is scoped exclusively to this overlay pill.
struct TerminalViewportFitHUD: View {
    let fit: ViewportFit
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let lineSeparator: Color
    let reduceMotion: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    static func hudText(for fit: ViewportFit) -> String? {
        guard case .constrained(let remote, reason: .differentGrid) = fit else { return nil }
        return TerminalSessionStatusBanner.constrainedWritableBannerText(remoteSize: remote)
    }

    private var pillFill: Color {
        if reduceTransparency {
            return isDark ? Color(red: 0.14, green: 0.17, blue: 0.20) : Color(red: 0.93, green: 0.95, blue: 0.97)
        }
        return isDark ? Color(red: 0.13, green: 0.16, blue: 0.19).opacity(0.92) : Color(red: 0.95, green: 0.97, blue: 0.99).opacity(0.94)
    }

    var body: some View {
        let text = Self.hudText(for: fit)
        Group {
            if let text {
                HStack(spacing: 5) {
                    Image(systemName: "rectangle.arrowtriangle.2.inward")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(secondary)
                        .accessibilityHidden(true)
                    Text(text)
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(primaryText)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(pillFill, in: Capsule())
                .overlay { Capsule().strokeBorder(lineSeparator, lineWidth: 0.75) }
                .transition(.opacity)
                .accessibilityLabel(text)
            }
        }
        .allowsHitTesting(false)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: text)
    }
}
