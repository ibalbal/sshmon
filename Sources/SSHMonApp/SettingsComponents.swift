import AppKit
import SwiftUI

/// Precision macOS HIG settings design system: elevated vibrancy sidebar, recessed canvas,
/// contextual inspector surface, inset continuous-corner grouped cards, and calibrated semantic accents.
enum SettingsPalette {
    static let sidebar = adaptive(
        dark: NSColor(srgbRed: 0.105, green: 0.116, blue: 0.134, alpha: 1),
        light: NSColor(srgbRed: 0.935, green: 0.942, blue: 0.955, alpha: 1)
    )
    static let canvas = adaptive(
        dark: NSColor(srgbRed: 0.078, green: 0.086, blue: 0.100, alpha: 1),
        light: NSColor(srgbRed: 0.968, green: 0.972, blue: 0.980, alpha: 1)
    )
    static let inspector = adaptive(
        dark: NSColor(srgbRed: 0.092, green: 0.102, blue: 0.118, alpha: 1),
        light: NSColor(srgbRed: 0.948, green: 0.954, blue: 0.966, alpha: 1)
    )
    static let toolbar = adaptive(
        dark: NSColor(srgbRed: 0.088, green: 0.098, blue: 0.114, alpha: 1),
        light: NSColor(srgbRed: 0.968, green: 0.972, blue: 0.980, alpha: 1)
    )
    static let headerBar = toolbar
    static let card = adaptive(
        dark: NSColor(srgbRed: 0.112, green: 0.124, blue: 0.144, alpha: 1),
        light: NSColor.white
    )
    static let elevatedControl = adaptive(
        dark: NSColor(srgbRed: 0.155, green: 0.170, blue: 0.196, alpha: 1),
        light: NSColor.white
    )
    static let cardBorder = adaptive(
        dark: NSColor.white.withAlphaComponent(0.075),
        light: NSColor.black.withAlphaComponent(0.075)
    )
    static let subtleFill = adaptive(
        dark: NSColor.white.withAlphaComponent(0.045),
        light: NSColor.black.withAlphaComponent(0.038)
    )
    static let field = adaptive(
        dark: NSColor(srgbRed: 0.074, green: 0.082, blue: 0.096, alpha: 1),
        light: NSColor(srgbRed: 0.948, green: 0.954, blue: 0.966, alpha: 1)
    )
    static let fieldBorder = adaptive(
        dark: NSColor.white.withAlphaComponent(0.11),
        light: NSColor.black.withAlphaComponent(0.11)
    )
    static let segmentThumb = adaptive(
        dark: NSColor(srgbRed: 0.172, green: 0.190, blue: 0.220, alpha: 1),
        light: NSColor.white
    )
    static let selectedRow = adaptive(
        dark: NSColor.white.withAlphaComponent(0.06),
        light: NSColor.black.withAlphaComponent(0.045)
    )
    static let selectedRowBorder = Color.clear
    static let hover = adaptive(
        dark: NSColor.white.withAlphaComponent(0.05),
        light: NSColor.black.withAlphaComponent(0.038)
    )
    static let selectedSidebar = adaptive(
        dark: NSColor.white.withAlphaComponent(0.075),
        light: NSColor.black.withAlphaComponent(0.065)
    )
    static let divider = adaptive(
        dark: NSColor.white.withAlphaComponent(0.06),
        light: NSColor.black.withAlphaComponent(0.065)
    )
    static let tertiaryText = adaptive(
        dark: NSColor(srgbRed: 0.40, green: 0.45, blue: 0.52, alpha: 1),
        light: NSColor(srgbRed: 0.52, green: 0.56, blue: 0.62, alpha: 1)
    )
    static let onAccent = adaptive(
        dark: NSColor(srgbRed: 0.04, green: 0.11, blue: 0.07, alpha: 1),
        light: NSColor.white
    )

