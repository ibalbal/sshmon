import SwiftUI

/// What the floating button shows. Derived from the engine's scroll state only
/// (`TerminalScrollState` in P2-00 §5.3); the view holds no copy of the viewport.
enum JumpToLatestHint: Equatable, Sendable {
    case hidden
    /// Away from the bottom, no unseen output.
    case quiet
    /// Away from the bottom with unseen output; the label is already clamped (`999+`).
    case newLines(label: String)

    static let countCeiling = 999

    init(count: Int?) {
        guard let count else { self = .hidden; return }
        if count == 0 {
            self = .quiet
        } else {
            self = .newLines(label: count > Self.countCeiling ? "\(Self.countCeiling)+" : String(count))
        }
    }

    var isVisible: Bool { self != .hidden }
}

struct JumpToLatestCopy {
    let locale: Locale

    func text(_ zhHans: String, _ en: String) -> String {
        locale.language.languageCode?.identifier == "zh" ? zhHans : en
    }

    var jumpToLatest: String { text("回到最新", "Jump to Latest") }
    func newLines(_ label: String) -> String { text("\(label) 行新输出", label == "1" ? "1 New Line" : "\(label) New Lines") }
    var macShortcutHelp: String { text("回到最新（⌘End）", "Jump to Latest (⌘End)") }
    var scrollOnInputTitle: String { text("打字时回到底部", "Scroll to Bottom When Typing") }
    var scrollOnInputFootnote: String {
        text(
            "打字或粘贴时回到最新输出。关闭后，阅读历史时输入不会移动画面，用「回到最新」返回。",
            "Typing or pasting returns to the latest output. When off, input won’t move the view while you read history; use Jump to Latest to return."
        )
    }
}

enum JumpToLatestPalette {
    /// Solid functional-layer surface: the button floats over arbitrary terminal glyphs,
    /// so it stays opaque instead of blurring text behind its own label.
    static func buttonFill(_ scheme: ColorScheme, pressed: Bool) -> Color {
        switch (scheme == .dark, pressed) {
        case (true, false): Color(red: 0.20, green: 0.21, blue: 0.23)
        case (true, true): Color(red: 0.29, green: 0.30, blue: 0.33)
        case (false, false): Color(red: 1.00, green: 1.00, blue: 1.00)
        case (false, true): Color(red: 0.89, green: 0.89, blue: 0.91)
        }
    }

    static func buttonText(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.96, green: 0.96, blue: 0.97) : Color(red: 0.11, green: 0.11, blue: 0.12)
    }

    static func buttonStroke(_ scheme: ColorScheme, increasedContrast: Bool) -> Color {
        let base: Color = scheme == .dark ? .white : .black
        return base.opacity(increasedContrast ? 0.55 : (scheme == .dark ? 0.16 : 0.12))
    }

}

enum JumpToLatestMetrics {
    #if os(macOS)
    /// macOS default control size (HIG: 28 × 28 pt).
    static let minTarget: CGFloat = 28
    static let edgeInset: CGFloat = 16
    #else
    /// iOS default hit target (HIG: 44 × 44 pt).
    static let minTarget: CGFloat = 44
    static let edgeInset: CGFloat = 12
    #endif
}

/// The floating "jump to latest" control. Visual state is a pure function of `hint` and
/// `isPressed`, so the button style and the pressed still share one drawing.
struct JumpToLatestCapsule: View {
    let hint: JumpToLatestHint
    let isPressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
    @State private var hovering = false
    #endif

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
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(JumpToLatestPalette.buttonText(colorScheme))
        .padding(.horizontal, isQuiet ? 0 : 14)
        .padding(.vertical, isQuiet ? 0 : 5)
        .frame(minWidth: JumpToLatestMetrics.minTarget, minHeight: JumpToLatestMetrics.minTarget)
        .background(JumpToLatestPalette.buttonFill(colorScheme, pressed: isPressed), in: Capsule())
        #if os(macOS)
        .overlay {
            Capsule().fill(colorScheme == .dark ? Color.white : Color.black)
                .opacity(hovering && !isPressed ? 0.06 : 0)
        }
        .onHover { hovering = $0 }
        #endif
        .overlay {
            Capsule().strokeBorder(
                JumpToLatestPalette.buttonStroke(colorScheme, increasedContrast: contrast == .increased),
                lineWidth: contrast == .increased ? 1.5 : 0.75
            )
        }
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.16), radius: isPressed ? 2 : 6, y: isPressed ? 1 : 2)
        .scaleEffect(isPressed && !reduceMotion ? 0.96 : 1, anchor: .center)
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
        ZStack(alignment: .bottomTrailing) {
            if hint.isVisible {
                JumpToLatestButton(hint: hint, action: action)
                    .padding(JumpToLatestMetrics.edgeInset)
                    .transition(.opacity)
            }
        }
        .allowsHitTesting(hint.isVisible)
        .accessibilityHidden(!hint.isVisible)
        .animation(TerminalMotion.fadeQuick, value: hint.isVisible)
    }
}
