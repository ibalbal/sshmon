import SwiftUI

/// Precision macOS HIG settings design tokens forwarded from the single canonical `AirTTYPalette`.
enum SettingsPalette {
    static let sidebar = AirTTYPalette.Surface.sidebar
    static let canvas = AirTTYPalette.Surface.canvas
    static let inspector = AirTTYPalette.Surface.inspector
    static let toolbar = AirTTYPalette.Surface.toolbar
    static let headerBar = AirTTYPalette.Surface.headerBar
    static let card = AirTTYPalette.Surface.card
    static let elevatedControl = AirTTYPalette.Surface.elevatedControl
    static let cardBorder = AirTTYPalette.Border.card
    static let subtleFill = AirTTYPalette.Surface.subtleFill
    static let field = AirTTYPalette.Surface.field
    static let fieldBorder = AirTTYPalette.Border.field
    static let segmentThumb = AirTTYPalette.Surface.segmentThumb
    static let selectedRow = AirTTYPalette.Surface.selectedRow
    static let selectedRowBorder = AirTTYPalette.Border.selectedRow
    static let hover = AirTTYPalette.Surface.hover
    static let selectedSidebar = AirTTYPalette.Surface.selectedSidebar
    static let divider = AirTTYPalette.Border.divider
    static let tertiaryText = AirTTYPalette.Ink.tertiary
    /// High-contrast ink on `MonitorColor.mint` (`11.33:1` dark, `6.55:1` light).
    static let onAccent = AirTTYPalette.Ink.onAccent
    /// High-contrast ink on `MonitorColor.coral` (`>= 6.7:1` dark, `5.65:1` light).
    static let onCoral = AirTTYPalette.Ink.onCoral
    /// High-contrast ink on `MonitorColor.copper` (`>= 8.5:1` dark, `5.89:1` light).
    static let onCopper = AirTTYPalette.Ink.onCopper
    /// High-contrast ink on `MonitorColor.blue` (`>= 8.2:1` dark, `5.88:1` light).
    static let onBlue = AirTTYPalette.Ink.onBlue
    /// Unified link-tier accent for `This Mac` (matches iOS `badgePurple`).
    static let tierLocalIndigo = AirTTYPalette.Signal.tierLocalIndigo
    /// Unified link-tier accent for `T2 SMLD` LAN link (`>= 4.86:1` light, `>= 9.18:1` dark).
    static let tier2Teal = AirTTYPalette.Signal.tier2Teal
}
