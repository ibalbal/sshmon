import SwiftUI

/// Compact inline icon action button for list rows (always visible, crisp hover feedback).
struct SettingsInlineIconButton: View {
    let symbol: String
    var tint: Color? = nil
    var active: Bool = false
    private let helpLabel: Text
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    init(
        symbol: String,
        tint: Color? = nil,
        active: Bool = false,
        help: LocalizedStringKey,
        action: @escaping () -> Void
    ) {
        self.symbol = symbol
        self.tint = tint
        self.active = active
        self.helpLabel = Text(help)
        self.action = action
    }

    @_disfavoredOverload
    init(
        symbol: String,
        tint: Color? = nil,
        active: Bool = false,
        help: String,
        action: @escaping () -> Void
    ) {
        self.symbol = symbol
        self.tint = tint
        self.active = active
        self.helpLabel = Text(LocalizedStringKey(help))
        self.action = action
    }

    init(
        symbol: String,
        tint: Color? = nil,
        active: Bool = false,
        verbatimHelp help: String,
        action: @escaping () -> Void
    ) {
        self.symbol = symbol
        self.tint = tint
        self.active = active
        self.helpLabel = Text(verbatim: help)
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                .foregroundStyle(
                    active
                        ? (tint ?? MonitorColor.mint)
                        : (hovered && enabled ? (tint ?? MonitorColor.text) : MonitorColor.secondary)
                )
                .frame(width: 26, height: 26)
                .background(
                    active
                        ? (tint ?? MonitorColor.mint).opacity(0.14)
                        : (hovered && enabled ? SettingsPalette.elevatedControl : SettingsPalette.subtleFill),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            active
                                ? (tint ?? MonitorColor.mint).opacity(0.32)
                                : (hovered && enabled ? SettingsPalette.fieldBorder : SettingsPalette.cardBorder),
                            lineWidth: 0.75
                        )
                }
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.42)
        .help(helpLabel)
        .accessibilityLabel(helpLabel)
        .onHover { hovered = enabled && $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.11), value: hovered)
    }
}
