import AppKit
import Foundation
import SSHMonCore
import SwiftTerm

/// Single-owner translator from `TerminalAppearanceStore` + per-session temporary zoom +
/// macOS dark mode + system accessibility preferences to `MacTerminalAppearanceInput`,
/// applied uniformly to `SSHShellView` (used by both `SSHTerminalSession` and `LocalPTYSession`).
@MainActor
enum MacTerminalConfigurationSync {
    static func currentSystemAccessibility() -> TerminalAccessibilityPreferences {
        let ws = NSWorkspace.shared
        return TerminalAccessibilityPreferences(
            increasedContrast: ws.accessibilityDisplayShouldIncreaseContrast,
            reduceMotion: ws.accessibilityDisplayShouldReduceMotion,
            reduceTransparency: ws.accessibilityDisplayShouldReduceTransparency,
            prefersNonBlinkingCursor: ws.accessibilityDisplayShouldReduceMotion,
            differentiateWithoutColor: ws.accessibilityDisplayShouldDifferentiateWithoutColor
        )
    }

    static func makeAppearanceInput(
        store: TerminalAppearanceStore,
        temporaryFontSizeDelta: CGFloat,
        isDarkAppearance: Bool,
        accessibility: TerminalAccessibilityPreferences? = nil
    ) -> MacTerminalAppearanceInput {
        MacTerminalAppearanceInput(
            store: store,
            temporaryFontSizeDelta: Double(temporaryFontSizeDelta),
            isDarkAppearance: isDarkAppearance,
            accessibility: accessibility ?? currentSystemAccessibility()
        )
    }

    static func apply(
        to shellView: SSHShellView,
        store: TerminalAppearanceStore,
        temporaryFontSizeDelta: CGFloat,
        isDarkAppearance: Bool,
        accessibility: TerminalAccessibilityPreferences? = nil,
        forceLayout: Bool = false
    ) {
        let input = makeAppearanceInput(
            store: store,
            temporaryFontSizeDelta: temporaryFontSizeDelta,
            isDarkAppearance: isDarkAppearance,
            accessibility: accessibility
        )
        shellView.visualBellEnabled = store.visualBell
        shellView.applyAppearanceInput(input, forceLayout: forceLayout)
    }
}
