import SwiftUI

/// macOS: the toggle joins the existing terminal settings menu (`TerminalAppearanceMenuButton`),
/// directly under "回滚历史行数" so the two scrolling options sit together.
/// Neighbouring rows are static context copied from that menu; only the new row toggles.
struct JumpToLatestMacSettingsMenu: View {
    @Binding var isOn: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale

    private var copy: JumpToLatestCopy { .init(locale: locale) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            contextRow(copy.text("终端配色方案", "Terminal Color Scheme"), submenu: true)
            contextRow(copy.text("终端字体", "Terminal Font"), submenu: true)
            contextRow(copy.text("放大字号", "Increase Font Size"), shortcut: "⌘+")
            contextRow(copy.text("缩小字号", "Decrease Font Size"), shortcut: "⌘−")
            contextRow(copy.text("恢复默认字号 (13pt)", "Reset Font Size (13 pt)"), shortcut: "⌘0")
            contextRow(copy.text("编程字体连字 (Ligatures)", "Font Ligatures"), checked: true)
            contextRow(copy.text("回滚历史行数 (10,000 行)", "Scrollback (10,000 Lines)"), submenu: true)
            Button { isOn.toggle() } label: {
                row(copy.scrollOnInputTitle, checked: isOn, highlighted: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: copy.scrollOnInputTitle))
            .accessibilityValue(Text(verbatim: isOn ? copy.text("开", "On") : copy.text("关", "Off")))
            .accessibilityAddTraits(.isToggle)
            contextRow(copy.text("视觉响铃闪烁 (Visual Bell)", "Visual Bell"), checked: true)
            Divider().padding(.vertical, 5).padding(.horizontal, 10)
            contextRow(copy.text("Shell 语义集成 (OSC 133)", "Shell Integration (OSC 133)"), submenu: true)
            contextRow(copy.text("交互与剪贴板", "Interaction & Clipboard"), submenu: true)
        }
        .padding(5)
        .frame(width: 300)
        .background(menuFill, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
    }

    private var menuFill: Color {
        colorScheme == .dark ? Color(red: 0.17, green: 0.17, blue: 0.18) : Color(red: 0.96, green: 0.96, blue: 0.96)
    }

    private func contextRow(_ title: String, checked: Bool = false, submenu: Bool = false, shortcut: String? = nil) -> some View {
        row(title, checked: checked, highlighted: false, submenu: submenu, shortcut: shortcut)
            .accessibilityElement(children: .combine)
    }

    private func row(
        _ title: String,
        checked: Bool,
        highlighted: Bool,
        submenu: Bool = false,
        shortcut: String? = nil
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark")
                .airttyConnectionPromptFont(.caption, weight: .semibold)
                .opacity(checked ? 1 : 0)
                .frame(width: 14)
                .accessibilityHidden(true)
            Text(verbatim: title).airttyConnectionPromptFont(.body)
            Spacer(minLength: 12)
            if let shortcut {
                Text(verbatim: shortcut)
                    .airttyConnectionPromptFont(.body)
                    .foregroundStyle(highlighted ? Color.white.opacity(0.85) : Color.secondary)
            }
            if submenu {
                Image(systemName: "chevron.right")
                    .airttyConnectionPromptFont(.caption, weight: .semibold)
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(highlighted ? Color.white : Color.primary)
        .padding(.horizontal, 8)
        .frame(minHeight: 22)
        .background(highlighted ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 5))
        .contentShape(.rect)
    }
}

/// iPhone: a system `Toggle` row added to the existing "显示与终端手感" card
/// (`MobileSettingsDisplayTerminalCard`), after the font-size row. The theme and font rows
/// are static context; only the new toggle is live.
struct JumpToLatestPhoneSettingsPage: View {
    @Binding var isOn: Bool

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.locale) private var locale

    private var copy: JumpToLatestCopy { .init(locale: locale) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: copy.settingsTitle)
                    .airttyConnectionPromptFont(.largeTitle, weight: .bold)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 10)
                Text(verbatim: copy.settingsSectionTitle)
                    .airttyConnectionPromptFont(.footnote, weight: .semibold)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 6)
                VStack(alignment: .leading, spacing: 13) {
                    contextRow(copy.appearanceTitle, value: copy.text("自动", "Automatic"))
                    Divider()
                    contextRow(copy.fontSizeTitle, value: "13 pt")
                    Divider()
                    Toggle(isOn: $isOn) {
                        Text(verbatim: copy.scrollOnInputTitle)
                            .airttyConnectionPromptFont(.body)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(minHeight: JumpToLatestMetrics.minTarget)
                }
                .padding(14)
                .background(JumpToLatestPalette.groupedRowFill(), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                Text(verbatim: copy.scrollOnInputFootnote)
                    .airttyConnectionPromptFont(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 6)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(JumpToLatestPalette.windowFill())
    }

    @ViewBuilder
    private func contextRow(_ title: String, value: String) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 10))
        layout {
            Text(verbatim: title).airttyConnectionPromptFont(.body)
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 6) }
            Text(verbatim: value)
                .airttyConnectionPromptFont(.body)
                .foregroundStyle(.secondary)
        }
        .frame(minHeight: JumpToLatestMetrics.minTarget, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
