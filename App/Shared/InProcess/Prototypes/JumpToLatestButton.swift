import SwiftUI

/// The floating "jump to latest" control. Visual state is a pure function of `hint` and
/// `isPressed`, so the button style and the pressed still share one drawing.
struct JumpToLatestCapsule: View {
    let hint: JumpToLatestHint
    let isPressed: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.locale) private var locale

    private var copy: JumpToLatestCopy { .init(locale: locale) }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.down")
                .airttyConnectionPromptFont(.subheadline, weight: .semibold)
                .accessibilityHidden(true)
            if case let .newLines(label) = hint {
                Text(verbatim: copy.newLines(label))
                    .airttyConnectionPromptFont(.subheadline, weight: .semibold)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .foregroundStyle(JumpToLatestPalette.buttonText(colorScheme))
        .padding(.horizontal, isQuiet ? 0 : 14)
        .frame(minWidth: JumpToLatestMetrics.minTarget, minHeight: JumpToLatestMetrics.minTarget)
        .background(JumpToLatestPalette.buttonFill(colorScheme, pressed: isPressed), in: Capsule())
        .overlay {
            Capsule().strokeBorder(
                JumpToLatestPalette.buttonStroke(colorScheme, increasedContrast: contrast == .increased),
                lineWidth: contrast == .increased ? 1.5 : 0.75
            )
        }
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.16), radius: isPressed ? 2 : 6, y: isPressed ? 1 : 2)
        .scaleEffect(isPressed ? 0.96 : 1, anchor: .center)
        .contentShape(Capsule())
    }

    private var isQuiet: Bool { hint == .quiet }
}

/// Press feedback lands on the touch-down frame with no animation; the action commits on release
/// (system `Button` semantics: drag out cancels, drag back re-arms).
struct JumpToLatestButtonStyle: ButtonStyle {
    let hint: JumpToLatestHint

    func makeBody(configuration: Configuration) -> some View {
        JumpToLatestCapsule(hint: hint, isPressed: configuration.isPressed)
            .transaction { $0.animation = nil }
    }
}

struct JumpToLatestButton: View {
    let hint: JumpToLatestHint
    let action: () -> Void

    @Environment(\.locale) private var locale

    private var copy: JumpToLatestCopy { .init(locale: locale) }

    var body: some View {
        Button(action: action) {
            Text(verbatim: copy.jumpToLatest)
        }
        .buttonStyle(JumpToLatestButtonStyle(hint: hint))
        #if os(macOS)
        .help(copy.macShortcutHelp)
        #endif
        .accessibilityLabel(Text(verbatim: copy.jumpToLatest))
        .accessibilityValue(Text(verbatim: accessibilityValue))
        .accessibilityAddTraits(.updatesFrequently)
    }

    private var accessibilityValue: String {
        if case let .newLines(label) = hint { copy.newLines(label) } else { "" }
    }
}

/// The pane hosts this in `.overlay(alignment: .bottomTrailing)`. Its only animation is
/// `fade.quick` on show / hide. SwiftUI animates from the presented opacity, so a show that
/// arrives mid-hide (or the reverse) turns around in place instead of restarting, and the
/// button never blocks input while it fades. Opacity only, so reduced motion keeps it as is.
struct JumpToLatestOverlay: View {
    let hint: JumpToLatestHint
    let action: () -> Void

    var body: some View {
        Group {
            if hint.isVisible {
                JumpToLatestButton(hint: hint, action: action)
                    .padding(JumpToLatestMetrics.edgeInset)
                    .transition(.opacity)
            }
        }
        .animation(JumpToLatestMotion.fadeQuick, value: hint.isVisible)
    }
}