    private static func adaptive(dark: NSColor, light: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
}

enum SettingsMetrics {
    static let sidebarWidth: CGFloat = 192
    static let inspectorWidth: CGFloat = 360
    static let toolbarHeight: CGFloat = 44
    static let compactRowHeight: CGFloat = 36
    static let maxContentWidth: CGFloat = 680
    static let pageHorizontalPadding: CGFloat = 24
    static let fieldHeight: CGFloat = 28
    static let fieldRadius: CGFloat = 6.5
    static let cardRadius: CGFloat = 11
    static let controlWidth: CGFloat = 200
}

/// Coaxial 44pt unified toolbar bar aligned with macOS traffic lights.
struct SettingsUnifiedToolbar<Center: View, Trailing: View>: View {
    let title: String
    @ViewBuilder var center: Center
    @ViewBuilder var trailing: Trailing

    init(
        title: String,
        @ViewBuilder center: () -> Center = { EmptyView() },
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.center = center()
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(MonitorColor.text)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.trailing, 6)

            center

            Spacer(minLength: 8)

            trailing
        }
        .padding(.horizontal, 16)
        .frame(height: SettingsMetrics.toolbarHeight)
        .frame(maxWidth: .infinity)
        .background(SettingsPalette.toolbar)
        .overlay(alignment: .bottom) {
            Rectangle().fill(SettingsPalette.divider).frame(height: 1)
        }
    }
}

/// Precision recessed segmented bar with elevated thumb pill, keyboard focus, and Reduce Motion support.
struct SettingsSegmentedBar<Value: Hashable>: View {
    let options: [(label: String, value: Value)]
    @Binding var selection: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(options: [(label: String, value: Value)], selection: Binding<Value>) {
        self.options = options
        self._selection = selection
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.element.value) { _, option in
                SettingsSegmentItem(
                    label: option.label,
                    isSelected: selection == option.value,
                    reduceMotion: reduceMotion
                ) {
                    if reduceMotion {
                        selection = option.value
                    } else {
                        withAnimation(.easeOut(duration: 0.14)) {
                            selection = option.value
                        }
                    }
                }
            }
        }
        .padding(2.5)
        .frame(height: SettingsMetrics.fieldHeight)
        .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
        }
    }
}

