import AppKit
import SwiftUI

/// Enterprise Apple-style settings design system: vibrancy sidebar, neutral canvas,
/// inset continuous-corner grouped cards, and restrained semantic accents.
enum SettingsPalette {
    static let canvas = adaptive(
        dark: NSColor(srgbRed: 0.108, green: 0.116, blue: 0.128, alpha: 1),
        light: NSColor(srgbRed: 0.952, green: 0.957, blue: 0.966, alpha: 1)
    )
    static let headerBar = adaptive(
        dark: NSColor(srgbRed: 0.116, green: 0.125, blue: 0.138, alpha: 0.94),
        light: NSColor(srgbRed: 0.972, green: 0.975, blue: 0.982, alpha: 0.94)
    )
    static let sidebar = adaptive(
        dark: NSColor(srgbRed: 0.088, green: 0.095, blue: 0.106, alpha: 1),
        light: NSColor(srgbRed: 0.925, green: 0.932, blue: 0.944, alpha: 1)
    )
    static let card = adaptive(
        dark: NSColor(srgbRed: 0.145, green: 0.155, blue: 0.170, alpha: 1),
        light: NSColor.white
    )
    static let cardBorder = adaptive(
        dark: NSColor.white.withAlphaComponent(0.085),
        light: NSColor.black.withAlphaComponent(0.075)
    )
    static let subtleFill = adaptive(
        dark: NSColor.white.withAlphaComponent(0.045),
        light: NSColor.black.withAlphaComponent(0.035)
    )
    static let field = adaptive(
        dark: NSColor(srgbRed: 0.112, green: 0.120, blue: 0.132, alpha: 1),
        light: NSColor(srgbRed: 0.988, green: 0.990, blue: 0.994, alpha: 1)
    )
    static let fieldBorder = adaptive(
        dark: NSColor.white.withAlphaComponent(0.14),
        light: NSColor.black.withAlphaComponent(0.14)
    )
    static let hover = adaptive(
        dark: NSColor.white.withAlphaComponent(0.06),
        light: NSColor.black.withAlphaComponent(0.05)
    )
    static let selectedSidebar = adaptive(
        dark: NSColor.white.withAlphaComponent(0.105),
        light: NSColor.black.withAlphaComponent(0.08)
    )
    static let divider = adaptive(
        dark: NSColor.white.withAlphaComponent(0.075),
        light: NSColor.black.withAlphaComponent(0.07)
    )
    static let onAccent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 0.08, alpha: 1) : .white
    })

    private static func adaptive(dark: NSColor, light: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
}

enum SettingsMetrics {
    static let sidebarWidth: CGFloat = 256
    static let maxContentWidth: CGFloat = 760
    static let fieldHeight: CGFloat = 32
    static let fieldRadius: CGFloat = 7
    static let cardRadius: CGFloat = 11
    static let controlWidth: CGFloat = 248
}

/// Apple System Settings style rounded-square icon badge.
struct SettingsNavIcon: View {
    let symbol: String
    var tint: Color = MonitorColor.mint
    var active: Bool = false
    var size: CGFloat = 22

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .fill(active ? tint : tint.opacity(0.15))
            Image(systemName: symbol)
                .font(.system(size: size * 0.52, weight: .semibold))
                .foregroundStyle(active ? SettingsPalette.onAccent : tint)
        }
        .frame(width: size, height: size)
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
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(MonitorColor.secondary)
            Spacer(minLength: 4)
            trailing
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 6)
    }
}

struct SettingsPageHeader<Accessory: View, Navigation: View>: View {
    var eyebrow: String? = nil
    let title: String
    let subtitle: String
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var navigation: Navigation

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    if let eyebrow, !eyebrow.isEmpty {
                        Text(eyebrow)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(MonitorColor.secondary)
                    }
                    Text(title)
                        .font(.system(size: 20, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(title)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(MonitorColor.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                accessory
            }
            navigation
        }
        .padding(.horizontal, 32)
        .padding(.top, 24)
        .padding(.bottom, 18)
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
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(MonitorColor.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                if let badge, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(SettingsPalette.subtleFill, in: Capsule())
                }
            }
            .padding(.horizontal, 2)

            VStack(alignment: .leading, spacing: 14) {
                content
            }
            .padding(18)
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
        HStack(alignment: .center, spacing: 20) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                    .frame(width: 18)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(MonitorColor.text)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineSpacing(1.5)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            control.fixedSize(horizontal: true, vertical: false)
        }
        .frame(minHeight: 30)
    }
}

struct SettingsField<Content: View>: View {
    let title: String
    var hint: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MonitorColor.text)
                if let hint {
                    Text(hint)
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.secondary)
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
            .font(.system(size: 13))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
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
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(MonitorColor.secondary)
            TextField("搜索名称或地址", text: $text, prompt: Text("搜索名称或地址").foregroundStyle(MonitorColor.secondary.opacity(0.8)))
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
        .padding(.horizontal, 9)
        .frame(height: 30)
        .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(focused ? MonitorColor.mint : SettingsPalette.divider, lineWidth: focused ? 1.5 : 1)
        }
    }
}

struct SettingsPasswordInput: View {
    @Binding var text: String
    var invalid = false
    @State private var focused = false

    var body: some View {
        PasteableSecureField("输入 SSH 登录密码", text: $text, bordered: false,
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
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11.5, weight: .medium))
                .frame(width: 14)
                .padding(.top, 1.5)
                .foregroundStyle(tone)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(2)
        }
    }
}

/// Subtle inset callout banner for route topology, status notices, and security hints.
struct SettingsCallout: View {
    let text: String
    var icon = "info.circle.fill"
    var tint: Color = MonitorColor.blue

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 16)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.text.opacity(0.88))
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(tint.opacity(0.20), lineWidth: 1)
        }
    }
}

struct SettingsTagPill: View {
    let text: String
    var tint: Color = MonitorColor.secondary

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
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
        HStack(spacing: 16) {
            Text(title)
                .font(.system(size: 13))
                .frame(width: 96, alignment: .leading)
            Slider(value: smoothSteppedValue, in: range)
                .labelsHidden()
                .accessibilityLabel(title)
            Text(displayValue)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .contentTransition(.identity)
                .foregroundStyle(MonitorColor.text)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .frame(minWidth: 68, alignment: .trailing)
                .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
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
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(SettingsPalette.onAccent)
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(
                MonitorColor.mint.opacity(configuration.isPressed ? 0.82 : (hovered ? 0.92 : 1.0)),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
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
            .foregroundStyle(MonitorColor.secondary)
    }
}

struct SettingsFooterBar<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 12) {
            content
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .background(SettingsPalette.headerBar)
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
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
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
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(connecting ? "正在连接" : (connected ? "实时监控中" : "未连接"))
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(color)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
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
                        .padding(12)
                }
                .frame(maxHeight: 176)
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(SettingsPalette.fieldBorder, lineWidth: 1)
                }
                .padding(.top, 10)
            } label: {
                HStack(spacing: 12) {
                    Label(title, systemImage: "terminal")
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Button {
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(detail, forType: .string)
                    } label: {
                        Label(copied ? "已复制" : "复制诊断", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                            .frame(minWidth: 68)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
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
