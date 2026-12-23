import SwiftUI

// P2-07 prototype (fake data, not wired). Flow and contract mapping:
// docs/refactor/design/jump-to-latest/FLOW.md (contract P2-00 §5.3 "输入跟随").

enum JumpToLatestPlatformStyle: Sendable {
    case macOS
    case iPhone

    static var current: JumpToLatestPlatformStyle {
        #if os(macOS)
        .macOS
        #else
        .iPhone
        #endif
    }
}

/// The screens the prototype can show. Each one is a still that the snapshot export renders.
enum JumpToLatestScene: String, CaseIterable, Sendable {
    /// Reading history, nothing new below: a quiet icon-only button.
    case reading
    /// Reading history while output keeps arriving: the button carries the throttled count.
    case newOutput
    /// The button at the moment of touch-down / mouse-down.
    case pressed
    /// vim / less on the alternate screen: no history hint at all.
    case alternateScreen
    /// The "scroll to bottom on input" toggle in the existing terminal settings surface.
    case settings
}

/// What the floating button shows. Derived from the engine's scroll state only
/// (`TerminalScrollState` in P2-00 §5.3); the view holds no copy of the viewport.
enum JumpToLatestHint: Equatable, Sendable {
    case hidden
    /// Away from the bottom, no unseen output.
    case quiet
    /// Away from the bottom with unseen output; the label is already clamped (`999+`).
    case newLines(label: String)

    static let countCeiling = 999

    init(isUserScrolling: Bool, unseenLinesBelow: Int, isAlternateScreen: Bool) {
        if isAlternateScreen || !isUserScrolling {
            self = .hidden
        } else if unseenLinesBelow <= 0 {
            self = .quiet
        } else if unseenLinesBelow > Self.countCeiling {
            self = .newLines(label: "\(Self.countCeiling)+")
        } else {
            self = .newLines(label: "\(unseenLinesBelow)")
        }
    }

    var isVisible: Bool { self != .hidden }
}

/// Fake scroll state for one prototype screen.
struct JumpToLatestFixture: Equatable, Sendable {
    var isUserScrolling: Bool
    var unseenLinesBelow: Int
    var isAlternateScreen: Bool
    /// Where the overlay scroller thumb sits, 0 = oldest history, 1 = latest.
    var scrollerPosition: Double

    var hint: JumpToLatestHint {
        JumpToLatestHint(
            isUserScrolling: isUserScrolling,
            unseenLinesBelow: unseenLinesBelow,
            isAlternateScreen: isAlternateScreen
        )
    }

    static func initial(for scene: JumpToLatestScene) -> JumpToLatestFixture {
        switch scene {
        case .reading:
            JumpToLatestFixture(isUserScrolling: true, unseenLinesBelow: 0, isAlternateScreen: false, scrollerPosition: 0.62)
        case .newOutput, .pressed:
            JumpToLatestFixture(isUserScrolling: true, unseenLinesBelow: 128, isAlternateScreen: false, scrollerPosition: 0.48)
        case .alternateScreen:
            JumpToLatestFixture(isUserScrolling: true, unseenLinesBelow: 128, isAlternateScreen: true, scrollerPosition: 1)
        case .settings:
            JumpToLatestFixture(isUserScrolling: false, unseenLinesBelow: 0, isAlternateScreen: false, scrollerPosition: 1)
        }
    }

    /// Prototype stand-in for the Core's "jump to latest": viewport at the bottom, count cleared.
    mutating func jumpToLatest() {
        isUserScrolling = false
        unseenLinesBelow = 0
        scrollerPosition = 1
    }
}

struct JumpToLatestCopy {
    let locale: Locale

    func text(_ zhHans: String, _ en: String) -> String {
        locale.language.languageCode?.identifier == "zh" ? zhHans : en
    }

    var jumpToLatest: String { text("回到最新", "Jump to Latest") }
    func newLines(_ label: String) -> String { text("\(label) 行新输出", "\(label) New Lines") }
    var macShortcutHelp: String { text("回到最新（⌘End）", "Jump to Latest (⌘End)") }
    var scrollOnInputTitle: String { text("打字时回到底部", "Scroll to Bottom When Typing") }
    var scrollOnInputFootnote: String {
        text(
            "打字或粘贴时回到最新输出。关闭后，阅读历史时输入不会移动画面，用「回到最新」返回。",
            "Typing or pasting returns to the latest output. When off, input won’t move the view while you read history; use Jump to Latest to return."
        )
    }
    var settingsSectionTitle: String { text("显示与终端手感", "Display & Terminal Feel") }
    var appearanceTitle: String { text("外观主题", "Appearance") }
    var fontSizeTitle: String { text("终端字号", "Terminal Font Size") }
    var settingsTitle: String { text("设置", "Settings") }
    var terminalsBack: String { text("终端", "Terminals") }
}