private struct SettingsSegmentItem: View {
    let label: String
    let isSelected: Bool
    let reduceMotion: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? MonitorColor.text : (hovered ? MonitorColor.text.opacity(0.88) : MonitorColor.secondary))
                .lineLimit(1)
                .minimumScaleFactor(0.9)
                .padding(.horizontal, 5)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(SettingsPalette.segmentThumb)
                            .shadow(color: .black.opacity(0.10), radius: 1.5, y: 0.5)
                            .overlay {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(SettingsPalette.fieldBorder, lineWidth: 0.75)
                            }
                    } else if hovered && enabled {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(SettingsPalette.hover)
                    }
                }
                .overlay {
                    if focused {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(MonitorColor.mint, lineWidth: 1.5)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .focused($focused)
        .opacity(enabled ? 1 : 0.5)
        .onHover { hovered = enabled && $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Clickable capsule filter pill with optional semantic status dot.
struct SettingsFilterChip: View {
    let title: String
    let active: Bool
    var dotColor: Color? = nil
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @FocusState private var focused: Bool

    init(title: String, active: Bool, dotColor: Color? = nil, action: @escaping () -> Void) {
        self.title = title
        self.active = active
        self.dotColor = dotColor
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5.5) {
                if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                }
                Text(title)
                    .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                    .foregroundStyle(active ? MonitorColor.text : MonitorColor.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(
                active ? SettingsPalette.segmentThumb : (hovered && enabled ? SettingsPalette.hover : SettingsPalette.subtleFill.opacity(0.65)),
                in: Capsule()
            )
            .overlay {
                Capsule()
                    .strokeBorder(
                        focused ? MonitorColor.mint : (active ? SettingsPalette.fieldBorder : SettingsPalette.divider),
                        lineWidth: focused ? 1.5 : 1
                    )
            }
            .shadow(color: .black.opacity(active ? 0.08 : 0), radius: 1, y: 0.5)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .fixedSize()
        .opacity(enabled ? 1 : 0.5)
        .onHover { hovered = enabled && $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: active)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// Compact 26 × 25 pt inline rounded-rect icon action button.
struct SettingsIconActionButton: View {
    let symbol: String
    let helpText: String
    var active: Bool = false
    var tint: Color = MonitorColor.mint
    var disabled: Bool = false
    let action: () -> Void

    init(
        symbol: String,
        helpText: String,
        active: Bool = false,
        tint: Color = MonitorColor.mint,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.symbol = symbol
        self.helpText = helpText
        self.active = active
        self.tint = tint
        self.disabled = disabled
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                .frame(width: 26, height: 25)
        }
        .buttonStyle(SettingsIconActionButtonStyle(active: active, tint: tint))
        .disabled(disabled)
        .help(helpText)
        .accessibilityLabel(helpText)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private struct SettingsIconActionButtonStyle: ButtonStyle {
    let active: Bool
    let tint: Color
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @FocusState private var focused: Bool

    func makeBody(configuration: Configuration) -> some View {
        let fill: Color = if active {
            tint.opacity(configuration.isPressed ? 0.24 : (hovered && enabled ? 0.19 : 0.14))
        } else if configuration.isPressed {
            SettingsPalette.hover.opacity(1.5)
        } else if hovered && enabled {
            SettingsPalette.hover
        } else {
            SettingsPalette.subtleFill
        }

        let border: Color = if focused {
            MonitorColor.mint
        } else if active {
            tint.opacity(0.38)
        } else if hovered && enabled {
            SettingsPalette.fieldBorder
        } else {
            SettingsPalette.cardBorder
        }

        return configuration.label
            .foregroundStyle(active ? tint : (hovered && enabled ? MonitorColor.text : MonitorColor.secondary))
            .background(fill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(border, lineWidth: focused ? 1.5 : 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .focused($focused)
            .opacity(enabled ? 1 : 0.42)
            .onHover { hovered = enabled && $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

/// Compact Apple HIG inset grouped card for contextual inspectors and dense preference panes.
struct SettingsInspectorGroup<Content: View>: View {
    let title: String?
    let badge: String?
    @ViewBuilder var content: Content

    init(_ title: String? = nil, badge: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.badge = badge
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if (title != nil && !(title?.isEmpty ?? true)) || (badge != nil && !(badge?.isEmpty ?? true)) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let title, !title.isEmpty {
                        Text(title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(MonitorColor.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if let badge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(MonitorColor.secondary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 2)
            }

            VStack(alignment: .leading, spacing: 5) {
                content
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 9.5, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                    .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Compact inline label-left / control-right row (`minHeight: 36`) for inspector groups.
struct SettingsInspectorRow<Control: View>: View {
    let label: String
    let subtitle: String?
    @ViewBuilder var control: Control

    init(_ label: String, subtitle: String? = nil, @ViewBuilder control: () -> Control) {
        self.label = label
        self.subtitle = subtitle
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            if let subtitle, !subtitle.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label)
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineSpacing(1)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                control
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                Text(label)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 84, alignment: .leading)

                Spacer(minLength: 6)

                control
            }
        }
        .frame(minHeight: SettingsMetrics.compactRowHeight)
    }
}

/// Inline 42pt-wide tabular monospace telemetry cell (`C 24%` + 3pt mini capsule bar).
struct SettingsMiniMetricBar: View {
    let label: String
    let percent: Double?
    var warning: Bool = false
    var accent: Color = MonitorColor.mint

    init(label: String, percent: Double?, warning: Bool = false, accent: Color = MonitorColor.mint) {
        self.label = label
        self.percent = percent
        self.warning = warning
        self.accent = accent
    }

    private var barColor: Color {
        warning ? MonitorColor.copper : accent
    }

    var body: some View {
        let clamped = percent.map { min(100, max(0, $0)) }
        VStack(alignment: .leading, spacing: 3.5) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(label)
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(warning ? MonitorColor.copper : MonitorColor.secondary)
                Spacer(minLength: 1)
                if let clamped {
                    Text("\(Int(clamped.rounded()))%")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(warning ? MonitorColor.copper : MonitorColor.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                } else {
                    Text("—")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary.opacity(0.65))
                        .lineLimit(1)
                }
            }

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(MonitorColor.secondary.opacity(0.16))
                    .frame(width: 42, height: 3)

                if let clamped, clamped > 0 {
                    Capsule()
                        .fill(barColor)
                        .frame(width: max(3, 42 * (clamped / 100.0)), height: 3)
                }
            }
        }
        .frame(width: 42)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) \(clamped.map { "\(Int($0.rounded()))%" } ?? "无数据")")
    }
}

/// Calm monochrome SF Symbol glyph (removes colorful app-store badge boxes).
struct SettingsNavIcon: View {
    let symbol: String
    var tint: Color = MonitorColor.secondary
    var active: Bool = false
    var size: CGFloat = 18

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: min(14, max(12, size * 0.62)), weight: active ? .semibold : .regular))
            .foregroundStyle(active ? MonitorColor.text : MonitorColor.secondary)
            .frame(width: max(18, size * 0.85), height: max(18, size * 0.85))
            .accessibilityHidden(true)
    }
}

struct SettingsSidebarSectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    init(_ title: String, @ViewBuilder trailing: () -> Trailing = { EmptyView() }) {
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(MonitorColor.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            trailing
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 5)
    }
}

struct SettingsPageHeader<Accessory: View, Navigation: View>: View {
    var eyebrow: String? = nil
    let title: String
    let subtitle: String
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var navigation: Navigation

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    if let eyebrow, !eyebrow.isEmpty {
                        Text(eyebrow)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(MonitorColor.secondary)
                    }
                    Text(title)
                        .font(.system(size: 18, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(title)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(MonitorColor.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                accessory
            }
            navigation
        }
        .padding(.horizontal, 24)
        .padding(.top, 18)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPalette.headerBar)
        .overlay(alignment: .bottom) {
            Rectangle().fill(SettingsPalette.divider).frame(height: 1)
        }
    }
}

/// Apple System Settings inset grouped card container.
struct SettingsSection<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    var badge: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2.5) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(MonitorColor.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                if let badge, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(SettingsPalette.subtleFill, in: Capsule())
                        .fixedSize()
                }
            }
            .padding(.horizontal, 2)

            VStack(alignment: .leading, spacing: 11) {
                content
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                    .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SettingsCardDivider: View {
    var body: some View {
        Rectangle()
            .fill(SettingsPalette.divider)
            .frame(height: 1)
    }
}

struct SettingsRow<Control: View>: View {
    let title: String
    var subtitle: String? = nil
    var icon: String? = nil
    @ViewBuilder var control: Control

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                    .frame(width: 16)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(MonitorColor.text)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineSpacing(1.2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            control.fixedSize(horizontal: true, vertical: false)
        }
        .frame(minHeight: 28)
    }
}

struct SettingsField<Content: View>: View {
    let title: String
    var hint: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                if let hint {
                    Text(hint)
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SettingsInputBorder: ViewModifier {
    var focused = false
    var invalid = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .font(.system(size: 12.5))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .frame(minHeight: SettingsMetrics.fieldHeight)
            .background(
                SettingsPalette.field.opacity(enabled ? 1 : 0.55),
                in: RoundedRectangle(cornerRadius: SettingsMetrics.fieldRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: SettingsMetrics.fieldRadius, style: .continuous)
                    .strokeBorder(
                        invalid ? MonitorColor.copper
                        : (focused ? MonitorColor.mint
                           : (contrast == .increased || hovered ? MonitorColor.secondary.opacity(0.65) : SettingsPalette.fieldBorder)),
                        lineWidth: focused || invalid ? 1.5 : 1
                    )
            }
            .opacity(enabled ? 1 : 0.55)
            .onHover { hovered = enabled && $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: focused)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovered)
    }
}

struct SettingsTextInput: View {
    let title: String
    @Binding var text: String
    var monospaced = false
    var invalid = false
    @FocusState private var focused: Bool

    var body: some View {
        TextField(title, text: $text, prompt: Text(title).foregroundStyle(MonitorColor.secondary.opacity(0.75)))
            .textFieldStyle(.plain)
            .labelsHidden()
            .font(.system(size: 12.5, design: monospaced ? .monospaced : .default))
            .focused($focused)
            .modifier(SettingsInputBorder(focused: focused, invalid: invalid))
            .accessibilityLabel(title)
            .accessibilityHint(invalid ? "输入有误，请查看底部提示。" : "")
            .onChange(of: invalid) { _, value in if value { focused = true } }
    }
}

struct SettingsPortInput: View {
    @Binding var value: Int
    var invalid = false
    var title = "SSH 端口"
    @FocusState private var focused: Bool

    var body: some View {
        TextField(title, value: $value, format: .number.grouping(.never))
            .textFieldStyle(.plain)
            .labelsHidden()
            .font(.system(size: 12.5, design: .monospaced))
            .focused($focused)
            .modifier(SettingsInputBorder(focused: focused, invalid: invalid))
            .accessibilityLabel(title)
            .accessibilityHint(invalid ? "输入有误，请查看底部提示。" : "")
            .onChange(of: invalid) { _, value in if value { focused = true } }
    }
}

struct SettingsSearchInput: View {
    @Binding var text: String
    var placeholder: String
    @FocusState private var focused: Bool

    init(text: Binding<String>, placeholder: String = "搜索名称或地址") {
        self._text = text
        self.placeholder = placeholder
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(MonitorColor.secondary)
            TextField(placeholder, text: $text, prompt: Text(placeholder).foregroundStyle(MonitorColor.secondary.opacity(0.78)))
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($focused)
                .onExitCommand { text = "" }
            if !text.isEmpty {
                Button { text = ""; focused = true } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(MonitorControlStyle(icon: true))
                    .foregroundStyle(MonitorColor.secondary)
                    .accessibilityLabel("清除搜索")
                    .help("清除搜索（Esc）")
            }
        }
        .padding(.horizontal, 8.5)
        .frame(height: SettingsMetrics.fieldHeight)
        .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: SettingsMetrics.fieldRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SettingsMetrics.fieldRadius, style: .continuous)
                .strokeBorder(focused ? MonitorColor.mint : SettingsPalette.fieldBorder, lineWidth: focused ? 1.5 : 1)
        }
    }
}

