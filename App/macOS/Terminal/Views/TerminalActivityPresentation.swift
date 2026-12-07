import Foundation
import SwiftUI

/// Single semantic presentation vocabulary shared by `TerminalBottomStatusBar`, `TerminalTabChip`, and Monitor surfaces.
/// Maps directly to adaptive WCAG AA signals in `AirTTYPalette.Signal` / `MonitorColor`.
enum TerminalActivityPalette {
    static var warmAmber: Color { MonitorColor.copper }
    static var skyBlue: Color { MonitorColor.blue }
    static var coralRed: Color { MonitorColor.coral }
    static var broadcastAmber: Color { MonitorColor.copper }
    static var tuiBlue: Color { MonitorColor.blue }
}

extension SSHTerminalSession.TabActivityState {
    /// Canonical accent color shared by the tab active underline, tab status glyph, and bottom-right status pill.
    func accentTint(mint: Color) -> Color {
        switch self {
        case .abnormal:
            return TerminalActivityPalette.coralRed
        case .connecting, .runningCommand, .waitingApproval:
            return TerminalActivityPalette.warmAmber
        case .interactiveIdle:
            return TerminalActivityPalette.skyBlue
        case .interactiveTUI:
            return TerminalActivityPalette.tuiBlue
        case .idlePrompt, .unstarted:
            return mint
        }
    }

    var isReadyForInput: Bool {
        self == .interactiveIdle || self == .idlePrompt || self == .waitingApproval
    }

    var isWaitingApproval: Bool {
        self == .waitingApproval
    }

    var showsActiveSpinner: Bool {
        self == .connecting || self == .runningCommand
    }

    /// Command suffix formatted consistently for bottom status bar pills.
    static func commandSuffix(for activeCommand: String) -> String {
        activeCommand.isEmpty ? "" : " · " + activeCommand
    }
}
