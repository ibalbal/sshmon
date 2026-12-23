import SwiftUI

/// Opaque terminal canvas with fake output, an overlay scroller, and the floating button.
/// Terminal content never animates (interaction-motion.md §2); only the button fades.
struct JumpToLatestTerminalPane: View {
    let fixture: JumpToLatestFixture
    let platformStyle: JumpToLatestPlatformStyle
    /// Render the button frozen in its touch-down state (the `pressed` still).
    var showsPressedStill = false
    let jumpAction: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var fontSize: CGFloat { platformStyle == .macOS ? 12 : 11 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if fixture.isAlternateScreen {
                lines(JumpToLatestTerminalText.vim, dimmedPrefix: "~")
                Spacer(minLength: 0)
                Text(verbatim: JumpToLatestTerminalText.vimStatus)
                    .font(.system(size: fontSize, design: .monospaced))
                    .foregroundStyle(JumpToLatestPalette.terminalBackground(colorScheme))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(JumpToLatestPalette.terminalText(colorScheme))
            } else if fixture.isUserScrolling {
                lines(JumpToLatestTerminalText.history, dimmedPrefix: nil)
                Spacer(minLength: 0)
            } else {
                Spacer(minLength: 0)
                lines(Array(JumpToLatestTerminalText.history.suffix(40)) + JumpToLatestTerminalText.latest, dimmedPrefix: nil)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        // min 0 + max ∞ pins the canvas to the pane size; over-long lines run off the right edge.
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .background(JumpToLatestPalette.terminalBackground(colorScheme))
        .overlay(alignment: .trailing) { scroller }
        .overlay(alignment: .bottomTrailing) {
            if showsPressedStill {
                JumpToLatestCapsule(hint: fixture.hint, isPressed: true)
                    .padding(JumpToLatestMetrics.edgeInset)
                    .accessibilityHidden(true)
            } else {
                JumpToLatestOverlay(hint: fixture.hint, action: jumpAction)
            }
        }
    }

    private func lines(_ text: [String], dimmedPrefix: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(text.enumerated()), id: \.offset) { _, line in
                Text(verbatim: displayed(line))
                    .font(.system(size: fontSize, design: .monospaced))
                    .foregroundStyle(color(for: line, dimmedPrefix: dimmedPrefix))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// iPhone drops the date so a log line keeps its useful part inside ~55 columns.
    private func displayed(_ line: String) -> String {
        if line.isEmpty { return " " }
        guard platformStyle == .iPhone, line.hasPrefix("2026-12-23T") else { return line }
        return String(line.dropFirst("2026-12-23T".count))
    }

    private func color(for line: String, dimmedPrefix: String?) -> Color {
        if let dimmedPrefix, line.hasPrefix(dimmedPrefix) { return JumpToLatestPalette.terminalDim(colorScheme) }
        if line.contains("$ ") { return JumpToLatestPalette.terminalPrompt(colorScheme) }
        if line.contains(" WARN ") || line.contains(" ERROR ") { return JumpToLatestPalette.terminalText(colorScheme) }
        return JumpToLatestPalette.terminalDim(colorScheme)
    }

    /// Overlay scroller, shown only while reading history (it fades with the system scroller).
    @ViewBuilder
    private var scroller: some View {
        if fixture.isUserScrolling && !fixture.isAlternateScreen {
            GeometryReader { proxy in
                let thumb = max(28, proxy.size.height * 0.16)
                Capsule()
                    .fill(JumpToLatestPalette.scrollerThumb(colorScheme))
                    .frame(width: 5, height: thumb)
                    .offset(y: (proxy.size.height - thumb) * fixture.scrollerPosition)
            }
            .frame(width: 5)
            .padding(.vertical, 6)
            .padding(.trailing, 3)
            .accessibilityHidden(true)
        }
    }
}