struct SettingsPasswordInput: View {
    @Binding var text: String
    var invalid = false
    var onSubmit: (() -> Void)? = nil
    @State private var focused = false

    var body: some View {
        PasteableSecureField("输入登录密码", text: $text, onSubmit: onSubmit, bordered: false,
                             onFocusChange: { focused = $0 })
            .frame(height: 18)
            .modifier(SettingsInputBorder(focused: focused, invalid: invalid))
    }
}

struct SettingsNote: View {
    let text: String
    var icon = "info.circle"
    var tone: Color = MonitorColor.secondary

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 14)
                .padding(.top, 1.5)
                .foregroundStyle(tone)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(MonitorColor.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(1.5)
        }
    }
}

/// Subtle inset callout banner for route topology, status notices, and security hints.
struct SettingsCallout: View {
    let text: String
    var icon = "info.circle.fill"
    var tint: Color = MonitorColor.blue

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 15)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.text.opacity(0.88))
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(1.5)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(tint.opacity(0.22), lineWidth: 1)
        }
    }
}

struct SettingsTagPill: View {
    let text: String
    var tint: Color = MonitorColor.secondary

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .lineLimit(1)
            .foregroundStyle(tint)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
            .overlay {
                Capsule().strokeBorder(tint.opacity(0.22), lineWidth: 0.75)
            }
            .fixedSize()
    }
}

