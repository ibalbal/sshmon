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

extension JumpToLatestHint {
    init(isUserScrolling: Bool, unseenLinesBelow: Int, isAlternateScreen: Bool) {
        self.init(count: isUserScrolling && !isAlternateScreen ? unseenLinesBelow : nil)
    }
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

extension JumpToLatestCopy {
    var settingsSectionTitle: String { text("显示与终端手感", "Display & Terminal Feel") }
    var appearanceTitle: String { text("外观主题", "Appearance") }
    var fontSizeTitle: String { text("终端字号", "Terminal Font Size") }
    var settingsTitle: String { text("设置", "Settings") }
    var terminalsBack: String { text("终端", "Terminals") }
}

extension JumpToLatestPalette {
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
