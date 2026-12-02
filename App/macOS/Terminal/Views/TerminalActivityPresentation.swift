import Foundation
import SwiftUI

/// Single semantic presentation vocabulary shared by `TerminalBottomStatusBar`, `TerminalTabChip`, and Monitor surfaces.
/// All surfaces project from the exact same `SSHTerminalSession.TabActivityState` single source of truth.
enum TerminalActivityPalette {
    static let warmAmber = Color(red: 0.98, green: 0.62, blue: 0.22)
    static let skyBlue = Color(red: 0.33, green: 0.68, blue: 0.98)
    static let coralRed = Color(red: 0.95, green: 0.37, blue: 0.37)
    static let broadcastAmber = Color(red: 0.98, green: 0.54, blue: 0.18)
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