struct SettingsSliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    let displayValue: String

    private var smoothSteppedValue: Binding<Double> {
        Binding(
            get: { value },
            set: { raw in
                let snapped = step > 0 ? (raw / step).rounded() * step : raw
                value = min(range.upperBound, max(range.lowerBound, snapped))
            }
        )
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 12.5))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: 84, alignment: .leading)
            Slider(value: smoothSteppedValue, in: range)
                .labelsHidden()
                .accessibilityLabel(title)
            Text(displayValue)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .lineLimit(1)
                .contentTransition(.identity)
                .foregroundStyle(MonitorColor.text)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .frame(minWidth: 58, alignment: .trailing)
                .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .fixedSize()
        }
        .frame(minHeight: 32)
    }
}

struct SettingsPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(SettingsPalette.onAccent)
            .padding(.horizontal, 12)
            .frame(height: SettingsMetrics.fieldHeight)
            .background(
                MonitorColor.mint.opacity(configuration.isPressed ? 0.82 : (hovered ? 0.92 : 1.0)),
                in: RoundedRectangle(cornerRadius: SettingsMetrics.fieldRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: SettingsMetrics.fieldRadius, style: .continuous)
                    .strokeBorder(.white.opacity(0.18), lineWidth: 0.5)
            }
            .opacity(enabled ? 1 : 0.45)
            .onHover { hovered = enabled && $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

struct SettingsSaveNote: View {
    var text = "更改实时生效并自动保存"
    var body: some View {
        Label(text, systemImage: "checkmark.circle")
            .font(.system(size: 11.5))
            .lineLimit(1)
            .foregroundStyle(MonitorColor.secondary)
    }
}

struct SettingsFooterBar<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 10) {
            content
        }
        .padding(.horizontal, 18)
        .frame(height: 48)
        .frame(maxWidth: .infinity)
        .background(SettingsPalette.toolbar)
        .overlay(alignment: .top) {
            Rectangle().fill(SettingsPalette.divider).frame(height: 1)
        }
    }
}