enum JumpToLatestPalette {
    static func terminalBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.07, green: 0.09, blue: 0.12) : Color(red: 0.98, green: 0.98, blue: 0.97)
    }

    static func terminalText(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.86, green: 0.88, blue: 0.90) : Color(red: 0.13, green: 0.14, blue: 0.16)
    }

    static func terminalDim(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.60, green: 0.63, blue: 0.67) : Color(red: 0.36, green: 0.38, blue: 0.42)
    }

    static func terminalPrompt(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.51, green: 0.87, blue: 0.75) : Color(red: 0.05, green: 0.42, blue: 0.30)
    }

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

    static func scrollerThumb(_ scheme: ColorScheme) -> Color {
        (scheme == .dark ? Color.white : Color.black).opacity(0.32)
    }

    static func windowFill() -> Color {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color(uiColor: .systemGroupedBackground)
        #endif
    }

    static func groupedRowFill() -> Color {
        #if os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color(uiColor: .secondarySystemGroupedBackground)
        #endif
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

/// The motion spec's `fade.quick` (interaction-motion.md §2). The wired version uses the shared
/// `Motion` namespace; the prototype keeps the same value so stills and previews match.
enum JumpToLatestMotion {
    static let fadeQuick = Animation.easeOut(duration: 0.15)
}

enum JumpToLatestTerminalText {
    /// Two minutes of fake log, enough to fill a tall pane while reading history.
    static let history: [String] = minute + minute.map { $0.replacingOccurrences(of: "T09:41:", with: "T09:42:") }

    private static let minute: [String] = [
        "2026-12-23T09:41:02Z api   INFO  request id=7f3a path=/v2/sessions status=200 12ms",
        "2026-12-23T09:41:02Z api   INFO  request id=7f3b path=/v2/sessions status=200 9ms",
        "2026-12-23T09:41:03Z api   WARN  slow query table=checkpoints 812ms",
        "2026-12-23T09:41:03Z api   INFO  request id=7f3c path=/v2/route status=200 4ms",
        "2026-12-23T09:41:04Z sync  INFO  flushed 42 checkpoints (1.4 MB)",
        "2026-12-23T09:41:04Z api   INFO  request id=7f3d path=/v2/inbox status=200 7ms",
        "2026-12-23T09:41:05Z api   ERROR upstream reset peer=relay-tokyo retry=1",
        "2026-12-23T09:41:05Z api   INFO  reconnected peer=relay-tokyo 38ms",
        "2026-12-23T09:41:06Z api   INFO  request id=7f3e path=/v2/sessions status=200 11ms",
        "2026-12-23T09:41:06Z gc    INFO  pause 1.2ms heap=184MB",
        "2026-12-23T09:41:07Z api   INFO  request id=7f3f path=/v2/route status=200 5ms",
        "2026-12-23T09:41:07Z api   INFO  request id=7f40 path=/v2/sessions status=200 10ms",
        "2026-12-23T09:41:08Z sync  INFO  flushed 17 checkpoints (512 KB)",
        "2026-12-23T09:41:08Z api   INFO  request id=7f41 path=/v2/inbox status=200 6ms",
        "2026-12-23T09:41:09Z api   WARN  slow query table=sessions 640ms",
        "2026-12-23T09:41:09Z api   INFO  request id=7f42 path=/v2/route status=200 4ms",
        "2026-12-23T09:41:10Z api   INFO  request id=7f43 path=/v2/sessions status=200 12ms",
        "2026-12-23T09:41:10Z api   INFO  request id=7f44 path=/v2/sessions status=200 8ms",
        "2026-12-23T09:41:11Z gc    INFO  pause 0.9ms heap=181MB",
        "2026-12-23T09:41:11Z api   INFO  request id=7f45 path=/v2/inbox status=200 7ms",
        "2026-12-23T09:41:12Z api   INFO  request id=7f46 path=/v2/route status=200 5ms",
        "2026-12-23T09:41:12Z sync  INFO  flushed 8 checkpoints (256 KB)",
        "2026-12-23T09:41:13Z api   INFO  request id=7f47 path=/v2/sessions status=200 9ms",
        "2026-12-23T09:41:13Z api   INFO  request id=7f48 path=/v2/sessions status=200 10ms",
        "2026-12-23T09:41:14Z api   INFO  request id=7f49 path=/v2/route status=200 4ms",
        "2026-12-23T09:41:14Z api   INFO  request id=7f4a path=/v2/inbox status=200 6ms",
        "2026-12-23T09:41:15Z api   WARN  slow query table=checkpoints 702ms",
        "2026-12-23T09:41:15Z api   INFO  request id=7f4b path=/v2/sessions status=200 11ms",
    ]

    static let latest: [String] = [
        "2026-12-23T09:44:58Z api   INFO  request id=82c0 path=/v2/sessions status=200 8ms",
        "2026-12-23T09:44:59Z sync  INFO  flushed 3 checkpoints (96 KB)",
        "",
        "deploy@prod-db-2 ~/airtty-api $ ",
    ]

    static let vim: [String] = [
        "  1 package main",
        "  2 ",
        "  3 import (",
        "  4     \"context\"",
        "  5     \"log\"",
        "  6 )",
        "  7 ",
        "  8 func main() {",
        "  9     ctx := context.Background()",
        " 10     if err := run(ctx); err != nil {",
        " 11         log.Fatal(err)",
        " 12     }",
        " 13 }",
        "~",
        "~",
        "~",
        "~",
        "~",
        "~",
        "~",
    ]

    static let vimStatus = "main.go                                          10,9           All"
}
