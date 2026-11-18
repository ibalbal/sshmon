import AppKit
import SwiftUI

/// Shared settings vocabulary: flat sections, aligned native controls and a
/// single accent. Settings follow macOS appearance independently of each panel.
enum SettingsPalette {
    static let canvas = adaptive(dark: 0.125, light: 0.985)
    static let sidebar = adaptive(dark: 0.095, light: 0.945)
    static let field = adaptive(dark: 0.17, light: 1)
    static let hover = adaptive(dark: 0.16, light: 0.905)
    static let onAccent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 0.10, alpha: 1) : .white
    })
    private static func adaptive(dark: CGFloat, light: CGFloat) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            NSColor(white: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light, alpha: 1)
        })
    }
}

enum SettingsMetrics {
    static let fieldHeight: CGFloat = 40
    static let fieldRadius: CGFloat = 8
    static let controlWidth: CGFloat = 264
}

struct SettingsPageHeader<Accessory: View, Navigation: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var navigation: Navigation

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .center, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.system(size: 22, weight: .semibold)).lineLimit(1).help(title)
                    Text(subtitle).font(.system(size: 12)).foregroundStyle(MonitorColor.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                accessory
            }
            navigation
        }
        .padding(.horizontal, 32).padding(.top, 28).padding(.bottom, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Divider() }
    }
}

struct SettingsSection<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 14, weight: .semibold))
                if let subtitle { Text(subtitle).font(.system(size: 12)).foregroundStyle(MonitorColor.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            content
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SettingsRow<Control: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var control: Control
    var body: some View {
        HStack(alignment: .center, spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 12)).foregroundStyle(MonitorColor.secondary).lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            control.fixedSize(horizontal: true, vertical: false)
        }.frame(minHeight: 36)
    }
}

struct SettingsField<Content: View>: View {
    let title: String
    var hint: String? = nil
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 12, weight: .medium))
                if let hint { Text(hint).font(.system(size: 11)).foregroundStyle(MonitorColor.secondary) }
            }
            content
        }.frame(maxWidth: .infinity, alignment: .leading)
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
        content.font(.system(size: 13)).padding(.horizontal, 12).padding(.vertical, 10)
            .frame(minHeight: SettingsMetrics.fieldHeight)
            .background(SettingsPalette.field.opacity(enabled ? 1 : 0.5), in: RoundedRectangle(cornerRadius: SettingsMetrics.fieldRadius))
            .overlay {
                RoundedRectangle(cornerRadius: SettingsMetrics.fieldRadius)
                    .strokeBorder(invalid ? MonitorColor.copper : (focused ? MonitorColor.mint : (contrast == .increased || hovered ? MonitorColor.secondary : MonitorColor.border)),
                                  lineWidth: focused || invalid ? 1.5 : 1)
            }
            .opacity(enabled ? 1 : 0.55)
            .onHover { hovered = enabled && $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: focused)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovered)
    }
}

struct SettingsTextInput: View {
    let title: String
    @Binding var text: String
    var monospaced = false
    var invalid = false
    @FocusState private var focused: Bool
    var body: some View {
        TextField(title, text: $text, prompt: Text(title).foregroundStyle(MonitorColor.secondary))
            .textFieldStyle(.plain).labelsHidden()
            .font(.system(size: 13, design: monospaced ? .monospaced : .default))
            .focused($focused).modifier(SettingsInputBorder(focused: focused, invalid: invalid))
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
            .textFieldStyle(.plain).font(.system(size: 13, design: .monospaced))
            .focused($focused).modifier(SettingsInputBorder(focused: focused, invalid: invalid))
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
            Image(systemName: "magnifyingglass").foregroundStyle(MonitorColor.secondary)
            TextField("搜索服务器", text: $text, prompt: Text("搜索服务器").foregroundStyle(MonitorColor.secondary))
                .textFieldStyle(.plain).focused($focused)
                .onExitCommand { text = "" }
            if !text.isEmpty {
                Button { text = ""; focused = true } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(MonitorControlStyle(icon: true)).foregroundStyle(MonitorColor.secondary)
                    .accessibilityLabel("清除搜索").help("清除搜索（Esc）")
            }
        }.font(.system(size: 12)).padding(.horizontal, 10).frame(height: 34)
            .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(focused ? MonitorColor.mint : MonitorColor.line, lineWidth: focused ? 1.5 : 1) }
    }
}

struct SettingsPasswordInput: View {
    @Binding var text: String
    var invalid = false
    @State private var focused = false
    var body: some View {
        PasteableSecureField("输入 SSH 登录密码", text: $text, bordered: false,
                             onFocusChange: { focused = $0 })
            .frame(height: 20).modifier(SettingsInputBorder(focused: focused, invalid: invalid))
    }
}

struct SettingsNote: View {
    let text: String
    var icon = "info.circle"
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).frame(width: 14).padding(.top, 1).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true).lineSpacing(2)
        }.font(.system(size: 12)).foregroundStyle(MonitorColor.secondary)
    }
}

struct SettingsSliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    let displayValue: String
    var body: some View {
        HStack(spacing: 16) {
            Text(title).font(.system(size: 13)).frame(width: 84, alignment: .leading)
            Slider(value: $value, in: range, step: step).labelsHidden().accessibilityLabel(title)
            Text(displayValue).font(.system(size: 12, design: .monospaced)).contentTransition(.identity)
                .foregroundStyle(MonitorColor.secondary).frame(width: 64, alignment: .trailing)
        }.frame(minHeight: 36)
    }
}

struct SettingsSaveNote: View {
    var text = "更改会自动保存"
    var body: some View {
        Label(text, systemImage: "checkmark.circle")
            .font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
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
        }.buttonStyle(SettingsSidebarStyle(selected: selected, focused: focused))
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
        configuration.label.padding(.horizontal, 12).padding(.vertical, 10)
            .background(selected ? MonitorColor.mint.opacity(configuration.isPressed ? 0.23 : 0.13)
                        : (configuration.isPressed ? MonitorColor.line : (hovered ? SettingsPalette.hover : .clear)),
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(focused ? MonitorColor.mint : .clear, lineWidth: 1.5) }
            .contentShape(RoundedRectangle(cornerRadius: 8)).opacity(enabled ? 1 : 0.5)
            .onHover { hovered = enabled && $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovered)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct SettingsConnectionBadge: View {
    var connected: Bool
    var connecting: Bool
    private var color: Color { connecting ? MonitorColor.copper : (connected ? MonitorColor.mint : MonitorColor.secondary) }
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: connecting ? "arrow.triangle.2.circlepath" : (connected ? "checkmark.circle.fill" : "circle"))
            Text(connecting ? "连接中" : (connected ? "监控中" : "未连接"))
        }.font(.system(size: 11, weight: .medium)).foregroundStyle(color)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(color.opacity(0.09), in: Capsule()).fixedSize()
            .accessibilityElement(children: .combine)
    }
}

struct SettingsDiagnosticView: View {
    let title: String
    let detail: String
    @State private var expanded = false
    @State private var copied = false
    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            ScrollView {
                Text(detail).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .foregroundStyle(MonitorColor.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }.frame(maxHeight: 176).background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 8)).padding(.top, 12)
        } label: {
            HStack(spacing: 12) {
                Label(title, systemImage: "text.alignleft").font(.system(size: 12, weight: .medium)).lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(detail, forType: .string)
                } label: {
                    Label(copied ? "已复制" : "复制诊断", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11)).frame(minWidth: 66)
                }.buttonStyle(.borderless).foregroundStyle(copied ? MonitorColor.mint : MonitorColor.secondary)
                    .help("复制已脱敏的连接诊断")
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