struct SettingsSidebarButton<Content: View>: View {
    var selected: Bool
    let action: () -> Void
    @ViewBuilder var content: Content
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(SettingsSidebarStyle(selected: selected, focused: focused))
        .focused($focused)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SettingsSidebarStyle: ButtonStyle {
    let selected: Bool
    let focused: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 9)
            .padding(.vertical, 6.5)
            .background(
                selected ? SettingsPalette.selectedSidebar
                : (configuration.isPressed ? SettingsPalette.hover.opacity(1.4) : (hovered ? SettingsPalette.hover : .clear)),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(focused ? MonitorColor.mint : (selected ? SettingsPalette.cardBorder : .clear), lineWidth: focused ? 1.5 : 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .opacity(enabled ? 1 : 0.5)
            .onHover { hovered = enabled && $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: hovered)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: configuration.isPressed)
    }
}

struct SettingsConnectionBadge: View {
    var connected: Bool
    var connecting: Bool
    private var color: Color { connecting ? MonitorColor.copper : (connected ? MonitorColor.mint : MonitorColor.secondary) }

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 5.5, height: 5.5)
            Text(connecting ? "正在连接" : (connected ? "实时监控中" : "未连接"))
                .lineLimit(1)
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(color.opacity(0.11), in: Capsule())
        .overlay { Capsule().strokeBorder(color.opacity(0.22), lineWidth: 1) }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

struct SettingsDiagnosticView: View {
    let title: String
    let detail: String
    @State private var expanded = false
    @State private var copied = false

    var body: some View {
        SettingsSection(title: "连接诊断日志", subtitle: "输出已自动过滤敏感凭据。") {
            DisclosureGroup(isExpanded: $expanded) {
                ScrollView {
                    Text(detail)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .foregroundStyle(MonitorColor.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(maxHeight: 168)
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(SettingsPalette.fieldBorder, lineWidth: 1)
                }
                .padding(.top, 8)
            } label: {
                HStack(spacing: 10) {
                    Label(title, systemImage: "terminal")
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Button {
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(detail, forType: .string)
                    } label: {
                        Label(copied ? "已复制" : "复制诊断", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .tint(copied ? MonitorColor.mint : nil)
                    .help("复制已脱敏的连接诊断")
                }
            }
        }
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = false
        }
        .onChange(of: detail) { _, _ in copied = false }
    }
}

// MARK: - Calm Hierarchy Components (Direction A: Strong Anchor + Neutral Controls + Sheet Disclosure)

struct SettingsCalmHeader<Subtitle: View, Actions: View>: View {
    let title: String
    @ViewBuilder var subtitle: Subtitle
    @ViewBuilder var actions: Actions

    init(
        title: String,
        @ViewBuilder subtitle: () -> Subtitle,
        @ViewBuilder actions: () -> Actions = { EmptyView() }
    ) {
        self.title = title
        self.subtitle = subtitle()
        self.actions = actions()
    }

    var body: some View {
        HStack(alignment: .lastTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                subtitle
            }
            Spacer(minLength: 10)
            actions
        }
        .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
        .padding(.top, 24)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Compact inline icon action button for list rows (always visible, crisp hover feedback).
struct SettingsInlineIconButton: View {
    let symbol: String
    var tint: Color? = nil
    var active: Bool = false
    let help: String
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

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
        .help(help)
        .accessibilityLabel(help)
        .onHover { hovered = enabled && $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.11), value: hovered)
    }
}

struct SettingsUnderlineTab: View {
    let title: String
    let active: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 12.5, weight: active ? .semibold : .regular))
                    .foregroundStyle(active ? MonitorColor.text : (hovered ? MonitorColor.text.opacity(0.85) : MonitorColor.secondary))
                    .lineLimit(1)
                Rectangle()
                    .fill(active ? MonitorColor.text : .clear)
                    .frame(height: 1.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovered = $0 }
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct SettingsNeutralButtonStyle: ButtonStyle {
    var compact: Bool = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 11.5 : 12, weight: .medium))
            .lineLimit(1)
            .foregroundStyle(MonitorColor.text)
            .padding(.horizontal, compact ? 9.5 : 12)
            .frame(height: compact ? 26 : 30)
            .background(
                SettingsPalette.elevatedControl.opacity(configuration.isPressed ? 0.78 : (hovered ? 0.94 : 1.0)),
                in: RoundedRectangle(cornerRadius: compact ? 6 : 7, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: compact ? 6 : 7, style: .continuous)
                    .strokeBorder(hovered && enabled ? SettingsPalette.fieldBorder.opacity(1.3) : SettingsPalette.fieldBorder, lineWidth: 1)
            }
            .opacity(enabled ? 1 : 0.45)
            .onHover { hovered = enabled && $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
    }
}

struct SettingsModalSheet<HeaderAccessory: View, Content: View, Footer: View>: View {
    let title: String
    var width: CGFloat = 560
    let onClose: () -> Void
    @ViewBuilder var headerAccessory: HeaderAccessory
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer

    init(
        title: String,
        width: CGFloat = 560,
        onClose: @escaping () -> Void,
        @ViewBuilder headerAccessory: () -> HeaderAccessory = { EmptyView() },
        @ViewBuilder content: () -> Content,
        @ViewBuilder footer: () -> Footer
    ) {
        self.title = title
        self.width = width
        self.onClose = onClose
        self.headerAccessory = headerAccessory()
        self.content = content()
        self.footer = footer()
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.46)
                .ignoresSafeArea()
                .onTapGesture { onClose() }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text(title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)
                    headerAccessory
                    Spacer(minLength: 8)
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(MonitorColor.secondary)
                            .frame(width: 24, height: 24)
                            .background(SettingsPalette.subtleFill, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("关闭")
                }
                .padding(.horizontal, 20)
                .frame(height: 50)
                .background(SettingsPalette.toolbar)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(SettingsPalette.divider).frame(height: 1)
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        content
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .frame(maxHeight: 480)
                .background(SettingsPalette.canvas)

                footer
            }
            .frame(width: width)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(SettingsPalette.fieldBorder, lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.45), radius: 28, y: 12)
        }
    }
}
